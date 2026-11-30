import AppKit
import SwiftUI

/// One trusted client in Settings: its logo or icon, its name, and how iMCP trusts it.
struct TrustedAppRow: View {
    let client: ClientRecord
    let onRemove: () -> Void

    private var subtitle: String {
        if let signature = client.signature {
            return signature.publisher ?? "Team \(signature.team)"
        }
        return "Trusted by credential"
    }

    /// The installed app that has the signing identifier, if there is one.
    private var appURL: URL? {
        client.signature.flatMap {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.identifier)
        }
    }

    var body: some View {
        LabeledContent {
            Button("Remove", action: onRemove)
        } label: {
            RowLabel(title: client.displayName, subtitle: subtitle) {
                if let appURL {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                        .resizable()
                        .frame(width: 32, height: 32)
                        .accessibilityHidden(true)
                } else if client.signature == nil, let known = KnownClient.match(name: client.name) {
                    ClientLogo(client: known)
                } else {
                    SettingsIcon(symbol: "terminal.fill", color: .gray)
                }
            }
        }
    }
}
