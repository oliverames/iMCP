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
        let selection = remote.remoteSelection

        Form {
            Section {
                Picker(
                    selection: Binding(get: { remote.remoteSelection }, set: { remote.choose($0) })
                ) {
                    ForEach(RemoteChoice.allCases, id: \.self) { choice in
                        Label(choice.summaryName, systemImage: choice.settingsSymbol).tag(choice)
                    }
                } label: {
                    RowLabel(title: "Reach this Mac", subtitle: selection.settingsCaption) {
                        SettingsIcon(symbol: selection.settingsSymbol, color: .blue)
                    }
                }
                .pickerStyle(.menu)
            } header: {
                Text("Access")
            }

            switch selection {
            case .local:
                EmptyView()
            case .tailscale, .funnel:
                tailscaleSection(selection)
            case .cloudflare:
                cloudflareSection
                FailoverSettingsSection(failover: serverController.failover, cloudflare: cloudflare)
            }

            if let url = serverController.activePublicURLs.first?.url {
                Section {
                    LabeledContent {
                        Button("Copy") { copyToSettingsPasteboard(url) }
                    } label: {
                        RowLabel(title: "Connector address", subtitle: url) {
                            SettingsIcon(symbol: "link", color: .teal)
                        }
                    }
                } header: {
                    Text("Public address")
                }
            }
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

/// Primary and fallback Macs that share the Cloudflare hostname.
/// At most three rows: this Mac's role, the other Mac's state, and Set Up Failover, which opens
/// a sheet for the names and the shared key.
private struct FailoverSettingsSection: View {
    @ObservedObject var failover: FailoverController
    @ObservedObject var cloudflare: CloudflareTunnelController
    @State private var setup: SetupRequest?

    private struct SetupRequest: Identifiable {
        let id = UUID()
        var role: FailoverRole?
    }

    var body: some View {
        Section {
            Picker(selection: Binding(get: { failover.role }, set: choose)) {
                ForEach(FailoverRole.allCases) { role in
                    Text(role.title).tag(role)
                }
            } label: {
                RowLabel(title: "This Mac", subtitle: roleCaption) {
                    SettingsIcon(symbol: "server.rack", color: .indigo)
                }
            }
            .pickerStyle(.menu)

            if failover.role != .off {
                LabeledContent {
                    // Until failover is set up there is nothing to check; Set Up Failover below is the next step.
                    if failover.isReady {
                        Button("Check Now") { failover.checkNow() }
                    }
                } label: {
                    RowLabel(title: peerTitle, subtitle: peerSummary) {
                        SettingsIcon(symbol: "desktopcomputer", color: peerColor)
                    }
                }
            }

            LabeledContent {
                Button("Set Up Failover…") { setup = SetupRequest(role: nil) }
            } label: {
                RowLabel(title: "Setup", subtitle: setupSummary) {
                    SettingsIcon(symbol: "key", color: failover.hasKey ? .gray : .orange)
                }
            }

            if let error = failover.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Failover")
        } footer: {
            Text("A fallback Mac takes over the address when the primary stops answering, and hands it back.")
        }
        .sheet(item: $setup) { request in
            FailoverSetupSheet(failover: failover, cloudflare: cloudflare, role: request.role)
        }
    }

    /// Picking a role on a Mac that isn't set up yet opens the setup sheet with that role chosen.
    private func choose(_ role: FailoverRole) {
        if role != .off, !failover.hasKey || failover.peerNode.isEmpty || failover.nodeDomain.isEmpty {
            setup = SetupRequest(role: role)
        } else {
            failover.setRole(role)
        }
    }

    private var setupSummary: String {
        guard let own = failover.ownHost else { return "Names and shared key" }
        return failover.hasKey ? own : "\(own) · no shared key yet"
    }

    private var address: String {
        cloudflare.configuredHostname.isEmpty ? "the address" : cloudflare.configuredHostname
    }

    /// The role, and who serves the address right now, in one line.
    private var roleCaption: String {
        switch failover.role {
        case .off:
            return "Only this Mac serves \(address)"
        case .primary:
            return failover.isServingShared ? "Serving \(address)" : "Primary; the other Mac is serving"
        case .fallback:
            return failover.isServingShared ? "Serving \(address) while the primary is away" : "Standing by"
        }
    }

    private var peerTitle: String {
        failover.peerNode.isEmpty ? "Other Mac" : failover.peerNode
    }

    private var peerSummary: String {
        switch failover.peerState {
        case .unknown:
            return failover.isReady ? "Checking…" : "Not set up"
        case .reachable:
            guard let synced = failover.lastGrantSync else { return "Answering" }
            return "Answering; connected apps shared at \(synced.formatted(date: .omitted, time: .shortened))"
        case .unreachable(_, let since, _):
            return "Not answering since \(since.formatted(date: .omitted, time: .shortened))"
        }
    }

    private var peerColor: Color {
        switch failover.peerState {
        case .unknown: .gray
        case .reachable: .green
        case .unreachable: .orange
        }
    }
}
