import AppKit
import SwiftUI

/// Asks the person to approve a client, laid out like a macOS alert:
/// the app's icon, a bold message, explanatory text, and full-width buttons, all centered.
///
/// Fork-only: the layout follows the system alerts of macOS 26 and later,
/// with Liquid Glass buttons there and bordered ones before.
struct ConnectionApprovalView: View {
    let request: ClientCredentialStore.Request
    let enabledServiceNames: [String]
    let onApprove: (Bool) -> Void  // Bool parameter is for "always allow"
    let onDeny: () -> Void

    /// How long the Allow buttons stay off after the dialog appears.
    ///
    /// The dialog takes focus when it opens,
    /// so a click or a key press meant for another window could land on it.
    static let allowDelay: Duration = .seconds(1)

    /// The width of an alert's content, as in a system alert.
    static let width: CGFloat = 300

    @State private var alwaysAllow = false
    @State private var canAllow = false

    var body: some View {
        VStack(spacing: 14) {
            AppIcon(
                label: request.clientApplicationURL.map { FileManager.default.displayName(atPath: $0.path) } ?? "iMCP",
                isUnverified: request.verifiedClient == nil
            ) {
                Image(
                    nsImage: request.clientApplicationURL.map { NSWorkspace.shared.icon(forFile: $0.path) }
                        ?? NSApp.applicationIconImage
                )
                .resizable()
            }

            VStack(spacing: 6) {
                Text(request.title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                if let client = request.verifiedClient, let publisher = request.verifiedPublisher,
                    let accessibilityLabel = request.verifiedPublisherAccessibilityLabel
                {
                    Label {
                        Text(publisher)
                    } icon: {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    }
                    .font(.callout)
                    .help("Team \(client.signature.team)")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityLabel)
                    .accessibilityValue("Team \(client.signature.team)")
                }

                ForEach(notes, id: \.self) { note in
                    Text(note)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Fork-only: the pairing code replaces upstream's credential to copy.
            if let code = request.displayedPairingCode {
                Text(code)
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .accessibilityLabel("Pairing code \(code)")
            }

            VStack(spacing: 4) {
                if request.canAlwaysAllow {
                    Toggle(request.alwaysAllowLabel, isOn: $alwaysAllow)
                        .toggleStyle(.checkbox)
                }
                if let note = request.alwaysAllowNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Neither button is the default, so that Return doesn't answer the dialog.
            HStack(spacing: 8) {
                Button {
                    onDeny()
                } label: {
                    Text("Don’t Allow").frame(maxWidth: .infinity)
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    onApprove(alwaysAllow && request.canAlwaysAllow)
                } label: {
                    Text("Allow").frame(maxWidth: .infinity)
                }
                .disabled(!canAllow)
            }
            .alertButtons()
            .padding(.top, 4)
        }
        .task {
            guard (try? await Task.sleep(for: Self.allowDelay)) != nil else { return }
            canAllow = true
        }
        .approvalAlertFrame()
    }

    /// The lines between the title and the checkbox.
    private var notes: [String] {
        [
            request.identityNote,
            ClientCredentialStore.Request.servicesNote(for: enabledServiceNames),
            request.sharedAccessNote,
            request.legacyNameNote,
        ].compactMap { $0 }
    }
}

extension View {
    /// The padding, width and background of an approval alert, shared by both approval dialogs.
    func approvalAlertFrame() -> some View {
        self
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 18)
            .frame(width: ConnectionApprovalView.width)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color(NSColor.windowBackgroundColor))
    }

    /// Large capsule buttons: Liquid Glass on macOS 26 and later, bordered before it.
    @ViewBuilder
    func alertButtons() -> some View {
        let base = self.controlSize(.large).buttonBorderShape(.capsule)
        if #available(macOS 26, *) {
            base.buttonStyle(.glass)
        } else {
            base.buttonStyle(.bordered)
        }
    }
}

/// The icon at the top of an approval alert,
/// with a caution badge for a client that iMCP couldn't verify.
struct AppIcon<Icon: View>: View {
    let label: String
    let isUnverified: Bool
    @ViewBuilder var icon: () -> Icon

    var body: some View {
        icon()
            .frame(width: 64, height: 64)
            .overlay(alignment: .bottomTrailing) {
                if isUnverified {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .yellow)
                        .font(.system(size: 24))
                        .offset(x: 4, y: 4)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isUnverified ? "Caution: unverified app" : label)
    }
}

@MainActor
class ConnectionApprovalWindowController: NSObject, NSWindowDelegate {
    /// Open approval windows, keyed by approval key.
    /// Several clients can ask for approval at once,
    /// so each one gets its own window and its own close path.
    private var windows: [String: NSWindow] = [:]
    /// Deny handlers for windows the user closes with the title bar button
    /// instead of answering. Removed once a window has been answered.
    private var denyHandlers: [String: () -> Void] = [:]

    func showApprovalWindow(
        id: String,
        request: ClientCredentialStore.Request,
        enabledServiceNames: [String],
        onApprove: @escaping (Bool) -> Void,
        onDeny: @escaping () -> Void
    ) {
        let approvalView = ConnectionApprovalView(
            request: request,
            enabledServiceNames: enabledServiceNames,
            onApprove: { [weak self] alwaysTrust in
                self?.denyHandlers.removeValue(forKey: id)
                onApprove(alwaysTrust)
                self?.closeWindow(for: id)
            },
            onDeny: { [weak self] in
                self?.denyHandlers.removeValue(forKey: id)
                onDeny()
                self?.closeWindow(for: id)
            }
        )
        present(approvalView, id: id, title: "Connection Request", asAlert: true, onDeny: onDeny)
    }

    /// Asks the owner to approve an app that wants public access through OAuth.
    func showOAuthApprovalWindow(
        id: String,
        request: OAuthApprovalRequest,
        enabledServiceNames: [String],
        checkCode: @escaping (String) -> OAuthCodeCheck,
        onApprove: @escaping (Bool, String) -> Void,
        onDeny: @escaping () -> Void
    ) {
        let view = OAuthApprovalView(
            request: request,
            enabledServiceNames: enabledServiceNames,
            checkCode: checkCode,
            onApprove: { [weak self] readOnly, code in
                self?.denyHandlers.removeValue(forKey: id)
                onApprove(readOnly, code)
                self?.closeWindow(for: id)
            },
            onDeny: { [weak self] in
                self?.denyHandlers.removeValue(forKey: id)
                onDeny()
                self?.closeWindow(for: id)
            }
        )
        present(view, id: id, title: "App Access Request", asAlert: true, onDeny: onDeny)
    }

    private func present<Content: View>(
        _ approvalView: Content,
        id: String,
        title: String,
        asAlert: Bool = false,
        onDeny: @escaping () -> Void
    ) {
        // Replace any stale window for the same key.
        closeWindow(for: id)

        // Create the hosting controller
        let hostingController = NSHostingController(rootView: approvalView)

        // Size the window to fit the view, which grows with its notes.
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: hostingController.view.fittingSize),
            // An alert has no window buttons: Don't Allow or Escape answers it.
            styleMask: asAlert ? [.titled, .fullSizeContentView] : [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentViewController = hostingController
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.isMovableByWindowBackground = true
        window.delegate = self
        if asAlert {
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = true
            }
        }

        // Initial centering
        window.center()

        // Store references
        let cascadeIndex = windows.count
        windows[id] = window
        denyHandlers[id] = onDeny

        // Activate the app first
        NSApp.activate(ignoringOtherApps: true)

        // Show the window
        window.makeKeyAndOrderFront(nil)

        // Center again after showing to ensure proper positioning.
        // Offset each additional window so concurrent requests
        // do not hide each other.
        Task { @MainActor in
            if let screen = NSScreen.main {
                let screenRect = screen.visibleFrame
                let windowRect = window.frame
                let offset = CGFloat(cascadeIndex) * 24
                let x = (screenRect.width - windowRect.width) / 2 + screenRect.origin.x + offset
                let y = (screenRect.height - windowRect.height) / 2 + screenRect.origin.y - offset
                window.setFrameOrigin(NSPoint(x: x, y: y))
            }
        }
    }

    func closeWindow(for id: String) {
        denyHandlers.removeValue(forKey: id)
        guard let window = windows.removeValue(forKey: id) else { return }
        window.delegate = nil
        window.close()
    }

    /// Treat closing a window with the title bar button as a denial,
    /// so the waiting connection is released instead of hanging forever.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
            let id = windows.first(where: { $0.value === window })?.key
        else { return }

        windows.removeValue(forKey: id)
        window.delegate = nil
        denyHandlers.removeValue(forKey: id)?()
    }
}

#Preview("Verified tool") {
    ConnectionApprovalView(
        request: .init(
            claimedName: "claude-code",
            record: nil,
            hasUnrecognizedCredential: false,
            wasTrustedByName: false,
            verification: .verified(
                VerifiedClient(
                    signature: ClientSignature(
                        identifier: "com.anthropic.claude-code",
                        team: "Q6L2SF6YDW",
                        publisher: "Anthropic PBC"
                    ),
                    isApplication: false
                )
            )
        ),
        enabledServiceNames: ["Calendar", "Contacts", "Reminders"],
        onApprove: { _ in },
        onDeny: {}
    )
}

#Preview("Verified app, no organization") {
    ConnectionApprovalView(
        request: .init(
            claimedName: "Claude",
            record: nil,
            hasUnrecognizedCredential: false,
            wasTrustedByName: true,
            verification: .verified(
                VerifiedClient(
                    signature: ClientSignature(identifier: "com.example.app", team: "ABCDE12345"),
                    isApplication: true
                )
            )
        ),
        enabledServiceNames: [],
        onApprove: { _ in },
        onDeny: {}
    )
}

#Preview("Unverified") {
    ConnectionApprovalView(
        request: .init(
            claimedName: "node-test",
            record: nil,
            hasUnrecognizedCredential: false,
            wasTrustedByName: false,
            verification: .failed(.debuggable)
        ),
        enabledServiceNames: ["Calendar", "Contacts", "Reminders"],
        onApprove: { _ in },
        onDeny: {}
    )
}

#Preview("Pairing") {
    ConnectionApprovalView(
        request: .init(
            claimedName: "orchestrator-livecheck",
            record: nil,
            hasUnrecognizedCredential: false,
            wasTrustedByName: false,
            verification: .unidentified,
            pairing: .init(code: "042917", credentialID: "abc", expiresAt: .now.addingTimeInterval(120))
        ),
        enabledServiceNames: ["Calendar", "Contacts", "Reminders"],
        onApprove: { _ in },
        onDeny: {}
    )
}

#Preview("Known credential") {
    ConnectionApprovalView(
        request: .init(
            claimedName: "Claude",
            record: ClientRecord(id: "abc", name: "Claude Desktop", issuedAt: .now, isTrusted: false),
            hasUnrecognizedCredential: false,
            wasTrustedByName: false,
            verification: .unidentified
        ),
        enabledServiceNames: ["Calendar"],
        onApprove: { _ in },
        onDeny: {}
    )
}

#Preview("Unknown credential") {
    ConnectionApprovalView(
        request: .init(
            claimedName: "Cursor",
            record: nil,
            hasUnrecognizedCredential: true,
            wasTrustedByName: true,
            verification: .unidentified
        ),
        enabledServiceNames: ["Calendar", "Contacts"],
        onApprove: { _ in },
        onDeny: {}
    )
}
