import AppKit
import ServiceManagement
import Sparkle
import SwiftUI

/// The Settings window: a sidebar with the app tabs and the Services section, and the pane that is selected.
/// The window can be resized, and the sidebar can be collapsed.
struct SettingsView: View {
    @ObservedObject var serverController: ServerController
    var isMenuBarExtraInserted: Bool
    var updater: SPUUpdater?

    // Settings reopens to the pane that was open last.
    @AppStorage("settingsPane") private var pane = SettingsPane.general
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        let configs = serverController.computedServiceConfigs
        let selection = selection(in: configs)

        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(
                selection: Binding(
                    get: { selection },
                    set: { newValue in
                        if let newValue { pane = newValue }
                    }
                )
            ) {
                ForEach(SettingsPane.tabs, id: \.self) { tab in
                    Label(tab.title, systemImage: tab.symbol)
                        .tag(tab)
                }

                Section("Services") {
                    ForEach(configs) { config in
                        Label {
                            Text(config.name)
                        } icon: {
                            // The colored circles fill the same box as the app tabs' symbols above them.
                            ServiceIcon(config: config, isOn: config.binding.wrappedValue, size: 24)
                        }
                        .accessibilityValue(config.binding.wrappedValue ? "On" : "Off")
                        .tag(SettingsPane.service(config.id))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 260)
        } detail: {
            Group {
                switch selection {
                case .general:
                    GeneralSettingsView(
                        serverController: serverController,
                        isMenuBarExtraInserted: isMenuBarExtraInserted,
                        updater: updater
                    )
                case .clients:
                    ClientsSettingsView(serverController: serverController)
                case .mobile:
                    MobileSettingsView(serverController: serverController)
                case .helper:
                    HelperSettingsView(serverController: serverController)
                case .remoteAccess:
                    RemoteAccessSettingsView(serverController: serverController)
                case .advanced:
                    AdvancedSettingsView(serverController: serverController)
                case .service(let id):
                    if let config = configs.first(where: { $0.id == id }) {
                        ServiceSettingsView(serverController: serverController, config: config)
                            // Each service starts at the top, with its own state.
                            .id(id)
                    }
                }
            }
        }
        .navigationSplitViewStyle(.prominentDetail)
        .toolbarBackground(.bar, for: .windowToolbar)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .frame(
            minWidth: SettingsWindowMetrics.minimumSize.width,
            minHeight: SettingsWindowMetrics.minimumSize.height
        )
    }

    /// The stored pane, or General if the stored pane is for a service that this build doesn't include.
    private func selection(in configs: [ServiceConfig]) -> SettingsPane {
        if case .service(let id) = pane, !configs.contains(where: { $0.id == id }) {
            return .general
        }
        return pane
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var serverController: ServerController
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true
    @AppStorage("isEnabled") private var isEnabled = true
    @AppStorage(ConnectionNotificationMode.defaultsKey)
    private var notificationModeRaw = ConnectionNotificationMode.default.rawValue
    @AppStorage(AppWidget.changesOnlyKey) private var cardsForChangesOnly = false
    @AppStorage(Unattended.defaultsKey) private var approveAutomatically = false
    @State private var mutedApps = MutedConnectionApps.load()
    var isMenuBarExtraInserted: Bool
    var updater: SPUUpdater?
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $isEnabled) {
                    RowLabel(
                        title: "Let AI apps connect",
                        subtitle: isEnabled ? nil : "Off. AI apps can't use this Mac."
                    ) {
                        SettingsIcon(symbol: "power", color: .green)
                    }
                }

                Toggle(isOn: $showMenuBarExtra) {
                    RowLabel(
                        title: "Show in menu bar",
                        subtitle: showMenuBarExtra && !isMenuBarExtraInserted
                            ? "macOS hid the icon. Check System Settings."
                            : nil
                    ) {
                        SettingsIcon(symbol: "menubar.rectangle", color: .blue)
                    }
                }

                Toggle(isOn: $launchAtLogin) {
                    RowLabel(title: "Launch at login") {
                        SettingsIcon(symbol: "sunrise.fill", color: .orange)
                    }
                }
                .onChange(of: launchAtLogin) { _, enabled in
                    do {
                        if enabled {
                            try SMAppService.mainApp.register()
                        } else {
                            try SMAppService.mainApp.unregister()
                        }
                    } catch {
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }
            }

            Section {
                Toggle(
                    isOn: Binding(
                        get: { approveAutomatically },
                        set: {
                            approveAutomatically = $0
                            Unattended.setEnabled($0)
                        }
                    )
                ) {
                    RowLabel(
                        title: "Approve automatically",
                        subtitle: "No confirmation windows, for a Mac no one is watching"
                    ) {
                        SettingsIcon(symbol: "hand.raised.fill", color: .purple)
                    }
                }
            } header: {
                Text("Approvals")
            }

            Section {
                Toggle(isOn: $cardsForChangesOnly) {
                    RowLabel(
                        title: "Show cards only for changes",
                        subtitle: cardsForChangesOnly
                            ? "Edits and sent messages get a card. Lookups come back as text."
                            : "Every result iMCP+ can draw gets a card."
                    ) {
                        SettingsIcon(symbol: "rectangle.on.rectangle", color: .teal)
                    }
                }
                .onChange(of: cardsForChangesOnly) { _, _ in
                    // Clients pick up which tools show a card from the tool list.
                    serverController.toolListChanged()
                }
            } header: {
                Text("Result Cards")
            }

            Section {
                Picker(
                    selection: Binding(
                        get: { ConnectionNotificationMode(rawValue: notificationModeRaw) ?? .default },
                        set: { notificationModeRaw = $0.rawValue }
                    )
                ) {
                    ForEach(ConnectionNotificationMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                } label: {
                    RowLabel(
                        title: "Connection notifications",
                        subtitle: "When an AI app connects"
                    ) {
                        SettingsIcon(symbol: "bell.badge.fill", color: .red)
                    }
                }
                ForEach(mutedApps.entries, id: \.client) { entry in
                    LabeledContent {
                        Button("Remove") {
                            mutedApps.unmute(entry.client)
                            mutedApps.save()
                        }
                    } label: {
                        RowLabel(title: "Muted: \(entry.name)", subtitle: "No banners when this app connects") {
                            SettingsIcon(symbol: "bell.slash.fill", color: .gray)
                        }
                    }
                }
            } header: {
                Text("Notifications")
            }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
                // A banner's "Don't Notify for This App" button changes the list while Settings is open.
                let latest = MutedConnectionApps.load()
                if latest != mutedApps { mutedApps = latest }
            }

            Section {
                LabeledContent {
                    Button("Open…") {
                        OnboardingWindowController.shared.present(
                            serverController: serverController,
                            isEnabled: $isEnabled
                        )
                    }
                } label: {
                    RowLabel(title: "Setup Assistant") {
                        SettingsIcon(symbol: "wand.and.stars", color: .indigo)
                    }
                }

                LabeledContent {
                    // This build doesn't check for updates, so it shows its version without a button that can't work.
                    if updater?.canCheckForUpdates == true {
                        Button("Check Now") { updater?.checkForUpdates() }
                    }
                } label: {
                    RowLabel(title: "Version", subtitle: version) {
                        SettingsIcon(symbol: "info.circle.fill", color: .gray)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
