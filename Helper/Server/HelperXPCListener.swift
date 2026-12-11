import Foundation
import OSLog
import Security

/// The status that iMCP reads over XPC, written as the helper loads HomeKit.
final class HelperPublishedStatus: @unchecked Sendable {
    private let lock = NSLock()
    private var access = HomeAccess.notRequested
    private var ready = false
    private var detail: String?

    func set(access: HomeAccess, ready: Bool, detail: String?) {
        lock.lock()
        defer { lock.unlock() }
        self.access = access
        self.ready = ready
        self.detail = detail
    }

    var current: HomeXPCStatus {
        lock.lock()
        defer { lock.unlock() }
        return HomeXPCStatus(
            protocolVersion: HomeHelperIdentity.protocolVersion,
            homeKitReady: ready,
            detail: detail,
            access: access
        )
    }
}

/// Serves the Home tools over XPC to the iMCP that carries this helper.
///
/// launchd starts the helper when iMCP looks up its Mach service.
/// The listener accepts only a client that is iMCP's app, signed by the helper's own team,
/// so no other process can drive HomeKit through the helper.
/// A helper that has no team identifier, such as an unsigned build, refuses every client.
final class HelperXPCListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener: NSXPCListener
    private let exported: HelperXPCService
    private let helperIdentifier: String
    private let requirementLock = NSLock()
    private var resolvedRequirement: String??
    private let log = Logger.service("helper.xpc")

    init(
        backend: any HomeBackend,
        status: HelperPublishedStatus,
        requestHomeAccess: @escaping @Sendable () async -> Void
    ) throws {
        guard let helperIdentifier = Bundle.main.bundleIdentifier else {
            throw HomeError("iMCP+ Helper has no bundle identifier.")
        }
        self.helperIdentifier = helperIdentifier
        let appIdentifier = HomeHelperIdentity.appBundleIdentifier(helperBundleIdentifier: helperIdentifier)
        listener = Self.makeListener(
            machServiceName: HomeHelperIdentity.machServiceName(appBundleIdentifier: appIdentifier)
        )
        exported = HelperXPCService(
            dispatcher: HomeToolDispatcher(backend: backend),
            status: status,
            requestHomeAccess: requestHomeAccess
        )
        super.init()
        listener.delegate = self
        // Security code-signature calls warn when invoked on the main thread, so warm up off-main.
        Task.detached(priority: .userInitiated) { [weak self] in
            _ = self?.clientRequirement()
        }
    }

    private func clientRequirement() -> String? {
        requirementLock.lock()
        if let cached = resolvedRequirement {
            requirementLock.unlock()
            return cached
        }
        requirementLock.unlock()

        let computed = HomeHelperIdentity.ownTeamIdentifier()
            .flatMap { HomeHelperIdentity.clientRequirement(helperBundleIdentifier: helperIdentifier, team: $0) }
            .flatMap { Self.isParseable($0) ? $0 : nil }

        requirementLock.lock()
        if let cached = resolvedRequirement {
            requirementLock.unlock()
            return cached
        }
        resolvedRequirement = .some(computed)
        requirementLock.unlock()
        if computed == nil {
            log.error("iMCP Helper isn't signed with a team identifier, so it refuses every client.")
        }
        return computed
    }

    func resume() { listener.resume() }

    // The Mac Catalyst SDK marks `NSXPCListener.init(machServiceName:)` and
    // `NSXPCConnection.setCodeSigningRequirement(_:)` unavailable,
    // although Foundation provides both in the same process at runtime,
    // so the helper calls them through the Objective-C runtime.
    private static func makeListener(machServiceName: String) -> NSXPCListener {
        let allocated = NSXPCListener.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        let initializer = NSSelectorFromString("initWithMachServiceName:")
        typealias Initializer = @convention(c) (AnyObject, Selector, NSString) -> AnyObject
        let implementation = unsafeBitCast(allocated.method(for: initializer), to: Initializer.self)
        return implementation(allocated, initializer, machServiceName as NSString) as! NSXPCListener
    }

    private static func setCodeSigningRequirement(_ requirement: String, on connection: NSXPCConnection) {
        let setter = NSSelectorFromString("setCodeSigningRequirement:")
        precondition(connection.responds(to: setter), "NSXPCConnection can't set a code signing requirement.")
        _ = connection.perform(setter, with: requirement as NSString)
    }

    /// Whether Security accepts the requirement, which NSXPCConnection raises an exception for if not.
    private static func isParseable(_ requirement: String) -> Bool {
        var compiled: SecRequirement?
        return SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let requirement = clientRequirement() else { return false }
        // Messages from a client that fails the requirement are refused, and the connection is invalidated.
        Self.setCodeSigningRequirement(requirement, on: connection)
        connection.exportedInterface = NSXPCInterface(with: HomeHelperXPC.self)
        connection.exportedObject = exported
        connection.resume()
        return true
    }
}

/// Validates iMCP Helper's own code signature before engines run, and again once a minute.
///
/// The engines' manifest names the programs, arguments, environment and files that run with the helper's
/// permissions, and it lives in the helper's bundle with the engines. The check covers the helper's sealed
/// resources and nested code, so an engine, its runtime or the manifest changed after signing refuses to start.
/// It pins the helper's own identifier and team, as the XPC peer requirement does.
/// Revalidating on a TTL (engines#15) bounds how long a same-user change inside the bundle can go
/// unnoticed to a minute, without hashing the whole bundle on every engine call.
final class HelperBundleIntegrity: @unchecked Sendable {
    static let shared = HelperBundleIntegrity()

    /// How long one validation stands before the next engine request revalidates.
    static let maximumAge: TimeInterval = 60

    private let lock = NSLock()
    private var check: Task<Result<Void, EngineError>, Never>?
    private var checkedAt: Date?

    /// Throws the reason the engines are refused. Validates on first use and again after `maximumAge`.
    func verify() async throws {
        let check = lock.withLock {
            if let check = self.check, let checkedAt = self.checkedAt,
                Date().timeIntervalSince(checkedAt) < Self.maximumAge
            {
                return check
            }
            // Hashing every sealed file takes a moment, so it runs off the main thread.
            let started = Task.detached(priority: .userInitiated) { Self.validate() }
            self.check = started
            self.checkedAt = Date()
            return started
        }
        try await check.value.get()
    }

    private static func validate() -> Result<Void, EngineError> {
        let log = Logger.service("helper.integrity")
        guard let identifier = Bundle.main.bundleIdentifier,
            let team = HomeHelperIdentity.ownTeamIdentifier(),
            let text = HomeHelperIdentity.requirement(identifier: identifier, team: team)
        else {
            log.error("iMCP Helper isn't signed with a team identifier, so it won't run engines.")
            return .failure(EngineError("iMCP+ Helper isn't signed with a team identifier, so it won't run engines."))
        }
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
            SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement
        else {
            log.error("iMCP Helper couldn't read its own code signature, so it won't run engines.")
            return .failure(EngineError("iMCP+ Helper couldn't read its own code signature, so it won't run engines."))
        }
        let flags = SecCSFlags(
            rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode
        )
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(staticCode, flags, requirement, &error)
        guard status == errSecSuccess else {
            let reason = error?.takeRetainedValue().localizedDescription ?? "status \(status)"
            log.error("iMCP Helper's signature doesn't validate, so it won't run engines: \(reason, privacy: .public)")
            return .failure(
                EngineError(
                    "iMCP+ Helper's signature doesn't validate (\(reason)), so it won't run engines. Reinstall iMCP+."
                )
            )
        }
        log.info("iMCP Helper's code signature validates; engines may run.")
        return .success(())
    }
}

final class HelperXPCService: NSObject, HomeHelperXPC, @unchecked Sendable {
    private let dispatcher: HomeToolDispatcher
    private let status: HelperPublishedStatus
    private let onHomeAccessRequest: @Sendable () async -> Void
    private let engines = EngineHost(
        directory: (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
            .appendingPathComponent("Engines", isDirectory: true),
        integrity: { try await HelperBundleIntegrity.shared.verify() }
    )

    init(
        dispatcher: HomeToolDispatcher,
        status: HelperPublishedStatus,
        requestHomeAccess: @escaping @Sendable () async -> Void
    ) {
        self.dispatcher = dispatcher
        self.status = status
        onHomeAccessRequest = requestHomeAccess
    }

    func requestHomeAccess(reply: @escaping @Sendable (Data) -> Void) {
        let request = onHomeAccessRequest
        let status = status
        Task {
            await request()
            reply((try? JSONEncoder().encode(status.current)) ?? Data())
        }
    }

    func engine(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let engines = engines
        Task {
            let response: EngineResponse
            if let decoded = try? JSONDecoder().decode(EngineRequest.self, from: request) {
                response = await engines.perform(decoded)
            } else {
                response = EngineResponse(error: "iMCP+ Helper couldn't read the request.")
            }
            let data =
                (try? JSONEncoder().encode(response))
                ?? Data(#"{"error":"iMCP Helper couldn't encode its response."}"#.utf8)
            reply(data)
        }
    }

    func terminal(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        Task {
            let response: TerminalResponse
            if let decoded = try? JSONDecoder().decode(TerminalRequest.self, from: request) {
                response = await TerminalRunner().perform(decoded)
            } else {
                response = TerminalResponse(error: "iMCP+ Helper couldn't read the request.")
            }
            let data =
                (try? JSONEncoder().encode(response))
                ?? Data(#"{"error":"iMCP Helper couldn't encode its response."}"#.utf8)
            reply(data)
        }
    }

    func stageFile(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let response: StageFileResponse
        if let decoded = try? JSONDecoder().decode(StageFileRequest.self, from: request) {
            response = MessagesFileStaging.perform(
                decoded,
                in: MessagesFileStaging.directory(home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
            )
        } else {
            response = StageFileResponse(error: "iMCP+ Helper couldn't read the request.")
        }
        reply(
            (try? JSONEncoder().encode(response))
                ?? Data(#"{"error":"iMCP Helper couldn't encode its response."}"#.utf8)
        )
    }

    func voiceMemoRename(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let response: VoiceMemoRenameResponse
        if let decoded = try? JSONDecoder().decode(VoiceMemoRenameRequest.self, from: request) {
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            response = VoiceMemoWriter.perform(
                decoded,
                recordingsDirectory: home.appendingPathComponent(
                    "Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings",
                    isDirectory: true
                ),
                backupsDirectory: home.appendingPathComponent(
                    "Library/Application Support/iMCP/VoiceMemosBackups",
                    isDirectory: true
                )
            )
        } else {
            response = .failure("iMCP+ Helper couldn't read the request.")
        }
        reply(
            (try? JSONEncoder().encode(response))
                ?? Data(#"{"ok":false,"error":"iMCP Helper couldn't encode its response."}"#.utf8)
        )
    }

    func signShortcut(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let response: ShortcutSignResponse
        if let decoded = try? JSONDecoder().decode(ShortcutSignRequest.self, from: request) {
            response = ShortcutSigning.perform(decoded)
        } else {
            response = .failure("iMCP+ Helper couldn't read the request.")
        }
        reply(
            (try? JSONEncoder().encode(response))
                ?? Data(#"{"error":"iMCP Helper couldn't encode its response."}"#.utf8)
        )
    }

    func status(reply: @escaping @Sendable (Data) -> Void) {
        reply((try? JSONEncoder().encode(status.current)) ?? Data())
    }

    func callTool(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let dispatcher = dispatcher
        Task {
            let response = await dispatcher.perform(request)
            let data =
                (try? JSONEncoder().encode(response))
                ?? Data(#"{"error":"iMCP Helper couldn't encode its response."}"#.utf8)
            reply(data)
        }
    }
}
