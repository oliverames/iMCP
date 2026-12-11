import AppKit
import Foundation
import MCP
import OSLog
import ServiceManagement
import os

/// What iMCP needs from the launch agent that runs iMCP Helper.
/// `SMAppService` implements it; tests use a recording stand-in.
protocol HomeAgentControlling: Sendable {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() async throws
    func openLoginItemsSettings()
}

struct SMAppServiceAgent: HomeAgentControlling {
    let plistName: String

    private var service: SMAppService { SMAppService.agent(plistName: plistName) }
    var status: SMAppService.Status { service.status }
    func register() throws { try service.register() }
    func unregister() async throws { try await service.unregister() }
    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// Serves the Home tools by calling the Catalyst helper that holds HomeKit access.
///
/// HomeKit is not available to native macOS apps,
/// so the helper runs as a separate Mac Catalyst app that iMCP embeds,
/// and implements the same tool definitions from `HomeTools`.
/// iMCP registers the helper as a per-user launch agent with `SMAppService`,
/// so launchd starts it in the user's login session, where macOS can show permission prompts,
/// and connects to its Mach service with XPC.
/// Each side requires the other's code signature (same team, expected identifier),
/// so nothing has to be paired and no key is stored.
actor HomeService: Service, HomeBackend {
    static let shared = HomeService()

    /// Why Home can't be used yet, in words for Settings.
    enum SetupError: LocalizedError, Equatable {
        case notBundled
        case needsApproval
        case unsignedBuild
        case outdatedHelper
        /// The helper didn't answer at all: launchd didn't start it, or its signature failed the requirement.
        case notAnswering
        case notReady(String)
        case registrationFailed(String)
        case accessNotRequested
        case accessDenied

        /// Whether the person has to give Home access before Home can be turned on.
        var needsHomeAccess: Bool { self == .accessNotRequested || self == .accessDenied }

        /// Whether registering the launch agent again can fix it: launchd bound the helper to another copy of iMCP.
        var isFixedByRegisteringAgain: Bool { self == .outdatedHelper || self == .notAnswering }

        var errorDescription: String? {
            switch self {
            case .notBundled:
                "This build of iMCP+ doesn't include iMCP+ Helper. Use a build that embeds it, which needs a team with the HomeKit capability."
            case .needsApproval:
                "Allow iMCP+ in System Settings > General > Login Items & Extensions, then turn Home on again."
            case .unsignedBuild:
                "This build of iMCP+ isn't signed with a developer team, so it can't verify iMCP+ Helper. Sign it with your team, then turn Home on again."
            case .outdatedHelper:
                "iMCP+ Helper doesn't match this version of iMCP+, even after iMCP+ registered it again. Reinstall iMCP+."
            case .notAnswering:
                "iMCP+ Helper didn't answer, even after iMCP+ registered it again. Check that it is signed with the same team as iMCP+."
            case .notReady(let detail):
                "HomeKit isn't ready in iMCP+ Helper: \(detail) If macOS asks to allow Home access for iMCP+, allow it, then turn Home on again."
            case .registrationFailed(let message):
                "iMCP+ couldn't register iMCP+ Helper: \(message)"
            case .accessNotRequested:
                HomeAccessGate.notRequestedMessage
            case .accessDenied:
                "Turn on iMCP+ in System Settings > Privacy & Security > HomeKit, then turn Home on again."
            }
        }
    }

    /// A failure of the XPC connection, not of a tool.
    private struct ConnectionLost: Error {}

    private let log = Logger.service("home")
    private let bundleURL: URL
    private let appBundleIdentifier: String
    private let agent: any HomeAgentControlling
    /// Asks the person before each change to the home. See `HomeConfirmation`.
    private let confirmer: any OutboundConfirming
    private var connection: NSXPCConnection?
    private var connecting: Task<Void, Error>?
    private var linking: Task<Void, Error>?
    /// Whether HomeKit was ready on this connection. The engines use the connection without it.
    private var isHomeKitReady = false
    /// The last reason that Home couldn't start, for Settings.
    private(set) var lastFailure: String?
    /// Runs when iMCP Helper may be a new process: its connection was interrupted,
    /// or iMCP connected again after a connection ended. The helper's engines may have changed with it.
    private var helperRestarted: (@Sendable () -> Void)?
    /// Whether iMCP has connected to the helper before, so that a later connection counts as a restart.
    private var hasConnected = false
    /// Whether the helper that answered was a launch agent loaded by hand, because macOS refused to register it.
    /// Settings then shows it as on, since its tools run.
    private let isHandLoaded = OSAllocatedUnfairLock(initialState: false)

    /// Sets what runs when iMCP Helper may have restarted, such as listing the engines' tools again.
    func setHelperRestartHandler(_ handler: @escaping @Sendable () -> Void) {
        helperRestarted = handler
    }

    /// Creates a service for the iMCP at `bundleURL`.
    /// Tests pass their own bundle and agent.
    init(
        bundleURL: URL = Bundle.main.bundleURL,
        appBundleIdentifier: String = Bundle.main.bundleIdentifier ?? HomeHelperIdentity.defaultAppBundleIdentifier,
        agent: (any HomeAgentControlling)? = nil,
        confirmer: any OutboundConfirming = MacOutboundConfirmer()
    ) {
        self.bundleURL = bundleURL
        self.appBundleIdentifier = appBundleIdentifier
        self.confirmer = confirmer
        self.agent =
            agent
            ?? SMAppServiceAgent(plistName: HomeHelperIdentity.agentPlistName(appBundleIdentifier: appBundleIdentifier))
    }

    // MARK: - Service

    nonisolated var tools: [Tool] { return HomeTools.tools(backend: self) }

    var isActivated: Bool { connection != nil && isHomeKitReady }

    func activate() async throws {
        if isActivated { return }
        if let connecting { return try await connecting.value }
        let task = Task { try await self.connect() }
        connecting = task
        defer { connecting = nil }
        do {
            try await task.value
            lastFailure = nil
        } catch {
            lastFailure = error.localizedDescription
            throw error
        }
    }

    /// Turns Home on for the user. Returns false when macOS needs the user to allow the helper first,
    /// which `activate()` has already sent them to System Settings for.
    func activateAskingUser() async throws -> Bool {
        do {
            try await activate()
            return true
        } catch SetupError.needsApproval {
            return false
        }
    }

    // MARK: - Registration

    /// The agent's state, which Settings shows.
    nonisolated func state() -> HomeHelperLocator.State {
        let state = HomeHelperLocator.state(
            isBundled: HomeHelperLocator.isBundled(in: bundleURL, appBundleIdentifier: appBundleIdentifier),
            status: agent.status
        )
        return state == .notRegistered && isHandLoaded.withLock({ $0 }) ? .registered : state
    }

    /// Registers the launch agent if it isn't, and sends the user to Login Items if macOS wants approval.
    func register() throws {
        switch state() {
        case .notBundled: throw SetupError.notBundled
        case .registered: return
        case .needsApproval:
            agent.openLoginItemsSettings()
            throw SetupError.needsApproval
        case .notRegistered:
            do { try agent.register() } catch {
                // Registering can report requiresApproval as an error when the user hasn't allowed it yet.
                if agent.status == .requiresApproval {
                    agent.openLoginItemsSettings()
                    throw SetupError.needsApproval
                }
                throw SetupError.registrationFailed(error.localizedDescription)
            }
            if agent.status == .requiresApproval {
                agent.openLoginItemsSettings()
                throw SetupError.needsApproval
            }
        }
    }

    /// Ends the connection and unregisters the launch agent, which stops the helper.
    /// This replaces unpairing: there is no key to forget, so the clean slate is an unregistered agent.
    /// Register again (or turn Home on) to start over.
    func unregister() async throws {
        drop(connection)
        do { try await agent.unregister() } catch {
            // An agent that wasn't registered has nothing to remove.
            if agent.status != .notRegistered, agent.status != .notFound {
                throw SetupError.registrationFailed(error.localizedDescription)
            }
        }
    }

    // MARK: - HomeBackend

    /// Calls a Home tool in iMCP Helper. A change is approved on the Mac first:
    /// the helper acts on whatever it receives, so the approval can't wait until then.
    func call(_ tool: String, _ input: [String: Value]) async throws -> Value {
        guard tools.first(where: { $0.name == tool })?.isWrite ?? true else { return try await perform(tool, input) }
        // Connect first, so that the person isn't asked about a change that can't be made.
        try await activate()
        let names = await names(for: input)
        try await confirmer.approve(
            HomeConfirmation.request(tool: tool, input: input, names: names, clientName: ToolCallContext.clientName)
        ) {}
        return try await perform(tool, input)
    }

    /// Approves one Home write that the paired iPhone will perform, with names resolved by the caller.
    func approveHomeWrite(tool: String, input: [String: Value], names: [String: String]) async throws {
        try await confirmer.approve(
            HomeConfirmation.request(tool: tool, input: input, names: names, clientName: ToolCallContext.clientName)
        ) {}
    }

    /// Names for what a change refers to by identifier, read from iMCP Helper's export of each home.
    /// A failure leaves the identifiers as they are.
    private func names(for input: [String: Value]) async -> [String: String] {
        guard !HomeConfirmation.identifiers(in: input).isEmpty,
            let homes = try? await perform("homes_list", [:]).objectValue?["homes"]?.arrayValue
        else { return [:] }
        var names: [String: String] = [:]
        for home in homes {
            guard let id = home.objectValue?["id"]?.stringValue,
                let export = try? await perform("home_export", ["home": .string(id)])
            else { continue }
            names.merge(HomeConfirmation.names(in: export)) { first, _ in first }
        }
        return names
    }

    private func perform(_ tool: String, _ input: [String: Value]) async throws -> Value {
        try await activate()
        guard let active = connection else { throw HomeError("iMCP+ Helper is not connected.") }
        do { return try await send(tool, input, over: active) } catch is ConnectionLost {
            drop(active)
            // A lost response does not prove that a write failed. Never duplicate a write.
            guard tools.first(where: { $0.name == tool })?.annotations.readOnlyHint == true else {
                throw HomeError(
                    "The iMCP+ Helper connection was lost. The write may have completed. Inspect the home before retrying."
                )
            }
            try await activate()
            guard let renewed = connection else { throw HomeError("iMCP+ Helper could not reconnect.") }
            do { return try await send(tool, input, over: renewed) } catch is ConnectionLost {
                drop(renewed)
                throw HomeError("iMCP+ Helper stopped answering. Turn Home off and on again.")
            }
        }
    }

    // MARK: - Connection

    private func send(_ tool: String, _ input: [String: Value], over connection: NSXPCConnection) async throws
        -> Value
    {
        let request = try JSONEncoder().encode(HomeXPCRequest(tool: tool, arguments: input))
        let reply = try await Self.ask(connection) { proxy, reply in proxy.callTool(request, reply: reply) }
        let response: HomeXPCResponse
        do { response = try JSONDecoder().decode(HomeXPCResponse.self, from: reply) } catch {
            throw HomeError("iMCP+ Helper returned an unreadable response.")
        }
        if let message = response.error { throw HomeError(message) }
        guard let text = response.result, let data = text.data(using: .utf8) else {
            throw HomeError("iMCP+ Helper returned no JSON text.")
        }
        do { return try JSONDecoder().decode(Value.self, from: data) } catch {
            throw HomeError("iMCP+ Helper returned invalid JSON: \(error.localizedDescription)")
        }
    }

    /// Calls the helper and returns its reply, or throws `ConnectionLost` if XPC fails first.
    /// Sends one message. With a `timeout`, no answer in time counts as a lost connection:
    /// when launchd can't start the helper, a message can go unanswered with no error at all.
    private static func ask(
        _ connection: NSXPCConnection,
        timeout: Duration? = nil,
        _ call: (any HomeHelperXPC, @escaping @Sendable (Data) -> Void) -> Void
    ) async throws -> Data {
        try Task.checkCancellation()
        final class TimerHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var workItem: DispatchWorkItem?
            private var onCancel: (() -> Void)?
            private var cancelled = false

            func set(workItem: DispatchWorkItem?, onCancel: @escaping () -> Void) {
                let shouldCancel = lock.withLock { () -> Bool in
                    if cancelled { return true }
                    self.workItem = workItem
                    self.onCancel = onCancel
                    return false
                }
                if shouldCancel {
                    workItem?.cancel()
                    onCancel()
                }
            }

            func clearTimer() {
                let item = lock.withLock { () -> DispatchWorkItem? in
                    let current = workItem
                    workItem = nil
                    onCancel = nil
                    return current
                }
                item?.cancel()
            }

            func cancel() {
                let (item, handler) = lock.withLock { () -> (DispatchWorkItem?, (() -> Void)?) in
                    cancelled = true
                    let result = (workItem, onCancel)
                    workItem = nil
                    onCancel = nil
                    return result
                }
                item?.cancel()
                handler?()
            }
        }
        let holder = TimerHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = ResumeOnce(continuation)
                var timer: DispatchWorkItem?
                if let timeout {
                    let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                    let item = DispatchWorkItem {
                        once.resume(throwing: ConnectionLost())
                    }
                    timer = item
                    DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
                }
                holder.set(workItem: timer) {
                    once.resume(throwing: CancellationError())
                }
                let lost: @Sendable (Error) -> Void = { _ in
                    holder.clearTimer()
                    once.resume(throwing: ConnectionLost())
                }
                guard let proxy = connection.remoteObjectProxyWithErrorHandler(lost) as? any HomeHelperXPC
                else {
                    holder.clearTimer()
                    once.resume(throwing: ConnectionLost())
                    return
                }
                call(proxy) { data in
                    holder.clearTimer()
                    once.resume(returning: data)
                }
            }
        } onCancel: {
            holder.cancel()
        }
    }

    private func connect() async throws {
        let link = try await openLink()
        // The connection stays open when HomeKit isn't ready, since the engines work without it.
        try await waitUntilReady(over: link)
        isHomeKitReady = true
        log.info("Connected to iMCP Helper.")
    }

    /// The connection to the helper, opened and checked without waiting for HomeKit.
    private func openLink() async throws -> NSXPCConnection {
        if connection == nil {
            if let linking {
                try await linking.value
            } else {
                // The task keeps the connection in the actor, since a connection can't leave a task.
                let task = Task { try await self.makeLink() }
                linking = task
                defer { linking = nil }
                try await task.value
            }
        }
        guard let connection else { throw HomeError("iMCP+ Helper is not connected.") }
        return connection
    }

    private func makeLink() async throws {
        do {
            try await makeLinkOnce(timeout: Self.firstAnswerTimeout)
        } catch let error as SetupError where error.isFixedByRegisteringAgain {
            // launchd keeps the helper bound to the iMCP copy that registered it. After an install,
            // or a copy that went missing, it can start an old helper or fail to start one at all
            // (EX_CONFIG), until the helper is registered again. That used to be done by hand with
            // Unregister and Register in Home settings; doing it here makes it automatic.
            log.notice(
                "iMCP+ Helper didn't answer (\(error.localizedDescription, privacy: .public)); registering it again"
            )
            try await registerAgain()
            try await makeLinkOnce(timeout: .seconds(30))
        }
    }

    /// How long iMCP waits for the helper before it registers the helper again.
    /// A helper that starts normally answers within a few seconds.
    static let firstAnswerTimeout: Duration = .seconds(12)

    /// Unregisters the launch agent and registers it again, so that launchd binds the helper inside this copy of iMCP.
    private func registerAgain() async throws {
        drop(connection)
        do { try await agent.unregister() } catch {
            log.error("Unregistering iMCP Helper failed: \(error.localizedDescription, privacy: .public)")
        }
        try register()
    }

    private func makeLinkOnce(timeout: Duration) async throws {
        do {
            try register()
        } catch let error as SetupError {
            // A Mac that refuses third-party background items (SIP and AMFI off, as on Home Server) can't register
            // the agent, so its owner loads it with launchctl instead. Try the helper's Mach service before giving up.
            guard case .registrationFailed = error else { throw error }
            // When nothing loaded by hand answers either, report why registering failed.
            guard (try? await connectToLoadedAgent(timeout: Self.loadedAgentTimeout)) != nil else { throw error }
            isHandLoaded.withLock { $0 = true }
            log.notice("iMCP Helper couldn't be registered, but a launch agent loaded by hand answered")
            return
        }
        try await connectToLoadedAgent(timeout: timeout)
    }

    /// How long iMCP waits for a launch agent that was loaded by hand, when registering it failed.
    static let loadedAgentTimeout: Duration = .seconds(5)

    /// Connects to the helper's Mach service and waits until it answers.
    private func connectToLoadedAgent(timeout: Duration) async throws {
        let helperURL = HomeHelperLocator.embeddedHelperURL(in: bundleURL)
        guard let helperIdentifier = HomeHelperLocator.helperBundleIdentifier(at: helperURL),
            let team = HomeHelperIdentity.ownTeamIdentifier(),
            let requirement = HomeHelperIdentity.helperRequirement(helperBundleIdentifier: helperIdentifier, team: team)
        else { throw SetupError.unsignedBuild }
        let newConnection = NSXPCConnection(
            machServiceName: HomeHelperIdentity.machServiceName(appBundleIdentifier: appBundleIdentifier),
            options: []
        )
        newConnection.remoteObjectInterface = NSXPCInterface(with: HomeHelperXPC.self)
        // The requirement checks the helper's signature before any message is accepted.
        newConnection.setCodeSigningRequirement(requirement)
        newConnection.invalidationHandler = { [weak self, weak newConnection] in
            guard let self, let newConnection else { return }
            Task { await self.connectionEnded(newConnection) }
        }
        // The helper exited, for example when launchd restarted it after an update.
        // The connection reaches the new process with its next message, but what iMCP learned from the old one is stale.
        newConnection.interruptionHandler = { [weak self, weak newConnection] in
            guard let self, let newConnection else { return }
            Task { await self.connectionInterrupted(newConnection) }
        }
        newConnection.resume()
        do {
            try await waitUntilAnswering(over: newConnection, timeout: timeout)
        } catch {
            newConnection.invalidate()
            throw error
        }
        connection = newConnection
        isHomeKitReady = false
        if hasConnected { helperRestarted?() }
        hasConnected = true
    }

    /// Reads the helper's status until it answers with this protocol version, for at most `timeout`.
    private func waitUntilAnswering(over connection: NSXPCConnection, timeout: Duration) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            do {
                let reply = try await Self.ask(connection, timeout: .seconds(3)) { proxy, reply in
                    proxy.status(reply: reply)
                }
                let status = try JSONDecoder().decode(HomeXPCStatus.self, from: reply)
                guard status.protocolVersion == HomeHelperIdentity.protocolVersion else {
                    throw SetupError.outdatedHelper
                }
                return
            } catch is ConnectionLost {
                // The helper may still be starting, or its signature failed the requirement.
            }
            guard clock.now < deadline else {
                throw SetupError.notAnswering
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    /// What iMCP Helper says about HomeKit now, without waiting for it to be ready.
    func homeKitStatus() async throws -> HomeXPCStatus {
        let link = try await openLink()
        do {
            let reply = try await Self.ask(link) { proxy, reply in proxy.status(reply: reply) }
            return try JSONDecoder().decode(HomeXPCStatus.self, from: reply)
        } catch is ConnectionLost {
            drop(link)
            throw SetupError.notReady("it didn't answer.")
        }
    }

    /// Has iMCP Helper ask macOS for Home access, registering the helper first if needed.
    /// Only Allow in iMCP calls this, and `carryOverHomeAccess` for Home that was already on.
    func requestHomeAccess() async throws -> HomeXPCStatus {
        let link = try await openLink()
        do {
            let reply = try await Self.ask(link) { proxy, reply in proxy.requestHomeAccess(reply: reply) }
            return try JSONDecoder().decode(HomeXPCStatus.self, from: reply)
        } catch is ConnectionLost {
            drop(link)
            throw SetupError.notReady("it didn't answer.")
        }
    }

    /// Home that was on before iMCP had an Allow button already asked macOS for access,
    /// so the first launch afterwards passes that on, once. Everyone else presses Allow.
    func carryOverHomeAccess(isHomeOn: Bool) async {
        let key = "homeAccessCarriedOver"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        if isHomeOn {
            do { _ = try await requestHomeAccess() } catch {
                // The next launch tries again.
                log.error("Couldn't carry over Home access: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    // MARK: - Engines

    /// Sends an engine request to the helper, which doesn't depend on HomeKit being allowed.
    func engine(_ request: EngineRequest) async throws -> EngineResponse {
        let link = try await openLink()
        let data = try JSONEncoder().encode(request)
        let reply: Data
        do {
            reply = try await Self.ask(link) { proxy, reply in proxy.engine(data, reply: reply) }
        } catch is ConnectionLost {
            drop(link)
            // A lost response does not prove that a write failed. Never send it again.
            throw EngineError(
                "The iMCP+ Helper connection was lost. A change may have completed. Check before trying again."
            )
        }
        let response: EngineResponse
        do { response = try JSONDecoder().decode(EngineResponse.self, from: reply) } catch {
            throw EngineError("iMCP+ Helper returned an unreadable response.")
        }
        if let message = response.error { throw EngineError(message) }
        return response
    }

    // MARK: - Terminal

    /// Asks the helper to find or run one of the person's own command-line tools.
    func terminal(_ request: TerminalRequest) async throws -> TerminalResponse {
        let link = try await openLink()
        let data = try JSONEncoder().encode(request)
        let reply: Data
        do {
            reply = try await Self.ask(link) { proxy, reply in proxy.terminal(data, reply: reply) }
        } catch is ConnectionLost {
            drop(link)
            // A lost response does not prove that a command didn't run. Never send it again.
            throw TerminalError(
                "The iMCP+ Helper connection was lost. The command may have run. Check before trying again."
            )
        }
        do { return try JSONDecoder().decode(TerminalResponse.self, from: reply) } catch {
            throw TerminalError("iMCP+ Helper returned an unreadable response.")
        }
    }

    // MARK: - Staging files for Messages

    /// Asks the helper to run one staging request, which the sandboxed app can't do itself.
    func stageFile(_ request: StageFileRequest) async throws -> StageFileResponse {
        let link = try await openLink()
        let data = try JSONEncoder().encode(request)
        let reply: Data
        do {
            reply = try await Self.ask(link) { proxy, reply in proxy.stageFile(data, reply: reply) }
        } catch is ConnectionLost {
            drop(link)
            throw EngineError("The iMCP+ Helper connection was lost. Nothing was sent.")
        }
        do { return try JSONDecoder().decode(StageFileResponse.self, from: reply) } catch {
            throw EngineError("iMCP+ Helper returned an unreadable response.")
        }
    }

    /// Asks the helper to rename one voice memo, which the sandboxed app can't write to.
    func voiceMemoRename(_ request: VoiceMemoRenameRequest) async throws -> VoiceMemoRenameResponse {
        let link = try await openLink()
        let data = try JSONEncoder().encode(request)
        let reply: Data
        do {
            reply = try await Self.ask(link) { proxy, reply in proxy.voiceMemoRename(data, reply: reply) }
        } catch is ConnectionLost {
            drop(link)
            throw EngineError(
                "The iMCP+ Helper connection was lost. Check the title with voice_memos_fetch before trying again."
            )
        }
        do { return try JSONDecoder().decode(VoiceMemoRenameResponse.self, from: reply) } catch {
            throw EngineError("iMCP+ Helper returned an unreadable response.")
        }
    }

    /// Asks the helper to sign a shortcut file, which fails with an HTTP 400 inside the sandboxed app.
    func signShortcut(_ request: ShortcutSignRequest) async throws -> ShortcutSignResponse {
        let link = try await openLink()
        let data = try JSONEncoder().encode(request)
        let reply: Data
        do {
            reply = try await Self.ask(link) { proxy, reply in proxy.signShortcut(data, reply: reply) }
        } catch is ConnectionLost {
            drop(link)
            throw EngineError("The iMCP+ Helper connection was lost. Nothing was added to Shortcuts.")
        }
        do { return try JSONDecoder().decode(ShortcutSignResponse.self, from: reply) } catch {
            throw EngineError("iMCP+ Helper returned an unreadable response.")
        }
    }

    /// Reads the helper's status until HomeKit is ready, for at most 30 seconds.
    /// It doesn't wait for access that nobody asked for, or that was refused.
    private func waitUntilReady(over connection: NSXPCConnection) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(30)
        var detail = "it didn't answer."
        while true {
            do {
                let reply = try await Self.ask(connection, timeout: .seconds(3)) { proxy, reply in
                    proxy.status(reply: reply)
                }
                let status = try JSONDecoder().decode(HomeXPCStatus.self, from: reply)
                guard status.protocolVersion == HomeHelperIdentity.protocolVersion else {
                    throw SetupError.outdatedHelper
                }
                if status.homeKitReady { return }
                if status.access == .notRequested { throw SetupError.accessNotRequested }
                if status.access == .denied { throw SetupError.accessDenied }
                detail = status.detail ?? "it is still loading."
            } catch is ConnectionLost {
                // The helper may still be starting, or its signature failed the requirement.
                detail = "it didn't answer. Check that it is signed with the same team as iMCP+."
            }
            guard clock.now < deadline else { throw SetupError.notReady(detail) }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    private func connectionInterrupted(_ interrupted: NSXPCConnection) {
        guard connection === interrupted else { return }
        // A new helper process has no HomeKit window yet.
        isHomeKitReady = false
        helperRestarted?()
    }

    private func connectionEnded(_ ended: NSXPCConnection) {
        if connection === ended {
            connection = nil
            isHomeKitReady = false
        }
    }

    private func drop(_ dropped: NSXPCConnection?) {
        guard let dropped else { return }
        if connection === dropped {
            connection = nil
            isHomeKitReady = false
        }
        dropped.invalidate()
    }
}

/// Resumes a continuation once, whichever of an XPC reply and an XPC error comes first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?

    init(_ continuation: CheckedContinuation<Data, Error>) { self.continuation = continuation }

    func resume(returning data: Data) { take()?.resume(returning: data) }
    func resume(throwing error: Error) { take()?.resume(throwing: error) }

    private func take() -> CheckedContinuation<Data, Error>? {
        lock.lock()
        defer { lock.unlock() }
        defer { continuation = nil }
        return continuation
    }
}

/// What the person approves before iMCP changes a home: the tool and what it names, with names for identifiers.
enum HomeConfirmation {
    /// Every identifier in a call's arguments, in order: the strings that look like HomeKit UUIDs.
    static func identifiers(in input: [String: Value]) -> [String] {
        func collect(_ value: Value) -> [String] {
            switch value {
            case .string(let text): UUID(uuidString: text) == nil ? [] : [text]
            case .array(let items): items.flatMap(collect)
            case .object(let object): object.keys.sorted().flatMap { collect(object[$0]!) }
            default: []
            }
        }
        return input.keys.sorted().flatMap { collect(input[$0]!) }
    }

    /// Names by identifier in a `home_export` result. A characteristic is named by its accessory and service.
    static func names(in export: Value) -> [String: String] {
        var names: [String: String] = [:]
        func walk(_ value: Value) {
            switch value {
            case .object(let object):
                if let id = object["id"]?.stringValue, let name = object["name"]?.stringValue, names[id] == nil {
                    names[id] = name
                }
                object.values.forEach(walk)
            case .array(let items):
                items.forEach(walk)
            default:
                break
            }
        }
        for detail in export.objectValue?["accessories"]?.arrayValue ?? [] {
            let accessory = detail.objectValue?["accessory"]?.objectValue?["name"]?.stringValue
            for service in detail.objectValue?["services"]?.arrayValue ?? [] {
                let serviceName = service.objectValue?["service"]?.objectValue?["name"]?.stringValue
                for characteristic in service.objectValue?["characteristics"]?.arrayValue ?? [] {
                    guard let id = characteristic.objectValue?["id"]?.stringValue else { continue }
                    let kind = characteristic.objectValue?["description"]?.stringValue
                    names[id] = [accessory, serviceName, kind].compactMap { $0 }.joined(separator: " › ")
                }
            }
        }
        walk(export)
        return names
    }

    static func request(
        tool: String,
        input: [String: Value],
        names: [String: String],
        clientName: String?
    ) -> OutboundConfirmationRequest {
        func describe(_ value: Value) -> String {
            switch value {
            case .string(let text): names[text].map { "\($0) (\(text))" } ?? text
            case .array(let items): items.map(describe).joined(separator: ", ")
            case .object(let object):
                object.keys.sorted().map { "\($0): \(describe(object[$0]!))" }.joined(separator: "; ")
            case .bool(let flag): flag ? "true" : "false"
            case .int(let number): String(number)
            case .double(let number): String(number)
            case .null: "null"
            default: "\(value)"
            }
        }
        let details = input.keys.sorted().map { key in
            OutboundConfirmationRequest.Detail(label: label(for: key), value: describe(input[key]!), maxLength: 300)
        }
        return OutboundConfirmationRequest(action: action(for: tool), clientName: clientName, details: details)
    }

    /// The window's title, such as "Run Scene" for `scenes_execute`.
    static func action(for tool: String) -> String {
        switch tool {
        case "characteristics_write": return "Change Accessory"
        case "scenes_execute": return "Run Scene"
        default:
            let words = tool.split(separator: "_").map(String.init)
            guard let verb = words.last, words.count > 1 else { return "Change Home" }
            let noun = words.dropLast().joined(separator: " ")
            return "\(verb.capitalized) \(noun.capitalized)"
        }
    }

    private static func label(for key: String) -> String {
        key.split(separator: "_").map { $0.capitalized }.joined(separator: " ")
    }
}
