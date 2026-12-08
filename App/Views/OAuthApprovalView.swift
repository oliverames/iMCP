import AppKit
import SwiftUI

/// Asks the owner to let a cloud app use iMCP, in the same alert as ``ConnectionApprovalView``:
/// the app's icon, a bold question, where the approval goes back to, a field for the code that the
/// owner's browser shows, a checkbox that lets it make changes, and Don't Allow and Allow.
///
/// Registration is open, so the name, and even a claude.ai redirect, can come from anyone: the authorization
/// code goes to whoever polls for it, not to the redirect's site. The window therefore shows the name only as
/// the app's claim, shows the full redirect, and never shows the code. Allow turns on only after the owner
/// types the code from their own browser, and the authority, not this view, compares it.
struct OAuthApprovalView: View {
    let request: OAuthApprovalRequest
    let enabledServiceNames: [String]
    /// Compares a typed code with the request's code, in the authority.
    let checkCode: (String) -> OAuthCodeCheck
    /// The parameters are whether the app may only read, and the code that the owner typed.
    let onApprove: (Bool, String) -> Void
    let onDeny: () -> Void

    private enum CodeState: Equatable {
        case incomplete
        case matched
        case wrong(attemptsLeft: Int)
    }

    @State private var readOnly: Bool
    @State private var canAllow = false
    @State private var typedCode = ""
    @State private var codeState = CodeState.incomplete

    init(
        request: OAuthApprovalRequest,
        enabledServiceNames: [String],
        checkCode: @escaping (String) -> OAuthCodeCheck,
        onApprove: @escaping (Bool, String) -> Void,
        onDeny: @escaping () -> Void
    ) {
        self.request = request
        self.enabledServiceNames = enabledServiceNames
        self.checkCode = checkCode
        self.onApprove = onApprove
        self.onDeny = onDeny
        // The choice starts where the app's request is: read-only unless it asked for `mcp:write`.
        _readOnly = State(initialValue: request.defaultReadOnly)
    }

    var body: some View {
        VStack(spacing: 14) {
            icon

            VStack(spacing: 6) {
                Text("Allow “\(request.clientName)” to use MCP Pro?")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                Text("That is the name the app gave itself. It returns to \(request.displayedRedirect)")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Text("It will use MCP Pro over the internet. Access lasts until you revoke it in Settings.")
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

            VStack(spacing: 4) {
                TextField("Code from your browser", text: $typedCode)
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)
                    .accessibilityLabel("Six-digit code from your browser")
                    .onChange(of: typedCode) { _, newValue in codeChanged(newValue) }
                Text(codeNote)
                    .font(.caption)
                    .foregroundStyle(codeState == .incomplete || codeState == .matched ? Color.secondary : Color.orange)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 4) {
                if request.canGrantFullAccess {
                    Toggle(
                        "Allow it to make changes",
                        isOn: Binding(get: { !readOnly }, set: { readOnly = !$0 })
                    )
                    .toggleStyle(.checkbox)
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
                        Text("This app identifies itself with a web address, which MCP Pro didn’t register.")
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
                    onApprove(readOnly || !request.canGrantFullAccess, typedCode)
                } label: {
                    Text("Allow").frame(maxWidth: .infinity)
                }
                .disabled(!canAllow || codeState != .matched)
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

    /// Keeps the field to six digits, and asks the authority once all six are there.
    private func codeChanged(_ value: String) {
        let digits = String(value.filter(\.isASCII).filter(\.isNumber).prefix(ConfirmationCode.digitCount))
        guard digits == value else {
            // Setting the text runs this again with the cleaned value.
            typedCode = digits
            return
        }
        guard digits.count == ConfirmationCode.digitCount else {
            if codeState == .matched { codeState = .incomplete }
            return
        }
        switch checkCode(digits) {
        case .accepted:
            codeState = .matched
        case .rejected(let left):
            codeState = .wrong(attemptsLeft: left)
            typedCode = ""
        case .exhausted:
            // Too many wrong codes, or the request ended: the authority has denied it.
            onDeny()
        }
    }

    private var codeNote: String {
        switch codeState {
        case .incomplete:
            return "Type the code that your browser shows. If no browser of yours is showing one, don’t allow."
        case .matched:
            return "The code matches."
        case .wrong(let left):
            return "That code didn’t match. \(left) \(left == 1 ? "try" : "tries") left."
        }
    }

    @ViewBuilder
    private var icon: some View {
        // A redirect to a known product's site may pick its logo, but nothing about it is verified,
        // so the caution badge shows whenever there is a warning.
        let needsCaution = !request.warnings.isEmpty
        if let known = request.knownApp {
            AppIcon(label: request.clientName, isUnverified: needsCaution) {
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
            : "Such as adding notes or events, where each service allows changes."
    }

    private var servicesSummary: String {
        switch enabledServiceNames.count {
        case 0: "No services are turned on in MCP Pro, so it can’t use any tools yet."
        case 1: "It can use 1 service:"
        default: "It can use \(enabledServiceNames.count) services:"
        }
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
        checkCode: { $0 == "292982" ? .accepted : .rejected(attemptsLeft: 4) },
        onApprove: { _, _ in },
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
        checkCode: { _ in .rejected(attemptsLeft: 4) },
        onApprove: { _, _ in },
        onDeny: {}
    )
}
