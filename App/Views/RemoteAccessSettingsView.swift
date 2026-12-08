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
            Text("Your devices can't connect until MCP Pro logs in again.")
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
                "MCP Pro creates one tunnel and one address on your domain, and nothing else. Turning it off deletes both."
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

/// The hub at the shared address: where connectors and the iPhone connect, which Mac serves them now, and each Mac
/// in the order they serve, with its nickname. Each Mac's menu renames it, pauses it, moves it, or forgets it.
/// The arrangement is kept by the hub, so every Mac shows the same. Trust is per Mac: another Mac's settings and
/// approvals are taken only once this Mac trusts its signing key.
private struct HubSettingsSection: View {
    @ObservedObject var hub: HubController
    @ObservedObject var cloudflare: CloudflareTunnelController

    @State private var renaming: String?
    @State private var nickname = ""
    @State private var forgetting: String?
    @State private var trusting: String?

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
        if let identity = hub.identity {
            let nodes = hub.arrangedNodes
            Section {
                ForEach(Array(nodes.enumerated()), id: \.element) { index, node in
                    macRow(node, identity: identity, index: index, count: nodes.count)
                }
            } header: {
                Text("Macs")
            } footer: {
                Text(
                    "The first Mac that answers serves AI apps, in this order. A paused Mac keeps sharing settings "
                        + "but serves nothing while another Mac can. Names show on every Mac."
                )
            }
            .alert("Rename Mac", isPresented: isRenaming) {
                TextField("Name", text: $nickname)
                Button("Rename") {
                    if let node = renaming { Task { await hub.rename(node, to: nickname) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Leave it empty to use \(renaming ?? "its") name.")
            }
            .alert(
                "Forget \(forgetting.map(hub.macs.name(for:)) ?? "this Mac")?",
                isPresented: isForgetting
            ) {
                Button("Forget", role: .destructive) {
                    if let node = forgetting { Task { await hub.forget(node) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    "The hub stops sending it requests and drops its approvals, and this Mac stops trusting its key. "
                        + "If it is still running, it joins again."
                )
            }
            .alert(
                "Trust \(trusting.map(hub.macs.name(for:)) ?? "this Mac")?",
                isPresented: isTrusting
            ) {
                Button("Trust") {
                    if let node = trusting { Task { await hub.trust(node) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(trustMessage(trusting))
            }
        }
    }

    @ViewBuilder
    private func macRow(_ node: String, identity: HubIdentity, index: Int, count: Int) -> some View {
        let isThisMac = node == identity.node
        let paused = hub.macs.isPaused(node)
        LabeledContent {
            HStack {
                if !isThisMac && needsTrust(node) {
                    Button("Trust…") { trusting = node }
                }
                Menu {
                    Button("Rename…") {
                        nickname = hub.macs.nicknames[node] ?? ""
                        renaming = node
                    }
                    Button(paused ? "Resume Serving" : "Pause Serving") {
                        Task { await hub.setPaused(node, !paused) }
                    }
                    Divider()
                    Button("Move Up") { Task { await hub.move(node, by: -1) } }
                        .disabled(index == 0)
                    Button("Move Down") { Task { await hub.move(node, by: 1) } }
                        .disabled(index == count - 1)
                    if !isThisMac {
                        Divider()
                        Button("Forget…", role: .destructive) { forgetting = node }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Actions for \(hub.macs.name(for: node))")
            }
        } label: {
            RowLabel(title: hub.macs.name(for: node), subtitle: macSubtitle(node, identity: identity, paused: paused)) {
                SettingsIcon(
                    symbol: isThisMac ? "laptopcomputer" : "desktopcomputer",
                    color: paused
                        ? .gray : (macHealthy(node, identity: identity) && !needsTrust(node) ? .green : .orange)
                )
            }
        }
    }

    private var isRenaming: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var isForgetting: Binding<Bool> {
        Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })
    }

    private var isTrusting: Binding<Bool> {
        Binding(get: { trusting != nil }, set: { if !$0 { trusting = nil } })
    }

    private func trust(of node: String) -> HubPeerTrust? {
        hub.peers.first { $0.node == node }?.trust
    }

    /// A Mac whose key this Mac doesn't trust, so its settings and approvals aren't taken.
    private func needsTrust(_ node: String) -> Bool {
        switch trust(of: node) {
        case .notTrusted, .keyChanged: true
        default: false
        }
    }

    private func trustMessage(_ node: String?) -> String {
        let check = "Check that this matches the key shown for This Mac in MCP Pro on that Mac."
        switch node.flatMap(trust(of:)) {
        case .keyChanged(let fingerprint):
            return
                "Its key changed to \(fingerprint). Trust the new key only if you reset MCP Pro on that Mac. \(check)"
        case .notTrusted(let fingerprint):
            return "Its key is \(fingerprint). \(check) MCP Pro then shares settings and app approvals with it."
        default:
            return check
        }
    }

    private func macHealthy(_ node: String, identity: HubIdentity) -> Bool {
        if node == identity.node { return hub.lastError == nil && cloudflare.state.activeURL != nil }
        return isRecent(hub.peers.first { $0.node == node }?.lastSeen)
    }

    /// The Mac's node name when a nickname hides it, then this Mac's tunnel and sync, or when another Mac was seen.
    private func macSubtitle(_ node: String, identity: HubIdentity, paused: Bool) -> String {
        var parts: [String] = []
        if hub.macs.name(for: node) != node { parts.append(node) }
        if node == identity.node {
            parts.append("This Mac")
            parts.append(thisMacText(identity))
            if let key = hub.signingPublicKey { parts.append("key \(HubSigning.fingerprint(key))") }
        } else {
            parts.append(seenText(hub.peers.first { $0.node == node }?.lastSeen))
            switch trust(of: node) {
            case .notTrusted(let fingerprint): parts.append("not trusted, key \(fingerprint)")
            case .keyChanged(let fingerprint): parts.append("key changed to \(fingerprint), not trusted")
            case .noKey: parts.append("not trusted until MCP Pro is updated on it")
            case .trusted, nil: break
            }
        }
        if paused { parts.append("paused") }
        return parts.joined(separator: ", ")
    }

    private func servingText(_ identity: HubIdentity) -> String {
        guard let serving = hub.serving else { return "Not known yet" }
        let name = hub.macs.name(for: serving)
        return serving == identity.node ? "This Mac (\(name))" : name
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
