import CryptoKit
import Foundation
import MCP
import Network
import OSLog
import UIKit

/// The route that last reached the Mac. A Siri tool call gets one try per route, and a route
/// that doesn't answer costs its whole timeout, so that route goes first. The phone's sync
/// connection and its tool calls learn it from each other.
enum MacRouteMemory {
    private static let key = "mac-client.lastRoute"

    static func last() -> MobileTransportMode? {
        MobileAppGroup.defaults.string(forKey: key).flatMap(MobileTransportMode.init(rawValue:))
    }

    static func noteWorked(_ mode: MobileTransportMode) {
        MobileAppGroup.defaults.set(mode.rawValue, forKey: key)
    }

    /// `candidates` with the route that last worked first, and the rest in their order after it.
    static func ordered(_ candidates: [MobileTransportCandidate]) -> [MobileTransportCandidate] {
        guard let last = last(), last != .automatic,
            let index = candidates.firstIndex(where: { $0.mode == last }), index > 0
        else { return candidates }
        return [candidates[index]] + candidates.filter { $0.mode != last }
    }
}

/// Dials the paired Mac as an MCP client over the local network or the paired
/// remote routes (Tailscale VPN, Cloudflare Tunnel, Tailscale Funnel), reusing
/// the existing paired device key so no separate access token is needed. The Mac
/// serves its read-only tools on this connection; writes go through the HTTP path
/// with Siri confirmation.
enum MacLANClient {
    private static let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "lan-client")

    /// Connects to the paired Mac over the first route that answers and returns a
    /// connected MCP client. The caller must disconnect it.
    static func connect(credentials: PhoneCredentials, timeout: Duration = .seconds(8)) async throws -> MCP.Client {
        let key = SymmetricKey(data: credentials.key)
        let device = credentials.device
        let name = await MainActor.run { UIDevice.current.name }
        let candidates = MacRouteMemory.ordered(credentials.candidates(for: .automatic))
        var lastError: Error?
        for candidate in candidates {
            if Task.isCancelled { throw CancellationError() }
            let start = ContinuousClock.now
            do {
                let channel = try await dial(candidate, device: device, name: name, key: key, timeout: timeout)
                let client = MCP.Client(name: "iMCP iOS", version: Bundle.main.shortVersionString ?? "unknown")
                do {
                    try await client.connect(transport: channel)
                } catch {
                    await channel.disconnect()
                    throw error
                }
                MacRouteMemory.noteWorked(candidate.mode)
                MacCallLog.note(
                    "route \(candidate.mode.shortLabel) connected in \(start.duration(to: .now))"
                )
                return client
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                MacCallLog.note(
                    "route \(candidate.mode.shortLabel) failed after \(start.duration(to: .now)): \(error.localizedDescription)"
                )
            }
        }
        let tried = candidates.map(\.mode.shortLabel).formatted(.list(type: .and))
        MacCallLog.note("no route answered (\(tried)): \(lastError?.localizedDescription ?? "")")
        throw MacClientError.notReachable("none of its routes answered")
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
