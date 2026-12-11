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
    @State private var isShowingTailscaleSignIn = false
    @StateObject private var tailscaleAccess = TailscaleAccessController()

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
            // A Mac that joined a hub (Oliver's own Macs, through the dev bootstrap) is reached through it.
            // Everyone else starts with Tailscale, and can use their own Cloudflare domain instead.
            if serverController.hub.identity != nil {
                HubSettingsSection(hub: serverController.hub, cloudflare: cloudflare)
            } else if remote.remoteSelection == .cloudflare {
                cloudflareSection
                Section {
                    Button("Use Tailscale Instead") { remote.choose(.funnel) }
                }
                publicAddressSection
                advancedJoinHubSection
            } else {
                tailscaleSection
                publicAddressSection
                advancedSection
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
        .sheet(isPresented: $isShowingTailscaleSignIn) {
            TailscaleSignInSheet(remote: remote, serverController: serverController) {
                isShowingTailscaleSignIn = false
            }
        }
        .alert("Log out of Tailscale?", isPresented: $isConfirmingTailscaleLogOut) {
            Button("Log Out", role: .destructive) {
                serverController.logOutOfRemoteAccess()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your devices can't connect until iMCP+ logs in again.")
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

    /// Tailscale is the default way in: iMCP+ joins the person's tailnet as its own device, and Funnel gives it a
    /// public https address that cloud apps can reach. Tailscale's free Personal plan covers it.
    private var tailscaleSection: some View {
        Section {
            switch serverController.remoteAccessState {
            case .running(let endpoint):
                RowLabel(title: "Tailscale is on", subtitle: "iMCP+ is a device on your tailnet") {
                    SettingsIcon(symbol: "lock.shield", color: .indigo)
                }
                if remote.remoteSelection == .funnel, endpoint.funnelCapabilityGranted == false {
                    FunnelACLGuidanceView(ipv4Address: endpoint.ipv4Address)
                    TailscaleAutoEnable(access: tailscaleAccess, target: endpoint.ipv4Address, compact: true)
                        .onChange(of: tailscaleAccess.phase) {
                            if tailscaleAccess.phase == .done {
                                serverController.refreshRemoteMobileConfiguration()
                            }
                        }
                }
                Toggle(
                    isOn: Binding(
                        get: { remote.remoteSelection == .funnel },
                        set: { remote.choose($0 ? .funnel : .tailscale) }
                    )
                ) {
                    RowLabel(
                        title: "Public address with Funnel",
                        subtitle: "Lets cloud apps like Claude on the web reach this Mac"
                    ) {
                        SettingsIcon(symbol: "globe", color: .blue)
                    }
                }
                logOutOfTailscaleButton
            case .needsApproval:
                RowLabel(title: "Waiting for approval", subtitle: "An admin of your tailnet needs to approve iMCP+") {
                    SettingsIcon(symbol: "hourglass", color: .orange)
                }
                logOutOfTailscaleButton
            default:
                LabeledContent {
                    Button("Sign In…") { isShowingTailscaleSignIn = true }
                        .buttonStyle(.borderedProminent)
                } label: {
                    RowLabel(
                        title: "Sign in with Tailscale",
                        subtitle: "Reach this Mac from your other devices and from cloud apps"
                    ) {
                        SettingsIcon(symbol: "person.badge.key.fill", color: .indigo)
                    }
                }
            }
        } header: {
            Text("Tailscale")
        } footer: {
            Text("iMCP+ joins your tailnet as its own device. Tailscale's free Personal plan covers it.")
        }
    }

    private var logOutOfTailscaleButton: some View {
        Button {
            isConfirmingTailscaleLogOut = true
        } label: {
            RowLabel(title: "Log out of Tailscale…") {
                SettingsIcon(symbol: "rectangle.portrait.and.arrow.right", color: .red)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var publicAddressSection: some View {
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

    private var advancedSection: some View {
        Section {
            DisclosureGroup("Advanced") {
                LabeledContent {
                    Button("Set Up…") { remote.choose(.cloudflare) }
                } label: {
                    RowLabel(
                        title: "Use your own Cloudflare domain",
                        subtitle: "A public address on a domain in your Cloudflare account, through a Cloudflare Tunnel"
                    ) {
                        SettingsIcon(symbol: "cloud.fill", color: .orange)
                    }
                }
                JoinHubInlineControls(hub: serverController.hub)
            }
        }
    }

    private var advancedJoinHubSection: some View {
        Section {
            DisclosureGroup("Advanced") {
                JoinHubInlineControls(hub: serverController.hub)
            }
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
                "iMCP+ creates one tunnel and one address on your domain, and nothing else. Turning it off stops the tunnel on this Mac; you can delete the tunnel and DNS record in Cloudflare."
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
    @State private var isConfirmingLeaveHub = false
    /// The key shown when Trust was pressed, which is the only key that Trust pins.
    @State private var trustingKey: String?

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
                if let code = hub.joinCode {
                    Button {
                        copyToSettingsPasteboard(code)
                    } label: {
                        RowLabel(title: "Copy Join Details") {
                            SettingsIcon(symbol: "link", color: .teal)
                        }
                    }
                    .buttonStyle(.plain)
                }
                if isManuallyJoined(identity) {
                    Button {
                        isConfirmingLeaveHub = true
                    } label: {
                        RowLabel(title: "Leave Hub…") {
                            SettingsIcon(symbol: "rectangle.portrait.and.arrow.right", color: .red)
                        }
                    }
                    .buttonStyle(.plain)
                    .alert("Leave this hub?", isPresented: $isConfirmingLeaveHub) {
                        Button("Leave Hub", role: .destructive) { hub.leaveHub() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(
                            "This Mac stops syncing with the hub and forgets its hub key. The other Macs keep serving."
                        )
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
        if let identity = hub.identity {
            let sources = hub.sourceOrder
            Section {
                ForEach(Array(sources.enumerated()), id: \.element) { index, source in
                    if source == "ios" {
                        iosRow(index: index, count: sources.count)
                    } else {
                        macRow(source, identity: identity, index: index, count: sources.count)
                    }
                }
            } header: {
                Text("Servers")
            } footer: {
                Text(
                    "The first server that answers serves AI apps, in this order. A paused server keeps sharing "
                        + "settings but serves nothing while another can. The iOS app's tools are answered by your "
                        + "paired iPhone or iPad through the Mac it is connected to, ahead of a Mac only while iOS "
                        + "ranks above it. Names show on every Mac."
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
                    if let node = trusting, let key = trustingKey {
                        Task { await hub.trust(node, expectedKey: key) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(trustMessage(trusting, key: trustingKey))
            }
            if !hub.peers.isEmpty {
                Section {
                    ForEach(hub.peers) { peer in
                        RowLabel(
                            title: hub.macs.name(for: peer.node),
                            subtitle: "\(peer.node).\(identity.domain), \(otherServerStatus(peer))"
                        ) {
                            SettingsIcon(
                                symbol: "desktopcomputer",
                                color: hub.serving == peer.node ? .green : .gray
                            )
                        }
                    }
                } header: {
                    Text("Other Servers")
                }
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
                    Button("Trust…") {
                        trustingKey = hub.peers.first { $0.node == node }?.signingKey
                        trusting = node
                    }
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

    /// The iOS app as a server: its tools ride the Mac the phone is connected to, so there is
    /// nothing to rename or forget, only to pause and to order.
    @ViewBuilder
    private func iosRow(index: Int, count: Int) -> some View {
        let paused = hub.macs.isPaused("ios")
        LabeledContent {
            Menu {
                Button(paused ? "Resume Serving" : "Pause Serving") {
                    Task { await hub.setPaused("ios", !paused) }
                }
                Divider()
                Button("Move Up") { Task { await hub.moveSource("ios", by: -1) } }
                    .disabled(index == 0)
                Button("Move Down") { Task { await hub.moveSource("ios", by: 1) } }
                    .disabled(index == count - 1)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Actions for iOS App")
        } label: {
            RowLabel(
                title: "iOS App",
                subtitle: paused
                    ? "Paused — this Mac answers instead"
                    : "Paired iPhone or iPad tools, through the Mac it is connected to"
            ) {
                SettingsIcon(symbol: "iphone", color: paused ? .gray : .green)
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

    private func trustMessage(_ node: String?, key: String?) -> String {
        let check = "Check that this matches the key shown for This Mac in iMCP+ on that Mac."
        guard let node, let key else { return check }
        let fingerprint = HubSigning.fingerprint(key)
        if hub.trustStore.pins[node] != nil {
            return
                "Its key changed to \(fingerprint). Trust the new key only if you reset iMCP+ on that Mac. \(check)"
        }
        return "Its key is \(fingerprint). \(check) iMCP+ then shares settings and app approvals with it."
    }

    /// How this Mac came to trust `node`'s key, and the key, to compare with that Mac's own line.
    private func trustedText(_ node: String) -> String? {
        guard let pinned = hub.trustStore.pins[node] else { return nil }
        let how =
            switch hub.trustStore.origins[node] {
            case .automatic: "trusted automatically on first use"
            case .owner: "trusted by you"
            case nil: "trusted"
            }
        return "\(how), key \(HubSigning.fingerprint(pinned))"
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
            case .noKey: parts.append("not trusted until iMCP+ is updated on it")
            case .trusted: if let text = trustedText(node) { parts.append(text) }
            case nil: break
            }
        }
        if paused { parts.append("paused") }
        return parts.joined(separator: ", ")
    }

    /// A Mac that joined by a join code, rather than through the dev bootstrap's domain.
    private func isManuallyJoined(_ identity: HubIdentity) -> Bool {
        identity.domain != FunnelPolicy.normalizedHost(DevBootstrap.cloudflareNodeDomain ?? "")
    }

    private func otherServerStatus(_ peer: HubController.PeerStatus) -> String {
        if hub.serving == peer.node { return "Serving now" }
        if hub.macs.isPaused(peer.node) { return "Paused" }
        if let lastSeen = peer.lastSeen {
            return "Last seen \(lastSeen.formatted(.relative(presentation: .named)))"
        }
        return "Not seen"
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

/// Joining a hub with a join code copied from a Mac that is in it, tucked inside Advanced.
private struct JoinHubInlineControls: View {
    @ObservedObject var hub: HubController

    @State private var code = ""
    @State private var macName = ""
    @State private var isJoining = false

    var body: some View {
        TextField("Join code", text: $code)
        TextField("Mac name (optional)", text: $macName)
        LabeledContent {
            Button("Join Hub") {
                isJoining = true
                let name = macName.trimmingCharacters(in: .whitespacesAndNewlines)
                Task {
                    _ = await hub.join(code: code, name: name.isEmpty ? nil : name)
                    isJoining = false
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isJoining || code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } label: {
            RowLabel(
                title: "Join a Hub",
                subtitle: "Copy join details from another Mac in Settings to share settings and app approvals"
            ) {
                SettingsIcon(symbol: "link.circle.fill", color: .indigo)
            }
        }
        if isJoining {
            Label("Joining…", systemImage: "hourglass")
                .foregroundStyle(.secondary)
        }
        if let error = hub.lastError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }
}

/// The sheet that signs iMCP+ in to Tailscale and turns on Funnel, step by step.
private struct TailscaleSignInSheet: View {
    @ObservedObject var remote: OnboardingModel
    @ObservedObject var serverController: ServerController
    let done: () -> Void
    @StateObject private var tailscaleAccess = TailscaleAccessController()

    private var activeFunnelURL: String? {
        if case .running(let endpoint) = serverController.remoteAccessState,
            case .active(let url) = endpoint.funnel
        {
            return url
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                SettingsIcon(symbol: "person.badge.key.fill", color: .indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign In with Tailscale").font(.title3.bold())
                    Text("iMCP+ joins your tailnet as its own device, and Funnel gives it a public address.")
                        .foregroundStyle(.secondary)
                }
            }
            TailscaleChecklistView(
                inputs: remote.tailscaleInputs,
                openTailscalePage: remote.openTailscalePage,
                getSignInLink: { serverController.restartRemoteAccessNode() }
            )
            if case .running(let endpoint) = serverController.remoteAccessState,
                endpoint.funnelCapabilityGranted != true,
                activeFunnelURL == nil
            {
                TailscaleAutoEnable(access: tailscaleAccess, target: endpoint.ipv4Address, compact: true)
                    .onChange(of: tailscaleAccess.phase) {
                        if tailscaleAccess.phase == .done {
                            serverController.refreshRemoteMobileConfiguration()
                        }
                    }
            }
            if let url = activeFunnelURL {
                HStack {
                    Label("Public address ready", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Copy Address") { copyToSettingsPasteboard(url) }
                }
            } else {
                Text("No Tailscale account? Signing in creates one on the free Personal plan.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                if activeFunnelURL != nil {
                    Button("Done", action: done)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Done", action: done)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            // Signing in starts with Tailscale and Funnel on; the checklist follows what's left to do.
            if remote.currentRemoteChoice != .funnel { remote.choose(.funnel) }
        }
    }
}
