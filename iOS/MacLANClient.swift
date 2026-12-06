import CryptoKit
import Foundation
import MCP
import Network
import OSLog
import UIKit

/// Dials the paired Mac as an MCP client over the local network or the paired
/// remote routes (Tailscale VPN, Cloudflare Tunnel, Tailscale Funnel), reusing
/// the existing paired device key so no separate access token is needed. The Mac
/// serves its read-only tools on this connection; writes go through the HTTP path
/// with Siri confirmation.
enum MacLANClient {
    private static let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "lan-client")

    /// Connects to the paired Mac over the first reachable route and returns a
    /// connected MCP client. The caller must disconnect it.
    static func connect(credentials: PhoneCredentials, timeout: Duration = .seconds(8)) async throws -> MCP.Client {
        let key = SymmetricKey(data: credentials.key)
        let device = credentials.device
        let name = await MainActor.run { UIDevice.current.name }
        var lastError: Error?
        for candidate in credentials.candidates(for: .automatic) {
            if Task.isCancelled { throw CancellationError() }
            do {
                let channel = try await dial(candidate, device: device, name: name, key: key, timeout: timeout)
                let client = MCP.Client(name: "iMCP iOS", version: Bundle.main.shortVersionString ?? "unknown")
                try await client.connect(transport: channel)
                return client
            } catch {
                lastError = error
                log.error("LAN client dial failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        throw lastError ?? MacClientError.notReachable("no route to the Mac")
    }

    private static func dial(
        _ candidate: MobileTransportCandidate,
        device: String,
        name: String,
        key: SymmetricKey,
        timeout: Duration
    ) async throws -> any MobileTransportChannel {
        switch candidate {
        case .bonjour(let service):
            let endpoint = NWEndpoint.service(
                name: service,
                type: MobileLink.serviceType,
                domain: "local.",
                interface: nil
            )
            let creds = MobileDialer.paired(device: device, name: name, key: key, role: .client)
            let session = try await MobileDialer.connect(to: endpoint, with: creds, timeout: timeout)
            return session.channel
        case .tailscaleVPN(let host, let port):
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw MobileError("Invalid Tailscale port \(port).")
            }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
            let creds = MobileDialer.paired(device: device, name: name, key: key, role: .client)
            let session = try await MobileDialer.connect(to: endpoint, with: creds, timeout: timeout)
            return session.channel
        case .tailscaleFunnel(let url), .cloudflare(let url):
            // The WebSocket listener requires an X25519 exchange, so use the
            // WebSocket dialer's paired credentials (which generate one).
            let creds = MobileWebSocketDialer.paired(device: device, name: name, key: key, role: .client)
            let session = try await MobileWebSocketDialer.connect(to: url, with: creds, timeout: timeout)
            return session.channel
        }
    }
}
