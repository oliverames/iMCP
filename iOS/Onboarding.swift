import SwiftUI

/// Whether the first-run guide has been shown.
///
/// The guide opens on its own once, at the first launch of a phone that isn't set up yet.
/// A phone that is already paired, or has a service on, never sees it unasked.
/// "Setup Guide" on the Mac tab opens it again.
enum OnboardingGate {
    static let seenDefaultsKey = "hasSeenOnboarding"

    static var hasSeen: Bool {
        get { UserDefaults.standard.bool(forKey: seenDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: seenDefaultsKey) }
    }

    static func shouldOpenAutomatically(hasSeen: Bool, isPaired: Bool, hasServiceOn: Bool) -> Bool {
        !hasSeen && !isPaired && !hasServiceOn
    }
}

// MARK: - Steps

private enum OnboardingStep: Int, CaseIterable {
    case welcome, pairing, permissions, approvals, done
}

/// The first-run guide: what iMCP does here, pairing, permissions, approvals.
struct OnboardingView: View {
    @ObservedObject var connection: PhoneConnection
    @ObservedObject var approvals: PhoneApprovals
    let finish: () -> Void

    @State private var step = OnboardingStep.welcome
    @State private var showingPairing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                content
                    .padding(.horizontal)
                    .padding(.vertical, 24)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(Color(.systemGroupedBackground))
            .safeAreaInset(edge: .bottom) { actionBar }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Back sits where it does in every iOS navigation bar, and Skip across from it.
                if step != .welcome, step != .done {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back", systemImage: "chevron.backward") { move(by: -1) }
                    }
                }
                if step != .done {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Skip", action: finish)
                            .accessibilityHint("Closes the guide. You can open it again from the Mac tab.")
                    }
                }
                ToolbarItem(placement: .principal) {
                    Text("Step \(step.rawValue + 1) of \(OnboardingStep.allCases.count)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .pairingConfirmation(connection)
        .sheet(isPresented: $showingPairing) {
            PairingView(connection: connection) { showingPairing = false }
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome: WelcomeStep()
        case .pairing: PairingStep(connection: connection) { showingPairing = true }
        case .permissions: PermissionsStep()
        case .approvals: ApprovalsStep(approvals: approvals)
        case .done: DoneStep(connection: connection)
        }
    }

    private var actionBar: some View {
        Button {
            advance()
        } label: {
            Text(primaryTitle)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.extraLarge)
        .padding(.horizontal)
        .padding(.vertical, 12)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    private var primaryTitle: LocalizedStringKey {
        switch step {
        case .welcome: return "Get Started"
        case .done: return "Done"
        case .pairing where connection.credentials == nil: return "Skip for Now"
        default: return "Continue"
        }
    }

    private func advance() {
        if step == .done {
            finish()
        } else {
            move(by: 1)
        }
    }

    private func move(by offset: Int) {
        guard let next = OnboardingStep(rawValue: step.rawValue + offset) else { return }
        withAnimation { step = next }
    }
}

// MARK: - Shared pieces

private struct StepHeader: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    @ScaledMetric(relativeTo: .largeTitle) private var symbolSize = 56

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: symbolSize))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(title)
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private struct PointRow: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    @ScaledMetric(relativeTo: .title2) private var symbolWidth = 40

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: symbolWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Screens

private struct WelcomeStep: View {
    var body: some View {
        VStack(spacing: 32) {
            StepHeader(
                symbol: "iphone.and.arrow.forward",
                title: "iMCP+ for iPhone",
                message:
                    "Lets the AI apps you approve on your Mac use Health, Alarms, Device data, and services from this iPhone."
            )
            VStack(alignment: .leading, spacing: 20) {
                PointRow(
                    symbol: "macbook.and.iphone",
                    title: "Works through your Mac",
                    detail: "AI apps talk to iMCP+ on your Mac. Your iPhone answers when they ask."
                )
                PointRow(
                    symbol: "lock.shield",
                    title: "Nothing goes through iCloud",
                    detail: "Data goes only to the Mac you pair, encrypted with a key that stays on this iPhone."
                )
                PointRow(
                    symbol: "switch.2",
                    title: "You choose each service",
                    detail: "Every service starts off. You turn on only what you want to share."
                )
            }
        }
    }
}

private struct PairingStep: View {
    @ObservedObject var connection: PhoneConnection
    let pair: () -> Void

    var body: some View {
        VStack(spacing: 32) {
            StepHeader(
                symbol: "qrcode.viewfinder",
                title: "Pair with Your Mac",
                message: "Pairing connects this iPhone to iMCP+ on your Mac."
            )
            if let mac = connection.credentials?.macName {
                Label {
                    Text("Paired with \(mac)")
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .font(.headline)
            } else {
                VStack(alignment: .leading, spacing: 20) {
                    PointRow(
                        symbol: "1.circle",
                        title: "Open iMCP+ on your Mac",
                        detail: "Make sure iMCP+ is running in the menu bar."
                    )
                    PointRow(
                        symbol: "2.circle",
                        title: "Click Pair",
                        detail: "In iMCP+'s Settings, open iPhone & iPad and click Pair a New Device. A code appears."
                    )
                    PointRow(
                        symbol: "3.circle",
                        title: "Scan the code here",
                        detail: "You can also paste the pairing link."
                    )
                }
                Button("Pair with a Mac", action: pair)
                    .buttonStyle(.glass)
                    .controlSize(.large)
            }
            Text(
                "At home it connects over your local network. To reach your Mac from anywhere, turn on Remote Access in iMCP+ on the Mac; this iPhone picks up the address when it connects."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
    }
}

private struct PermissionsStep: View {
    var body: some View {
        VStack(spacing: 32) {
            StepHeader(
                symbol: "hand.raised",
                title: "Choose What to Share",
                message:
                    "iMCP+ asks for each permission only when you tap its button. You can skip any of them and turn them on later."
            )
            ForEach(MobileDomain.allCases, id: \.self) { domain in
                PermissionCard(domain: domain)
            }
        }
    }
}

private struct PermissionCard: View {
    let domain: MobileDomain
    @State private var enabled: Bool
    @State private var working = false
    @State private var error: String?

    init(domain: MobileDomain) {
        self.domain = domain
        _enabled = State(initialValue: PhoneSettings.isEnabled(domain))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ServiceIcon(symbol: domain.symbolName, color: domain.tint, isOn: enabled, size: 36)
                Text(domain.title).font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            Text(domain.disclosure)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if enabled {
                Label("On", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.subheadline.weight(.semibold))
            } else {
                Button {
                    turnOn()
                } label: {
                    if working {
                        ProgressView()
                    } else {
                        Text("Turn On \(domain.title)")
                    }
                }
                .buttonStyle(.glass)
                .disabled(working)
                .accessibilityLabel(
                    domain.sharedWithMac
                        ? "Turn on \(domain.title) and share it with your Mac"
                        : "Turn on \(domain.title) on this iPhone"
                )
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 26, style: .continuous)
        )
    }

    private func turnOn() {
        working = true
        error = nil
        Task {
            do {
                try await PhoneBackend.shared.setEnabled(domain, true)
                enabled = true
            } catch {
                self.error = error.localizedDescription
            }
            working = false
        }
    }
}

private struct ApprovalsStep: View {
    @ObservedObject var approvals: PhoneApprovals
    @State private var notificationsRequested = false

    var body: some View {
        VStack(spacing: 32) {
            StepHeader(
                symbol: "checkmark.shield",
                title: "Approve from Your iPhone",
                message: "When an AI app asks for something that needs your say-so, you can answer here or on the Mac."
            )
            VStack(alignment: .leading, spacing: 20) {
                PointRow(
                    symbol: "bell.badge",
                    title: "A notification tells you",
                    detail: "It shows no details. Tap it to open the request in iMCP+."
                )
                PointRow(
                    symbol: "list.bullet.rectangle",
                    title: "Review, then approve",
                    detail:
                        "Requests wait at the top of the Mac tab with everything the app asked for. Approving asks once more."
                )
                PointRow(
                    symbol: "clock.badge.xmark",
                    title: "Unanswered means denied",
                    detail: "The first answer from this iPhone or the Mac counts."
                )
            }
            if notificationsRequested {
                Label("Notification choice saved", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.subheadline.weight(.semibold))
            } else {
                Button("Allow Notifications") {
                    approvals.requestNotificationPermission()
                    notificationsRequested = true
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            }
        }
    }
}

private struct DoneStep: View {
    @ObservedObject var connection: PhoneConnection

    var body: some View {
        VStack(spacing: 32) {
            StepHeader(
                symbol: "checkmark.circle",
                title: "You're Set",
                message: connection.credentials == nil
                    ? "Pair with a Mac from the Mac tab whenever you're ready."
                    : "This iPhone is ready. AI apps you approve in iMCP+ on your Mac can now reach what you turned on."
            )
            Text("To see this guide again, tap the question mark on the Mac tab.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }
}

// MARK: - Previews

#Preview("Welcome") {
    OnboardingView(connection: .shared, approvals: .shared) {}
}

#Preview("Welcome, large text") {
    OnboardingView(connection: .shared, approvals: .shared) {}
        .dynamicTypeSize(.accessibility3)
}

#Preview("Pairing") { PairingStep(connection: .shared) {}.padding() }
#Preview("Permissions") { ScrollView { PermissionsStep().padding() } }
#Preview("Approvals") { ApprovalsStep(approvals: .shared).padding() }
#Preview("Done") { DoneStep(connection: .shared).padding() }
