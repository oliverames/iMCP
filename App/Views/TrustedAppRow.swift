import AppKit
import SwiftUI

/// One trusted client in Settings: its logo or icon, its name, and how iMCP trusts it.
struct TrustedAppRow: View {
    let client: ClientRecord
    let onRemove: () -> Void
    @State private var appIcon: NSImage?

    private var subtitle: String {
        if let signature = client.signature {
            return signature.publisher ?? "Team \(signature.team)"
        }
        return "Trusted by credential"
    }

    var body: some View {
        LabeledContent {
            Button("Remove", action: onRemove)
        } label: {
            RowLabel(title: client.displayName, subtitle: subtitle) {
                if let appIcon {
                    Image(nsImage: appIcon)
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
        .task(id: client.signature?.identifier) {
            guard let identifier = client.signature?.identifier else {
                appIcon = nil
                return
            }
            appIcon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)
                .map { NSWorkspace.shared.icon(forFile: $0.path) }
        }
    }
}
