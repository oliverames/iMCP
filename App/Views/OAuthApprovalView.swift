import AppKit
import SwiftUI

/// Asks the owner to let a cloud app use iMCP, in the same alert as ``ConnectionApprovalView``:
/// the app's icon, a bold question, the site it comes from, the confirmation code,
/// the choice of read and write or read only, and Don't Allow and Allow.
///
/// The app chooses its name freely, so the site that the approval goes back to is the part to check.
/// A well-known product shows its own name and logo, and no warning about having registered itself.
struct OAuthApprovalView: View {
    let request: OAuthApprovalRequest
    let enabledServiceNames: [String]
    /// The parameter is whether the app may only read.
    let onApprove: (Bool) -> Void
    let onDeny: () -> Void

    @State private var readOnly: Bool
    @State private var canAllow = false

    init(
        request: OAuthApprovalRequest,
        enabledServiceNames: [String],
        onApprove: @escaping (Bool) -> Void,
        onDeny: @escaping () -> Void
    ) {
        self.request = request
        self.enabledServiceNames = enabledServiceNames
        self.onApprove = onApprove
        self.onDeny = onDeny
        // The choice starts where the app's request is: read-only unless it asked for `mcp:write`.
        _readOnly = State(initialValue: request.defaultReadOnly)
    }

    private var displayName: String { request.knownApp?.name ?? request.clientName }

    var body: some View {
        VStack(spacing: 14) {
            icon

            VStack(spacing: 6) {
                Text("Allow “\(displayName)” to use iMCP?")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                if request.knownApp != nil {
                    Label {
                        Text(request.displayedRedirect)
                    } icon: {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    }
                    .font(.callout)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Connecting through \(request.displayedRedirect)")
                } else {
                    Text("Connecting through \(request.displayedRedirect)")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .truncationMode(.middle)
                }

                Text("It will use iMCP over the internet. Access lasts until you revoke it in Settings.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(request.warnings, id: \.self) { warning in
                    Text(warning)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(spacing: 2) {
                Text(ConfirmationCode.grouped(request.verificationCode))
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityLabel("Confirmation code \(ConfirmationCode.grouped(request.verificationCode))")
                Text("Allow only if your browser shows this code.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 4) {
                if request.canGrantFullAccess {
                    AccessChoice(readOnly: $readOnly)
                }
                Text(readOnlyNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            DisclosureGroup("Details") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(servicesSummary)
                    if !enabledServiceNames.isEmpty {
                        Text(ListFormatter.localizedString(byJoining: enabledServiceNames))
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Returns to", value: request.redirectURI)
                    LabeledContent("Client ID", value: request.clientID)
                    if request.usesMetadataDocument {
                        Text("This app identifies itself with a web address, which iMCP didn’t register.")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            .font(.callout)

            // Neither button is the default, so that Return doesn't answer the dialog.
            HStack(spacing: 8) {
                Button {
                    onDeny()
                } label: {
                    Text("Don’t Allow").frame(maxWidth: .infinity)
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    onApprove(readOnly || !request.canGrantFullAccess)
                } label: {
                    Text("Allow").frame(maxWidth: .infinity)
                }
                .disabled(!canAllow)
            }
            .alertButtons()
            .padding(.top, 4)
        }
        .task {
            guard (try? await Task.sleep(for: ConnectionApprovalView.allowDelay)) != nil else { return }
            canAllow = true
        }
        .approvalAlertFrame()
    }

    @ViewBuilder
    private var icon: some View {
        let needsCaution = request.knownApp == nil
        if let known = request.knownApp {
            AppIcon(label: known.name, isUnverified: false) {
                if let client = known.client {
                    ClientLogo(client: client, size: 64)
                } else {
                    SettingsIcon(symbol: known.symbol, color: .gray, size: 64)
                }
            }
        } else {
            AppIcon(label: request.clientName, isUnverified: needsCaution) {
                Image(nsImage: NSApp.applicationIconImage).resizable()
            }
        }
    }

    private var readOnlyNote: String {
        if !request.canGrantFullAccess {
            return "It asked for read-only access, so that is all it can get."
        }
        return readOnly
            ? "It can look at your data but can’t change anything. You can change this later in Settings."
            : "It can also make changes, such as adding notes or events, where each service allows changes."
    }

    private var servicesSummary: String {
        switch enabledServiceNames.count {
        case 0: "No services are turned on in iMCP, so it can’t use any tools yet."
        case 1: "It can use 1 service:"
        default: "It can use \(enabledServiceNames.count) services:"
        }
    }
}

/// Read and write or read only, as two capsules shaped like the alert's buttons below them.
/// The chosen one is tinted and outlined in the accent color.
private struct AccessChoice: View {
    @Binding var readOnly: Bool

    var body: some View {
        HStack(spacing: 8) {
            option("Read and write", symbol: "square.and.pencil", isReadOnly: false)
            option("Read only", symbol: "eye", isReadOnly: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Access")
    }

    private func option(_ title: String, symbol: String, isReadOnly: Bool) -> some View {
        let isSelected = readOnly == isReadOnly
        return Button {
            readOnly = isReadOnly
        } label: {
            Label(title, systemImage: symbol)
                .font(.callout.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(Capsule().fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05)))
                .overlay(Capsule().strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(.snappy(duration: 0.15), value: isSelected)
    }
}

#Preview("Claude") {
    OAuthApprovalView(
        request: OAuthApprovalRequest(
            id: "a",
            clientName: "Claude",
            redirectHost: "claude.ai",
            usesMetadataDocument: false,
            redirectsToThisMac: false,
            clientID: "imcpc_IWvdupAbCdEf",
            redirectURI: "https://claude.ai/api/mcp/auth_callback",
            verificationCode: "292982",
            isNewSelfRegisteredApp: true
        ),
        enabledServiceNames: ["Calendar", "Contacts", "Mail", "Notes", "Reminders"],
        onApprove: { _ in },
        onDeny: {}
    )
}

#Preview("Unknown app") {
    OAuthApprovalView(
        request: OAuthApprovalRequest(
            id: "b",
            clientName: "Some Tool",
            redirectHost: "tool.example",
            usesMetadataDocument: false,
            redirectsToThisMac: false,
            clientID: "imcpc_xyz",
            redirectURI: "https://tool.example/callback",
            verificationCode: "104857",
            isNewSelfRegisteredApp: true,
            requestedScope: "mcp:read"
        ),
        enabledServiceNames: ["Calendar"],
        onApprove: { _ in },
        onDeny: {}
    )
}
