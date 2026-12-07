import AppKit
import SwiftUI

/// The Remote Access tab: how AI apps and your devices reach this Mac from outside.
/// It shares the Setup Assistant's choices and checklists.
struct RemoteAccessSettingsView: View {
    @ObservedObject var serverController: ServerController
    @ObservedObject private var cloudflare: CloudflareTunnelController
    /// The Setup Assistant's model, which holds the chosen way and its live checklist state.
    @StateObject private var remote: OnboardingModel

    @State private var isConfirmingTailscaleLogOut = false
    @State private var isConfirmingCloudflareLogOut = false
    @State private var isChangingCloudflareAddress = false

    init(serverController: ServerController) {
        self.serverController = serverController
        self.cloudflare = serverController.cloudflareTunnel
        _remote = StateObject(
            wrappedValue: OnboardingModel(
                mode: .finishSetup,
                serverController: serverController,
                isEnabled: Binding(
                    get: { UserDefaults.standard.object(forKey: "isEnabled") as? Bool ?? true },
                    set: { UserDefaults.standard.set($0, forKey: "isEnabled") }
                )
            )
        )
    }

    var body: some View {
        Form {
            // The hub is how AI apps and the iPhone reach iMCP: it is always on and needs no choices.
            // Tailscale, Funnel and a custom Cloudflare address are set aside for now (Oliver, 2026-12-07);
            // their sections are commented out below, and their settings stay as they were.
            HubSettingsSection(hub: serverController.hub, cloudflare: cloudflare)
        }
        .formStyle(.grouped)
        .navigationTitle("Remote Access")
        .onAppear {
            remote.reset(mode: .finishSetup)
            #if DEBUG
                // Screenshots show a way's checklist without turning anything on.
                if let raw = UserDefaults.standard.string(forKey: "debugRemoteSelection"),
                    let choice = RemoteChoice.allCases.first(where: { String(describing: $0) == raw })
                {
                    remote.remoteSelection = choice
                }
            #endif
            cloudflare.refreshEnvironment()
        }
        .onDisappear { remote.windowWillClose() }
        .alert("Log out of Tailscale?", isPresented: $isConfirmingTailscaleLogOut) {
            Button("Log Out", role: .destructive) {
                serverController.logOutOfRemoteAccess()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your devices can't connect until iMCP logs in again.")
        }
        .alert("Log out of Cloudflare?", isPresented: $isConfirmingCloudflareLogOut) {
            Button("Log Out", role: .destructive) {
                cloudflare.logOut()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This stops the tunnel and removes the saved sign-in.")
        }
    }

    /* Set aside while the hub is the only way in (2026-12-07).
    // MARK: Tailscale

    private func tailscaleSection(_ choice: RemoteChoice) -> some View {
        Section {
            TailscaleChecklistView(
                inputs: remote.tailscaleInputs,
                openTailscalePage: remote.openTailscalePage,
                getSignInLink: { serverController.restartRemoteAccessNode() },
                compact: true
            )

            if case .running(let endpoint) = serverController.remoteAccessState {
                if choice == .funnel, endpoint.funnelCapabilityGranted == false {
                    FunnelACLGuidanceView(ipv4Address: endpoint.ipv4Address)
                }
                Button {
                    isConfirmingTailscaleLogOut = true
                } label: {
                    RowLabel(title: "Log out of Tailscale…") {
                        SettingsIcon(symbol: "rectangle.portrait.and.arrow.right", color: .red)
                    }
                }
                .buttonStyle(.plain)
            } else if case .needsApproval = serverController.remoteAccessState {
                Button {
                    isConfirmingTailscaleLogOut = true
                } label: {
                    RowLabel(title: "Log out of Tailscale…") {
                        SettingsIcon(symbol: "rectangle.portrait.and.arrow.right", color: .red)
                    }
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text(choice.summaryName)
        }
    }

    // MARK: Cloudflare

    private var cloudflareSection: some View {
        Section {
            CloudflareChecklistView(
                cloudflare: cloudflare,
                compact: true,
                showsAddressFields: isChangingCloudflareAddress
            )

            ForEach(cloudflare.legacyHostnames, id: \.self) { host in
                LabeledContent {
                    Button("Stop Serving") { cloudflare.stopServingLegacyHostname(host) }
                } label: {
                    RowLabel(title: "Old address", subtitle: "\(host) still works for connectors set up with it") {
                        SettingsIcon(symbol: "clock.arrow.circlepath", color: .gray)
                    }
                }
            }

            if cloudflare.account != nil {
                // The account's actions share one menu, as a paired device's do, so the row stays calm.
                // Changing the address shows its own two buttons until it's done.
                LabeledContent {
                    if isChangingCloudflareAddress, case .connected = cloudflare.state {
                        HStack {
                            Button("Cancel") {
                                if !cloudflare.configuredHostname.isEmpty {
                                    cloudflare.hostnameDraft = cloudflare.configuredHostname
                                }
                                isChangingCloudflareAddress = false
                            }
                            Button("Update and Reconnect") {
                                isChangingCloudflareAddress = false
                                Task { await cloudflare.provisionAndConnect() }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!isHostnameDirty)
                        }
                    } else {
                        Menu {
                            if case .connected = cloudflare.state {
                                Button("Change Address…") { isChangingCloudflareAddress = true }
                            }
                            Button("Refresh Domains") { Task { await cloudflare.refreshZones() } }
                            Divider()
                            Button("Log Out of Cloudflare…", role: .destructive) {
                                isConfirmingCloudflareLogOut = true
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Cloudflare account actions")
                    }
                } label: {
                    RowLabel(title: "Cloudflare account", subtitle: "Signed in") {
                        SettingsIcon(symbol: "person.crop.circle.fill", color: .orange)
                    }
                }
            }
        } header: {
            Text("Cloudflare Tunnel")
        } footer: {
            Text(
                "iMCP creates one tunnel and one address on your domain, and nothing else. Turning it off deletes both."
            )
        }
    }

    private var isHostnameDirty: Bool {
        guard let zone = cloudflare.selectedZone,
            let resolved = CloudflareTunnelController.resolvedHostname(
                input: cloudflare.hostnameDraft,
                zoneName: zone.name
            )
        else { return false }
        return resolved != cloudflare.configuredHostname
    }
}

    */
}

extension RemoteAccessServer.State {
    var endpoint: String? {
        if case .running(let endpoint) = self { endpoint.url } else { nil }
    }
}

/// Shows a copyable Tailscale ACL `nodeAttrs` snippet when the node lacks the `funnel` capability.
private struct FunnelACLGuidanceView: View {
    let ipv4Address: String
    @Environment(\.openURL) private var openURL

    private var snippet: String {
        FunnelPolicy.tailscaleNodeAttrsSnippet(ipv4Address: ipv4Address)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Tailscale must allow public addresses for this Mac", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.orange)
            HStack {
                Button("Copy Policy Snippet") {
                    copyToSettingsPasteboard(snippet)
                }
                Button("Open Tailscale Policy…") {
                    if let url = URL(string: "https://login.tailscale.com/admin/acls/file") {
                        openURL(url)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// The hub at the shared address: where connectors and the iPhone connect, which Mac serves them now,
/// and when each Mac last checked in. Nothing to set: every row only reports.
private struct HubSettingsSection: View {
    @ObservedObject var hub: HubController
    @ObservedObject var cloudflare: CloudflareTunnelController

    var body: some View {
        Section {
            if let identity = hub.identity {
                let address = FunnelPolicy.publicURL(host: identity.hubHost)
                LabeledContent {
                    Button("Copy") { copyToSettingsPasteboard(address) }
                } label: {
                    RowLabel(title: "Connector address", subtitle: address) {
                        SettingsIcon(symbol: "link", color: .teal)
                    }
                }
                RowLabel(title: "Serving now", subtitle: servingText(identity)) {
                    SettingsIcon(symbol: "arrow.triangle.branch", color: .blue)
                }
                RowLabel(title: "This Mac", subtitle: thisMacText(identity)) {
                    SettingsIcon(symbol: "laptopcomputer", color: thisMacHealthy ? .green : .orange)
                }
                ForEach(hub.peers) { peer in
                    RowLabel(title: peer.node, subtitle: seenText(peer.lastSeen)) {
                        SettingsIcon(symbol: "desktopcomputer", color: isRecent(peer.lastSeen) ? .green : .gray)
                    }
                }
            }
            if let error = hub.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        } header: {
            Text(hub.identity?.hubHost ?? "Hub")
        } footer: {
            Text(
                "AI apps and your iPhone connect to this address. Whichever of your Macs answers serves them, "
                    + "and the Macs share settings and app approvals."
            )
        }
    }

    private var thisMacHealthy: Bool {
        hub.lastError == nil && cloudflare.state.activeURL != nil
    }

    private func servingText(_ identity: HubIdentity) -> String {
        guard let serving = hub.serving else { return "Not known yet" }
        return serving == identity.node ? "This Mac (\(serving))" : serving
    }

    private func thisMacText(_ identity: HubIdentity) -> String {
        let tunnel: String =
            switch cloudflare.state {
            case .connected: "tunnel up"
            case .failed(let reason): "tunnel failed: \(reason)"
            case .off: "tunnel off"
            default: "tunnel starting"
            }
        guard let synced = hub.lastSync else { return "\(identity.nodeHost), \(tunnel)" }
        return "\(identity.nodeHost), \(tunnel), synced \(synced.formatted(.relative(presentation: .named)))"
    }

    private func isRecent(_ date: Date?) -> Bool {
        guard let date else { return false }
        return Date().timeIntervalSince(date) < 30
    }

    private func seenText(_ date: Date?) -> String {
        guard let date else { return "Not seen" }
        return isRecent(date) ? "Up" : "Last seen \(date.formatted(.relative(presentation: .named)))"
    }
}
