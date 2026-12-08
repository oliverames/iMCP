import Foundation

// What the iMCP Helper pane and the service panes say about iMCP Helper.
// Fork-only, like the helper's engines and Terminal.

/// Whether iMCP Helper is there and answering, as the iMCP Helper pane shows it.
enum HelperStatus: Equatable {
    case notBundled
    case notRegistered
    case needsApproval
    /// Registered, and not asked yet.
    case registered
    case checking
    case running
    /// Registered, but it didn't answer, with why.
    case notAnswering(String)

    /// What iMCP heard when it asked a registered helper.
    enum Answer: Equatable {
        case unknown
        case checking
        case answered
        case failed(String)
    }

    init(state: HomeHelperLocator.State?, answer: Answer) {
        switch state {
        case .notBundled: self = .notBundled
        case .notRegistered: self = .notRegistered
        case .needsApproval: self = .needsApproval
        case .registered, nil:
            switch answer {
            case .unknown: self = .registered
            case .checking: self = .checking
            case .answered: self = .running
            case .failed(let reason): self = .notAnswering(reason)
            }
        }
    }

    var badge: String {
        switch self {
        case .notBundled: "Not included"
        case .notRegistered: "Off"
        case .needsApproval: "Needs approval"
        case .registered: "On"
        case .checking: "Checking"
        case .running: "Running"
        case .notAnswering: "Not answering"
        }
    }

    /// The short line under the helper's name.
    var detail: String {
        switch self {
        case .notBundled: "Not included in this build of iMCP Pro"
        case .notRegistered: "The tools that need it can't run"
        case .needsApproval: "Allow iMCP Pro in Login Items"
        case .registered, .checking, .running: "macOS starts it when iMCP Pro needs it"
        case .notAnswering: "Restart it, or reinstall iMCP Pro if this keeps happening"
        }
    }

    /// Whether something is wrong that the person may need to fix.
    var needsAttention: Bool {
        switch self {
        case .notRegistered, .needsApproval, .notAnswering: true
        case .notBundled, .registered, .checking, .running: false
        }
    }
}

/// A service that uses iMCP Helper, and what for.
struct HelperUse: Equatable, Identifiable {
    /// The service's `ServiceConfig.id`.
    let serviceID: String
    /// What the helper does for the service, in a few words.
    let purpose: String
    /// The engine that adds the service's tools, if the helper runs one for it.
    var engine: HelperEngine?

    var id: String { serviceID }

    /// Every use, in the order the pane lists them. The engines come first, since they hold the most tools.
    static let all: [HelperUse] = [
        HelperUse(serviceID: "NotesService", purpose: "Full Notes editing", engine: .notes),
        HelperUse(serviceID: "RemindersService", purpose: "Full Reminders editing", engine: .reminders),
        HelperUse(serviceID: "MailService", purpose: "Full Mail access", engine: .mail),
        HelperUse(serviceID: "HomeService", purpose: "Reaches HomeKit for your accessories and scenes"),
        HelperUse(serviceID: "TerminalService", purpose: "Runs your command-line tools"),
        HelperUse(serviceID: "MessageService", purpose: "Gets files and images ready to send"),
        HelperUse(serviceID: "VoiceMemosService", purpose: "Renames recordings"),
        HelperUse(serviceID: "ShortcutsService", purpose: "Signs new shortcuts so Shortcuts can add them"),
    ]

    /// The use for a service, if it has one.
    static func use(for serviceID: String) -> HelperUse? {
        all.first { $0.serviceID == serviceID }
    }
}

enum HelperOverview {
    /// How many of a service's tools the engine runs: only the engine's own tools,
    /// not iMCP's tools that go with them.
    static func engineToolCount(serviceTools: [String], engineTools: Set<String>) -> Int {
        Set(serviceTools).intersection(engineTools).count
    }

    /// A service's line in the iMCP Helper pane. An engine's line says how many tools it runs.
    static func subtitle(for use: HelperUse, engineToolCount: Int) -> String {
        guard use.engine != nil else { return use.purpose }
        switch engineToolCount {
        case 0: return "\(use.purpose). No tools listed yet."
        case 1: return "\(use.purpose), with 1 tool"
        default: return "\(use.purpose), with \(engineToolCount) tools"
        }
    }

    /// The line in a service's pane, about the tools the pane lists.
    static func serviceLine(toolCount: Int, of total: Int) -> String {
        switch toolCount {
        case 0: "iMCP Pro Helper hasn't listed these tools yet."
        case total where total == 1: "This tool runs in iMCP Pro Helper."
        case total: "All of these tools run in iMCP Pro Helper."
        case 1: "1 of these \(total) tools runs in iMCP Pro Helper."
        default: "\(toolCount) of these \(total) tools run in iMCP Pro Helper."
        }
    }

    /// What a service's pane says when the helper can't run its tools,
    /// or nil when nothing the person can fix is missing.
    /// Automation that macOS hasn't been asked about while the app is closed isn't counted as missing.
    static func serviceProblem(
        helperState: HomeHelperLocator.State?,
        rows: [HelperAccessModel.Row]
    ) -> String? {
        switch helperState {
        case .notBundled: return "This build of iMCP Pro doesn't include iMCP Pro Helper."
        case .notRegistered: return "iMCP Pro Helper is off, so these tools can't run."
        case .needsApproval: return "iMCP Pro Helper is waiting for your approval in Login Items."
        case .registered, nil: break
        }
        let missing = rows.filter { $0.state == .denied || $0.state == .notDetermined }.map(\.permission.name)
        guard !missing.isEmpty else { return nil }
        return "iMCP Pro Helper needs \(ListFormatter.localizedString(byJoining: missing)) for these tools."
    }
}
