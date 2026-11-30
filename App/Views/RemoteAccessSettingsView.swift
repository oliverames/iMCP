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
            CloudflareChecklistView(cloudflare: cloudflare, compact: true)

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
                HStack {
                    if case .connected = cloudflare.state, isHostnameDirty {
                        Button("Update and Reconnect") { Task { await cloudflare.provisionAndConnect() } }
                    }
                    Button("Refresh Domains") { Task { await cloudflare.refreshZones() } }
                    Button("Log Out of Cloudflare…", role: .destructive) { isConfirmingCloudflareLogOut = true }
                    Spacer(minLength: 0)
                }
                .buttonStyle(.bordered)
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
private struct FailoverSettingsSection: View {
    @ObservedObject var failover: FailoverController
    @ObservedObject var cloudflare: CloudflareTunnelController
    @State private var keyDraft = ""
    @State private var keyRejected = false
    // Names apply on Return, so a half-typed name never provisions a DNS record.
    @State private var ownDraft = ""
    @State private var peerDraft = ""
    @State private var domainDraft = ""

    var body: some View {
        Section {
            Picker(selection: Binding(get: { failover.role }, set: { failover.setRole($0) })) {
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
                LabeledContent("This Mac's name") {
                    TextField("macbook-pro", text: $ownDraft)
                        .onSubmit { failover.ownNode = ownDraft }
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 220)
                }
                LabeledContent("Other Mac's name") {
                    TextField("home-server", text: $peerDraft)
                        .onSubmit { failover.peerNode = peerDraft }
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 220)
                }
                LabeledContent("Domain for each Mac") {
                    TextField("imcp.dev", text: $domainDraft)
                        .onSubmit { failover.nodeDomain = domainDraft }
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 220)
                }
                if let own = failover.ownHost {
                    LabeledContent("This Mac's address", value: own)
                }
                if !failover.hasKey {
                    LabeledContent("Shared key") {
                        HStack {
                            SecureField("Base64, same on both Macs", text: $keyDraft)
                                .frame(maxWidth: 220)
                            Button("Save") {
                                keyRejected = !failover.setKey(base64: keyDraft)
                                if !keyRejected { keyDraft = "" }
                            }
                            .disabled(keyDraft.isEmpty)
                        }
                    }
                    if keyRejected {
                        Text("The key must be base64 and at least 16 bytes.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                LabeledContent("Other Mac") {
                    HStack(spacing: 6) {
                        Text(peerSummary).foregroundStyle(.secondary)
                        Button("Check Now") { failover.checkNow() }
                            .disabled(!failover.isReady)
                    }
                }
                LabeledContent(
                    "Serving \(cloudflare.configuredHostname.isEmpty ? "the shared address" : cloudflare.configuredHostname)"
                ) {
                    Text(failover.isServingShared ? "This Mac" : "Other Mac")
                        .foregroundStyle(.secondary)
                }
                if let synced = failover.lastGrantSync {
                    LabeledContent("Connected apps shared", value: synced.formatted(date: .omitted, time: .shortened))
                }
                if let error = failover.lastError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
        } header: {
            Text("Failover")
                .onAppear {
                    ownDraft = failover.ownNode
                    peerDraft = failover.peerNode
                    domainDraft = failover.nodeDomain
                }
        } footer: {
            Text(
                "Run iMCP on two Macs with the same Cloudflare address. The primary serves it. The fallback takes over when the primary stops answering, and hands it back when the primary returns. Connected apps carry over."
            )
        }
    }

    private var roleCaption: String {
        switch failover.role {
        case .off: "Only this Mac serves the address"
        case .primary: "Serves the address first"
        case .fallback: "Takes over when the primary is away"
        }
    }

    private var peerSummary: String {
        switch failover.peerState {
        case .unknown:
            return failover.isReady ? "Checking…" : "Not set up"
        case .reachable(_, let at):
            return "Reachable, \(at.formatted(date: .omitted, time: .shortened))"
        case .unreachable(let failures, let since, _):
            return "Not answering since \(since.formatted(date: .omitted, time: .shortened)) (\(failures)×)"
        }
    }
}
