import SwiftUI
import UIKit

/// The app's tabs: the Mac it works for, what this device shares, and what AI apps did.
struct RootView: View {
    enum TabID: Hashable { case mac, device, activity }

    @ObservedObject var connection: PhoneConnection
    @ObservedObject var approvals: PhoneApprovals
    @ObservedObject var activity: PhoneActivityStore
    @State private var tab = DebugScreen.current?.tab ?? TabID.mac
    @State private var showingOnboarding = false

    private var showsActivity: Bool {
        connection.credentials?.configuration?.features.activityHistory ?? true
    }

    var body: some View {
        TabView(selection: $tab) {
            Tab("Mac", systemImage: "macbook", value: TabID.mac) {
                if let screen = DebugScreen.current, screen.tab == .mac, screen.opensPage {
                    NavigationStack { screen.page(connection: connection) }
                } else {
                    MacHomeView(
                        connection: connection,
                        approvals: approvals,
                        activity: showsActivity ? activity : nil,
                        showActivity: { tab = .activity },
                        openGuide: { showingOnboarding = true }
                    )
                }
            }
            .badge(approvals.requests.count)

            Tab(UIDevice.current.model, systemImage: deviceSymbol, value: TabID.device) {
                NavigationStack {
                    if let screen = DebugScreen.current, screen.tab == .device, screen.opensPage {
                        screen.page(connection: connection)
                    } else {
                        DeviceServicesView()
                    }
                }
            }

            if showsActivity {
                Tab("Activity", systemImage: "clock.arrow.circlepath", value: TabID.activity) {
                    NavigationStack { ActivityView(activity: activity) }
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .onChange(of: approvals.requests.count) { old, new in
            // A new request brings the Mac tab forward, where it waits at the top.
            if new > old { tab = .mac }
        }
        .pairingConfirmation(connection)
        .sheet(isPresented: $showingOnboarding, onDismiss: { OnboardingGate.hasSeen = true }) {
            OnboardingView(connection: connection, approvals: approvals) { showingOnboarding = false }
        }
        .task {
            // A first launch opens the guide, which asks for notifications itself.
            if OnboardingGate.shouldOpenAutomatically(
                hasSeen: OnboardingGate.hasSeen,
                isPaired: connection.credentials != nil,
                hasServiceOn: MobileDomain.allCases.contains { PhoneSettings.isEnabled($0) }
            ) {
                showingOnboarding = true
            } else {
                OnboardingGate.hasSeen = true
                approvals.requestNotificationPermission()
            }
            await connection.refreshQueue()
            // Expired requests leave the screen on their own.
            while !Task.isCancelled {
                approvals.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var deviceSymbol: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    }
}

/// A screen to open at launch, for checking the app on a device that can't be tapped from a script.
/// Debug builds only: `xcrun devicectl device process launch … com.amesconsulting.imcp -- -IMCPScreen health`.
enum DebugScreen: String {
    case mac, connection, services, notes, siri, device, health, alarms, activity

    static var current: DebugScreen? {
        #if DEBUG
            UserDefaults.standard.string(forKey: "IMCPScreen").flatMap(DebugScreen.init(rawValue:))
        #else
            nil
        #endif
    }

    var tab: RootView.TabID {
        switch self {
        case .mac, .connection, .services, .notes, .siri: return .mac
        case .device, .health, .alarms: return .device
        case .activity: return .activity
        }
    }

    var opensPage: Bool { ![.mac, .device, .activity].contains(self) }

    @MainActor @ViewBuilder
    func page(connection: PhoneConnection) -> some View {
        switch self {
        case .connection: ConnectionView(connection: connection)
        case .services: MacServicesView()
        case .notes: MacServiceView(service: MacService.all.first { $0.id == "notes" }!)
        case .siri: SiriSettingsView()
        case .health: DeviceServiceView(domain: .health)
        case .alarms: DeviceServiceView(domain: .alarms)
        case .mac, .device, .activity: EmptyView()
        }
    }
}

// MARK: - Mac

/// Destinations inside the Mac tab's `NavigationStack`.
/// Every link in the tab uses value-based navigation so SwiftUI keeps intermediate
/// screens (such as `MacServicesView`) intact when pushing deeper details.
enum MacTabRoute: Hashable {
    case connection
    case services
    case siri
    case service(MacService)
}

/// The Mac tab: requests waiting for an answer, the paired Mac and its connection, and its services.
struct MacHomeView: View {
    @ObservedObject var connection: PhoneConnection
    @ObservedObject var approvals: PhoneApprovals
    /// The history to preview, or nil when the Mac doesn't share it.
    var activity: PhoneActivityStore?
    var showActivity: () -> Void = {}
    let openGuide: () -> Void
    @State private var showingPairing = false

    var body: some View {
        NavigationStack {
            List {
                ApprovalsSection(approvals: approvals)

                Section {
                    if connection.credentials == nil {
                        UnpairedCard { showingPairing = true }
                    } else {
                        NavigationLink(value: MacTabRoute.connection) {
                            MacStatusCard(connection: connection)
                        }
                    }
                } footer: {
                    Text(
                        connection.credentials == nil
                            ? "Your data goes only to the Mac you pair, encrypted. Nothing goes through iCloud."
                            : "Your data goes only to this Mac, encrypted. Nothing goes through iCloud."
                    )
                }

                Section {
                    NavigationLink(value: MacTabRoute.services) {
                        RowLabel(title: "Services", subtitle: "What Siri can use on your Mac") {
                            SettingsIcon(symbol: "square.grid.2x2.fill", color: .blue)
                        }
                    }
                    NavigationLink(value: MacTabRoute.siri) {
                        RowLabel(title: "Siri", subtitle: "Notes, contacts, and changes") {
                            SettingsIcon(symbol: "apple.intelligence", color: .purple)
                        }
                    }
                } header: {
                    Text("On Your Mac")
                }

                if let activity {
                    RecentActivitySection(activity: activity, showAll: showActivity)
                }
            }
            .navigationTitle("Mac")
            .navigationDestination(for: MacTabRoute.self) { route in
                switch route {
                case .connection:
                    ConnectionView(connection: connection)
                case .services:
                    MacServicesView()
                case .siri:
                    SiriSettingsView()
                case .service(let service):
                    MacServiceView(service: service)
                }
            }
            .refreshable { await connection.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Setup Guide", systemImage: "questionmark.circle", action: openGuide)
                }
            }
            .sheet(isPresented: $showingPairing) {
                PairingView(connection: connection) { showingPairing = false }
            }
        }
    }
}

/// The last few tool calls, with a way to the whole history.
private struct RecentActivitySection: View {
    @ObservedObject var activity: PhoneActivityStore
    let showAll: () -> Void

    var body: some View {
        Section {
            if activity.events.isEmpty {
                EmptyRow(symbol: "clock.arrow.circlepath", text: "No activity yet")
            } else {
                ForEach(activity.events.prefix(3)) { event in
                    ActivityRow(event: event)
                }
                Button("Show All Activity", action: showAll)
            }
        } header: {
            Text("Recent Activity")
        }
    }
}

/// The paired Mac: its name and what the connection is doing.
private struct MacStatusCard: View {
    @ObservedObject var connection: PhoneConnection
    @ScaledMetric(relativeTo: .title) private var iconSize: CGFloat = 48

    var body: some View {
        HStack(spacing: 14) {
            SettingsIcon(symbol: "macbook", color: .blue, size: iconSize)
            VStack(alignment: .leading, spacing: 4) {
                Text(connection.credentials?.macName ?? "Your Mac")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                MacConnectionBadge(connection: connection)
                if let detail = connection.statusDetail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

/// The connection's state as a badge, in the Mac app's colors.
struct MacConnectionBadge: View {
    @ObservedObject var connection: PhoneConnection

    var body: some View {
        switch connection.phase {
        case .unpaired:
            StatusBadge(text: "Not paired")
        case .searching:
            StatusBadge(text: "Looking for your Mac", kind: .neutral, symbol: "ellipsis")
        case .connected:
            StatusBadge(
                text: connection.activeTransport.map { "Connected · \($0.routeName)" } ?? "Connected",
                kind: .good,
                symbol: "checkmark"
            )
        case .failed:
            StatusBadge(text: "Not connected", kind: .attention, symbol: "exclamationmark.triangle.fill")
        }
    }
}

/// What a phone that isn't paired shows in place of the Mac: how to pair.
private struct UnpairedCard: View {
    let pair: () -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var symbolSize: CGFloat = 44

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "macbook.and.iphone")
                .font(.system(size: symbolSize))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Not Paired")
                .font(.headline)
            Text("In iMCP+ on your Mac, open Settings > iPhone & iPad and click Pair a New Device.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Pair with a Mac…", action: pair)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }
}

extension PhoneConnection {
    /// A line under the badge when the state needs explaining.
    var statusDetail: String? {
        switch phase {
        case .failed(let message):
            if credentials == nil { return message }
            return "Changes wait on this device and go when it reconnects."
        default:
            return nil
        }
    }
}

extension MobileTransportMode {
    /// The route's name, as the Mac app's iPhone & iPad settings say it.
    var routeName: String {
        switch self {
        case .automatic: return "Automatic"
        // While the hub is the only way in (2026-12-07), its route is just "Internet".
        // Before: "Your network", "Tailscale", "Tailscale public address", "Cloudflare Tunnel".
        case .localOnly: return "Home network"
        case .tailscaleVPN: return "Tailscale"
        case .tailscaleFunnel: return "Tailscale public address"
        case .cloudflare: return "Internet"
        }
    }

    /// The route's symbol, as the Mac app's iPhone & iPad settings show it.
    var routeSymbol: String {
        switch self {
        case .automatic: return "point.3.connected.trianglepath.dotted"
        case .localOnly: return "house"
        case .tailscaleVPN: return "lock.shield"
        case .tailscaleFunnel: return "network"
        case .cloudflare: return "cloud"
        }
    }
}

/// Siri's access to the Mac, on its own page.
struct SiriSettingsView: View {
    var body: some View {
        Form {
            MacConnectionSection()
        }
        .navigationTitle("Siri")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview("Root") {
    RootView(connection: .shared, approvals: .shared, activity: .shared)
}

#Preview("Mac, with a request") {
    let approvals = PhoneApprovals.shared
    _ = approvals.inbox.sync(
        pending: [
            RemoteApprovalRequest(
                id: "preview",
                kind: .send,
                title: "Claude wants to send a message",
                details: ["To: Sam Rivera", "Service: Messages"],
                body: "Running ten minutes late, save me a seat.",
                expiresAt: Date().addingTimeInterval(120)
            )
        ],
        ack: []
    )
    approvals.refresh()
    return MacHomeView(connection: .shared, approvals: approvals) {}
}
