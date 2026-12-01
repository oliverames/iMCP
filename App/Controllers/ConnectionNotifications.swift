import Foundation

/// How often iMCP posts a notification when an AI app connects.
enum ConnectionNotificationMode: String, CaseIterable, Identifiable, Sendable {
    /// A banner for every connection.
    case everyConnection
    /// A banner the first time a client connects, then again after it has been gone a while.
    case firstConnection
    case off

    /// The `UserDefaults` key that stores the choice.
    static let defaultsKey = "connectionNotificationMode"

    static let `default`: ConnectionNotificationMode = .firstConnection

    var id: String { rawValue }

    var label: String {
        switch self {
        case .everyConnection: "Every connection"
        case .firstConnection: "First connection from an app"
        case .off: "Off"
        }
    }

    /// The saved choice, or the default when nothing valid is saved.
    static func current(_ defaults: UserDefaults = .standard) -> ConnectionNotificationMode {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .default
    }
}

/// Decides which connections get a notification in "First connection" mode.
///
/// A client gets a banner the first time it connects after iMCP launches.
/// After that it stays quiet while it has a connection open,
/// and for ``quietInterval`` after its last connection closed.
struct ConnectionNotificationCoalescer: Sendable {
    /// How long a client must be disconnected before its next connection is announced again.
    static let quietInterval: TimeInterval = 10 * 60

    private struct Entry {
        var openCount: Int
        var lastClosed: Date?
    }

    private var entries: [String: Entry] = [:]

    init() {}

    /// Records a connection from `client` and returns whether to post a notification.
    ///
    /// Every mode records the connection, so switching modes later doesn't announce known clients.
    mutating func connected(client: String, mode: ConnectionNotificationMode, now: Date) -> Bool {
        let entry = entries[client]
        entries[client] = Entry(openCount: (entry?.openCount ?? 0) + 1, lastClosed: nil)
        switch mode {
        case .off:
            return false
        case .everyConnection:
            return true
        case .firstConnection:
            guard let entry else { return true }
            if entry.openCount > 0 { return false }
            guard let lastClosed = entry.lastClosed else { return true }
            return now.timeIntervalSince(lastClosed) > Self.quietInterval
        }
    }

    /// Records that one connection from `client` closed.
    mutating func disconnected(client: String, now: Date) {
        guard var entry = entries[client] else { return }
        entry.openCount = max(0, entry.openCount - 1)
        if entry.openCount == 0 { entry.lastClosed = now }
        entries[client] = entry
    }
}

/// What iMCP knows about a connection when it announces it.
struct ConnectionNotificationInfo: Equatable, Sendable {
    enum Route: Equatable, Sendable {
        /// A client on this Mac, through `imcp-server`.
        case thisMac
        /// A device on the tailnet, by name.
        case tailnet(device: String)
        /// A request through Funnel or Cloudflare Tunnel.
        case internet
    }

    enum Trust: Equatable, Sendable {
        /// A trusted code signature.
        case signature
        /// An iMCP credential in the client's settings.
        case credential
        /// An access token that iMCP issued.
        case accessToken
        /// An app that the owner approved for public access.
        case oauth
    }

    /// The name that iMCP shows for the client.
    var clientName: String
    /// The publisher from the signature check, if iMCP verified one.
    var publisher: String?
    /// Whether iMCP verified the client's code signature.
    var isSigned: Bool
    var route: Route
    var trust: Trust
}

/// The text of a connection notification.
struct ConnectionNotificationContent: Equatable, Sendable {
    var title: String
    var body: String
    var threadIdentifier: String

    init(_ info: ConnectionNotificationInfo) {
        let name = Self.friendlyName(info.clientName, isSigned: info.isSigned)
        title = String(localized: "\(name) connected")
        threadIdentifier = "client-connection-\(info.clientName)"

        let how: String
        switch info.route {
        case .thisMac:
            if info.isSigned {
                let publisher = info.publisher ?? String(localized: "a verified developer")
                how = String(localized: "On this Mac, signed by \(publisher).")
            } else {
                how = String(localized: "On this Mac, unsigned.")
            }
        case .tailnet(let device):
            how = String(localized: "From “\(device)” over your tailnet.")
        case .internet:
            how = String(localized: "Over the internet.")
        }

        let why: String =
            switch info.trust {
            case .signature: String(localized: "Already trusted.")
            case .credential: String(localized: "Trusted by its iMCP credential.")
            case .accessToken: String(localized: "Uses an access token.")
            case .oauth: String(localized: "Approved through OAuth.")
            }
        body = "\(how)\n\(why)"
    }

    /// Turns a signing identifier such as `com.anthropic.claude-code` into "Claude Code".
    /// Other names stay as they are.
    static func friendlyName(_ name: String, isSigned: Bool) -> String {
        guard isSigned, name.contains("."), !name.contains(" "),
            let last = name.split(separator: ".").last, !last.isEmpty
        else { return name }
        return last.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}
