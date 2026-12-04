import CryptoKit
import Foundation
import MCP
import Network
import OSLog
import UIKit

/// Dials the paired Mac over the local network as an MCP client (the LAN complement
/// to the HTTP path). The phone uses its existing paired device key, so no separate
/// access token is needed on the LAN. The Mac serves its read-only tools on this
/// connection; writes go through the HTTP path with Siri confirmation.
enum MacLANClient {
    private static let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "lan-client")

    /// Finds the paired Mac on the local network and connects as a client.
    /// Returns a connected MCP client; the caller must disconnect it.
    static func connect(credentials: PhoneCredentials, timeout: Duration = .seconds(8)) async throws -> MCP.Client {
        let key = SymmetricKey(data: credentials.key)
        let device = credentials.device
        let name = await MainActor.run { UIDevice.current.name }
        let clientCreds = MobileDialer.paired(device: device, name: name, key: key, role: .client)
        let candidates = credentials.candidates(for: .localOnly)
        var lastError: Error?
        for candidate in candidates {
            if case .bonjour(let service) = candidate {
                let endpoint = NWEndpoint.service(
                    name: service,
                    type: MobileLink.serviceType,
                    domain: "local.",
                    interface: nil
                )
                do {
                    let session = try await MobileDialer.connect(to: endpoint, with: clientCreds, timeout: timeout)
                    let client = MCP.Client(name: "iMCP iOS", version: Bundle.main.shortVersionString ?? "unknown")
                    try await client.connect(transport: session.channel)
                    return client
                } catch {
                    lastError = error
                    log.error("LAN client dial failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        throw lastError ?? MacClientError.notReachable("no local route to the Mac")
    }
}
