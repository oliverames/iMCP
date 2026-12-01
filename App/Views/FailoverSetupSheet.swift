import CryptoKit
import SwiftUI

/// Sets up a primary or fallback Mac for the shared Cloudflare address, one step at a time:
/// the role, the two Macs' names, the shared key, a check of the other Mac, and the address itself.
/// Opened from Settings → Remote Access → Failover, not from the Setup Assistant.
struct FailoverSetupSheet: View {
    enum Step: Int, CaseIterable {
        case role
        case names
        case key
        case check
        case address

        var title: String {
            switch self {
            case .role: "This Mac's Role"
            case .names: "Names"
            case .key: "Shared Key"
            case .check: "Other Mac"
            case .address: "Address"
            }
        }
    }

    private enum ClaimState: Equatable {
        case idle
        case working
        case done
        case failed(String)
    }

    @ObservedObject var failover: FailoverController
    @ObservedObject var cloudflare: CloudflareTunnelController
    @Environment(\.dismiss) private var dismiss

    @State private var step: Step
    @State private var draft: FailoverSetupDraft
    /// A key made in this sheet. It's saved to the Keychain only when the choices are applied.
    @State private var newKey: SymmetricKey?
    @State private var showsCurrentKey = false
    @State private var applyError: String?
    @State private var isChecking = false
    @State private var claim: ClaimState = .idle

    init(
        failover: FailoverController,
        cloudflare: CloudflareTunnelController,
        role: FailoverRole? = nil,
        startingAt step: Step = .role
    ) {
        self.failover = failover
        self.cloudflare = cloudflare
        var draft = FailoverSetupDraft.initial(
            role: failover.role,
            ownNode: failover.ownNode,
            peerNode: failover.peerNode,
            nodeDomain: failover.nodeDomain,
            sharedHostname: cloudflare.configuredHostname,
            zoneNames: cloudflare.zones.map(\.name),
            hasKey: failover.hasKey
        )
        if let role { draft.setRole(role) }
        _draft = State(initialValue: draft)
        _step = State(initialValue: step)
        _newKey = State(initialValue: draft.keySource == .create ? FailoverRecoveryKey.generate() : nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                switch step {
                case .role: roleStep
                case .names: namesStep
                case .key: keyStep
                case .check: checkStep
                case .address: addressStep
                }
            }
            .formStyle(.grouped)
            .scrollBounceBehavior(.basedOnSize)
            footer
        }
        .frame(width: 540, height: 520)
    }

    // MARK: Frame

    private var header: some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: "server.rack", color: .indigo, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Set Up Failover")
                    .font(.title3.weight(.semibold))
                Text("Step \(step.rawValue + 1) of \(Step.allCases.count): \(step.title)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 4)
    }

    private var footer: some View {
        HStack {
            if step.rawValue < Step.check.rawValue {
                Button("Cancel") { dismiss() }
                    .onboardingSecondary()
                    .keyboardShortcut(.cancelAction)
            }
            Spacer()
            if step != .role, step != .check, step != .address {
                Button("Back") { move(by: -1) }
                    .onboardingSecondary()
            }
            Button(primaryTitle) { advance() }
                .onboardingPrimary()
                .disabled(!canAdvance)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var primaryTitle: String {
        switch step {
        case .key: "Apply"
        case .address: "Done"
        default: "Continue"
        }
    }

    private var canAdvance: Bool {
        switch step {
        case .role: draft.role != .off
        case .names: draft.nameProblems(sharedHostname: cloudflare.configuredHostname).isEmpty
        case .key: draft.keyProblem(hasCurrentKey: failover.hasKey) == nil
        case .check: !isChecking
        case .address: claim != .working
        }
    }

    private func move(by offset: Int) {
        guard let next = Step(rawValue: step.rawValue + offset) else { return }
        step = next
    }

    private func advance() {
        switch step {
        case .key:
            apply()
        case .address:
            dismiss()
        default:
            move(by: 1)
        }
    }

    // MARK: Step 1: role

    private var roleStep: some View {
        Section {
            roleRow(
                .primary,
                symbol: "star.circle.fill",
                detail: "Serves \(sharedAddress) whenever it's on. Usually the Mac you use most."
            )
            roleRow(
                .fallback,
                symbol: "arrow.triangle.2.circlepath.circle.fill",
                detail:
                    "Stands by, takes \(sharedAddress) after the primary misses three checks (about 45 seconds), and hands it back when the primary returns."
            )
        } header: {
            Text("What should this Mac do?")
        } footer: {
            Text("Set up one Mac as the primary and the other as the fallback. Each Mac runs its own tunnel.")
        }
    }

    private func roleRow(_ role: FailoverRole, symbol: String, detail: String) -> some View {
        let isSelected = draft.role == role
        return Button {
            draft.setRole(role)
            if draft.keySource == .create, newKey == nil { newKey = FailoverRecoveryKey.generate() }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(role.title).font(.headline)
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: Step 2: names

    private var namesStep: some View {
        let problems = draft.nameProblems(sharedHostname: cloudflare.configuredHostname)
        return Section {
            nameField("This Mac", text: $draft.ownNode, prompt: "macbook-pro")
            nameField(
                "Other Mac",
                text: $draft.peerNode,
                prompt: draft.role == .primary ? "home-server" : "macbook-pro"
            )
            nameField("Domain", text: $draft.domain, prompt: "imcp.dev")
        } header: {
            Text("Each Mac answers at its own address under the domain")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let own = draft.ownAddress { Text("This Mac: \(own)") }
                if let peer = draft.peerAddress { Text("Other Mac: \(peer)") }
                ForEach(problems, id: \.self) { problem in
                    if let text = Self.message(for: problem, draft: draft) {
                        Text(text).foregroundStyle(.red)
                    }
                }
                Text("Use the same two names and domain on both Macs.")
            }
        }
    }

    private func nameField(_ title: String, text: Binding<String>, prompt: String) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
                .frame(maxWidth: 240)
        }
    }

    // MARK: Step 3: key

    private var keyStep: some View {
        Group {
            Section {
                Picker("Shared key", selection: keySourceBinding) {
                    if failover.hasKey {
                        Text("Keep the current key").tag(FailoverSetupDraft.KeySource.keepCurrent)
                    }
                    Text("Make a new key").tag(FailoverSetupDraft.KeySource.create)
                    Text("Type the other Mac's key").tag(FailoverSetupDraft.KeySource.enter)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            } header: {
                Text("Both Macs sign their checks with the same key")
            }

            switch draft.keySource {
            case .keepCurrent:
                currentKeySection
            case .create:
                newKeySection
            case .enter:
                enterKeySection
            }
        }
    }

    private var keySourceBinding: Binding<FailoverSetupDraft.KeySource> {
        Binding(
            get: { draft.keySource },
            set: { source in
                draft.keySource = source
                if source == .create, newKey == nil { newKey = FailoverRecoveryKey.generate() }
            }
        )
    }

    private var currentKeySection: some View {
        Section {
            if let current = failover.currentRecoveryKey {
                LabeledContent("Current key") {
                    Button(showsCurrentKey ? "Hide" : "Show") { showsCurrentKey.toggle() }
                }
                if showsCurrentKey { keyDisplay(current) }
            } else {
                Text(
                    "This Mac's key came from the developer setup file, so it can't be shown. To add a Mac that doesn't have it, make a new key and type it on both Macs."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var newKeySection: some View {
        Section {
            if let newKey, let text = FailoverRecoveryKey.encode(newKey) {
                keyDisplay(text)
                LabeledContent {
                    Button("Make Another") { self.newKey = FailoverRecoveryKey.generate() }
                } label: {
                    Text("Type this key on \(peerName) when you set it up.")
                        .font(.callout)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("iMCP keeps the key only in this Mac's Keychain. You can show it again here later.")
                if failover.hasKey {
                    Text("\(peerName) stops answering until you type the new key there.")
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var enterKeySection: some View {
        Section {
            TextField("Key", text: $draft.enteredKey, prompt: Text("XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX"))
                .labelsHidden()
                .font(.system(.title3, design: .monospaced))
                .autocorrectionDisabled()
        } header: {
            Text("Type the key that \(peerName) shows in its Set Up Failover sheet")
        } footer: {
            switch FailoverRecoveryKey.read(draft.enteredKey) {
            case .incomplete(let typed):
                Text("\(typed) of \(FailoverRecoveryKey.characterCount) characters. Case and dashes don't matter.")
            case .invalid:
                Text("That key doesn't check out. Look for a mistyped character.").foregroundStyle(.red)
            case .valid:
                Label("The key checks out.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
    }

    private func keyDisplay(_ text: String) -> some View {
        Text(text)
            .font(.system(.title2, design: .monospaced).weight(.medium))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .accessibilityLabel("Shared key \(text.map(String.init).joined(separator: " "))")
    }

    private func apply() {
        let key: SymmetricKey? =
            switch draft.keySource {
            case .keepCurrent: nil
            case .create: newKey
            case .enter: FailoverRecoveryKey.decode(draft.enteredKey)
            }
        guard let own = draft.cleanOwnNode, let peer = draft.cleanPeerNode, let domain = draft.cleanDomain else {
            return
        }
        do {
            try failover.applySetup(role: draft.role, ownNode: own, peerNode: peer, nodeDomain: domain, newKey: key)
        } catch {
            applyError = "Couldn't save the shared key: \(error.localizedDescription)"
            return
        }
        applyError = nil
        draft.enteredKey = ""
        step = .check
        runCheck()
    }

    // MARK: Step 4: check

    private var checkStep: some View {
        Section {
            LabeledContent {
                if isChecking {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Check Again") { runCheck() }
                }
            } label: {
                RowLabel(title: failover.peerHost ?? peerName, subtitle: peerSummary) {
                    SettingsIcon(symbol: "desktopcomputer", color: peerColor)
                }
            }
            if let warning = roleConflict {
                Text(warning).font(.callout).foregroundStyle(.orange)
            }
            if let applyError {
                Text(applyError).font(.callout).foregroundStyle(.red)
            }
        } header: {
            Text("Does \(peerName) answer?")
        } footer: {
            if case .unreachable = failover.peerState {
                Text(
                    "If you haven't set up \(peerName) yet, that's expected. Continue here, then open Set Up Failover on \(peerName)."
                )
            } else {
                Text("The Macs check each other every 15 seconds and share connected apps about once a minute.")
            }
        }
    }

    private func runCheck() {
        isChecking = true
        Task {
            await failover.check()
            isChecking = false
        }
    }

    private var peerSummary: String {
        if isChecking { return "Checking…" }
        switch failover.peerState {
        case .unknown:
            return failover.isReady ? "Not checked yet" : "Not set up"
        case .reachable(let status, _):
            let serving = status.servingShared ? "serving \(sharedAddress)" : "standing by"
            return "Answering as the \(status.role), \(serving)"
        case .unreachable(_, _, let reason):
            return "Not answering: \(reason)"
        }
    }

    private var peerColor: Color {
        switch failover.peerState {
        case .unknown: .gray
        case .reachable: .green
        case .unreachable: .orange
        }
    }

    private var roleConflict: String? {
        guard case .reachable(let status, _) = failover.peerState, status.role == failover.role.rawValue else {
            return nil
        }
        return "\(peerName) is also set up as the \(status.role). Set one Mac as the fallback."
    }

    // MARK: Step 5: address

    @ViewBuilder
    private var addressStep: some View {
        if failover.role == .primary {
            Section {
                LabeledContent {
                    switch claim {
                    case .idle, .failed:
                        Button("Point Here") { runClaim() }
                    case .working:
                        ProgressView().controlSize(.small)
                    case .done:
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                } label: {
                    RowLabel(title: sharedAddress, subtitle: claimSummary) {
                        SettingsIcon(symbol: "globe", color: claimColor)
                    }
                }
            } header: {
                Text("Point \(sharedAddress) at this Mac")
            } footer: {
                Text(
                    "iMCP changes the address's DNS record in Cloudflare to this Mac's tunnel. Clients keep the same URL. This Mac also answers at \(failover.ownHost ?? "its own address")."
                )
            }
        } else {
            Section {
                RowLabel(
                    title: sharedAddress,
                    subtitle: failover.isServingShared
                        ? "Served by this Mac while \(peerName) is away" : "Stays with \(peerName)"
                ) {
                    SettingsIcon(symbol: "globe", color: failover.isServingShared ? .green : .gray)
                }
                RowLabel(title: failover.ownHost ?? "This Mac", subtitle: "This Mac's own address") {
                    SettingsIcon(symbol: "desktopcomputer", color: .indigo)
                }
            } header: {
                Text("This Mac stands by")
            } footer: {
                Text(
                    "iMCP leaves the DNS record alone until \(peerName) misses three checks in a row, then points \(sharedAddress) here, and hands it back after \(peerName) answers twice."
                )
            }
        }
    }

    private func runClaim() {
        claim = .working
        Task {
            let ok = await failover.claimSharedHostname()
            claim =
                ok ? .done : .failed(failover.lastError ?? cloudflare.lastSharedHostnameError ?? "Cloudflare refused.")
        }
    }

    private var claimSummary: String {
        switch claim {
        case .idle: "Not changed yet"
        case .working: "Updating Cloudflare…"
        case .done: "Points at this Mac's tunnel"
        case .failed(let reason): reason
        }
    }

    private var claimColor: Color {
        switch claim {
        case .idle, .working: .gray
        case .done: .green
        case .failed: .red
        }
    }

    // MARK: Text

    private var sharedAddress: String {
        cloudflare.configuredHostname.isEmpty ? "the address" : cloudflare.configuredHostname
    }

    private var peerName: String {
        draft.cleanPeerNode ?? "the other Mac"
    }

    static func message(for problem: FailoverSetupDraft.Problem, draft: FailoverSetupDraft) -> String? {
        switch problem {
        case .noRole: "Choose a role."
        case .ownName: "Name this Mac with letters, numbers or dashes."
        case .peerName: "Name the other Mac with letters, numbers or dashes."
        case .sameNames: "The two Macs need different names."
        case .domain: "Enter a domain such as imcp.dev."
        case .ownAddressIsShared: "This Mac's address can't be the shared address."
        case .peerAddressIsShared: "The other Mac's address can't be the shared address."
        case .noCurrentKey, .keyIncomplete, .keyInvalid: nil
        }
    }
}

#if DEBUG
    #Preview("Failover setup: key") {
        let defaults = UserDefaults(suiteName: "FailoverSetupPreview")!
        defaults.set("imcp.dev", forKey: "cloudflareTunnelHostname")
        let tunnel = CloudflareTunnelController(defaults: defaults)
        let failover = FailoverController(tunnel: tunnel, defaults: defaults, computerName: "MacBook Pro")
        failover.peerNode = "home-server"
        failover.nodeDomain = "imcp.dev"
        return FailoverSetupSheet(failover: failover, cloudflare: tunnel, role: .primary, startingAt: .key)
    }

    #Preview("Failover setup: role") {
        let defaults = UserDefaults(suiteName: "FailoverSetupPreview")!
        defaults.set("imcp.dev", forKey: "cloudflareTunnelHostname")
        let tunnel = CloudflareTunnelController(defaults: defaults)
        let failover = FailoverController(tunnel: tunnel, defaults: defaults, computerName: "MacBook Pro")
        return FailoverSetupSheet(failover: failover, cloudflare: tunnel)
    }
#endif
