import AppKit
import ServiceManagement
import SwiftUI

/// The iMCP Helper pane: whether the helper is running, which services use it and for what,
/// and the permissions it needs. Fork-only, like the helper's engines and Terminal.
struct HelperSettingsView: View {
    @ObservedObject var serverController: ServerController

    @AppStorage("settingsPane") private var pane = SettingsPane.helper
    @State private var model: HelperAccessModel
    @State private var answer = HelperStatus.Answer.unknown
    @State private var showsAdvanced = false
    @State private var isConfirmingUnregister = false
    @State private var isUnregistering = false
    @State private var unregisterError: String?
    @State private var lastFailure: String?

    init(serverController: ServerController) {
        self.serverController = serverController
        // Notes, Mail, Messages, Safari, and Voice Memos still rely on Full Disk Access,
        // Automation, and Speech Recognition natively even without bundled external engines.
        _model = State(
            initialValue: HelperAccessModel(
                engines: HelperEngine.allCases,
                client: .live(serverController: serverController)
            )
        )
    }

    var body: some View {
        let configs = serverController.computedServiceConfigs
        let state = model.helperState ?? HomeService.shared.state()
        let status = HelperStatus(state: state, answer: answer)
        let isBusy = model.isWorking || isUnregistering || answer == .checking

        Form {
            statusSection(status: status, isBusy: isBusy)
            usesSection(configs: configs, state: state)
            permissionsSection(configs: configs, state: state)
            advancedSection(state: state, isBusy: isBusy)
        }
        .formStyle(.grouped)
        .navigationTitle("iMCP+ Helper")
        .task {
            await model.check()
            await probe()
        }
        // A grant made in System Settings, or an approval in Login Items, shows when the person comes back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.check() }
        }
        .confirmationDialog("Turn off iMCP+ Helper?", isPresented: $isConfirmingUnregister) {
            Button("Turn Off", role: .destructive) { Task { await unregister() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "iMCP+ Helper stops. Full Notes, Reminders, and Mail tools, Home, and Terminal stop working until you turn it on again."
            )
        }
    }

    // MARK: - Sections

    private func statusSection(status: HelperStatus, isBusy: Bool) -> some View {
        Section {
            LabeledContent {
                HStack {
                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Working")
                    }
                    StatusBadge(
                        text: status.badge,
                        kind: badgeKind(status),
                        symbol: status == .running ? "checkmark" : nil
                    )
                    statusButton(status: status)
                        .disabled(isBusy)
                }
            } label: {
                RowLabel(title: "iMCP+ Helper", subtitle: status.detail) {
                    SettingsIcon(symbol: SettingsPane.helper.symbol, color: .gray)
                }
            }
        } footer: {
            if let problem = statusProblem(status) {
                Text(problem)
                    .foregroundStyle(.red)
            } else {
                Text(
                    "iMCP+ Helper is part of iMCP+. It does the work that macOS doesn't allow inside iMCP+ itself. If it stops answering, iMCP+ turns it back on."
                )
            }
        }
    }

    @ViewBuilder
    private func statusButton(status: HelperStatus) -> some View {
        switch status {
        case .notBundled:
            EmptyView()
        case .notRegistered:
            Button("Turn On") { Task { await register() } }
                .accessibilityLabel("Turn on iMCP+ Helper")
        case .needsApproval:
            Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
        case .registered, .checking, .running, .notAnswering:
            Button("Restart") { Task { await restart() } }
                .accessibilityLabel("Restart iMCP+ Helper")
        }
    }

    private func usesSection(configs: [ServiceConfig], state: HomeHelperLocator.State) -> some View {
        Section {
            ForEach(uses(in: configs)) { row in
                let use = row.use
                let config = row.config
                LabeledContent {
                    HStack {
                        // Refreshing asks iMCP Helper, so the button shows only while it's on.
                        if let engine = use.engine, state == .registered {
                            Button("Refresh") { Task { await model.refresh(engine) } }
                                .disabled(model.isWorking)
                                .accessibilityLabel("Refresh \(config.name) tools")
                        }
                        Button {
                            pane = .service(config.id)
                        } label: {
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Show \(config.name) settings")
                        .accessibilityLabel("Show \(config.name) settings")
                    }
                } label: {
                    RowLabel(
                        title: config.name,
                        subtitle: HelperOverview.subtitle(for: use, engineToolCount: engineToolCount(use, config))
                    ) {
                        ServiceIcon(config: config, isOn: config.binding.wrappedValue, size: 32)
                    }
                }
            }
        } header: {
            Text("Services That Use It")
        } footer: {
            Text("The other services work without iMCP+ Helper.")
        }
    }

    private func permissionsSection(configs: [ServiceConfig], state: HomeHelperLocator.State) -> some View {
        Section {
            ForEach(model.rows) { row in
                PermissionRow(
                    name: row.permission.name,
                    status: row.state.text,
                    kind: kind(row.state),
                    isGranted: row.state == .granted,
                    detail: usedBy(row.permission),
                    symbol: row.permission.symbol,
                    color: row.permission.color
                ) {
                    switch row.action {
                    case .allow:
                        Button("Allow") { Task { await model.allow(row.permission) } }
                            .disabled(model.isWorking)
                            .accessibilityLabel("Allow \(row.permission.name)")
                    case .openSettings(let url):
                        Button("Open Settings") { _ = NSWorkspace.shared.open(url) }
                            .accessibilityLabel("Open Settings for \(row.permission.name)")
                    case nil:
                        EmptyView()
                    }
                }
            }
            if state != .notBundled, let home = configs.first(where: { $0.service is HomeService }) {
                HomeAccessRow(isHomeOn: home.binding.wrappedValue, hint: "For Home") {
                    Task {
                        await model.check()
                        await probe()
                    }
                }
            }
        } header: {
            Text("Permissions")
        } footer: {
            if let note = model.note, !note.isError {
                Text(note.text)
            } else {
                Text("System Settings lists these under iMCP+, since iMCP+ Helper is part of iMCP+.")
            }
        }
    }

    private func advancedSection(state: HomeHelperLocator.State, isBusy: Bool) -> some View {
        Section {
            ExpandableRow(isExpanded: $showsAdvanced) {
                RowLabel(title: "Advanced") {
                    SettingsIcon(symbol: "wrench.and.screwdriver", color: .gray)
                }
            } content: {
                LabeledContent {
                    switch state {
                    case .notBundled:
                        EmptyView()
                    case .notRegistered:
                        Button("Turn On") { Task { await register() } }
                            .disabled(isBusy)
                            .accessibilityLabel("Turn on iMCP+ Helper")
                    case .needsApproval:
                        Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    case .registered:
                        Button("Turn Off…") { isConfirmingUnregister = true }
                            .disabled(isBusy)
                    }
                } label: {
                    Text("iMCP+ Helper")
                    Text(
                        "iMCP+ turns iMCP+ Helper back on by itself when it stops answering. Turn it off only to start over."
                    )
                }
            }
        }
    }

    // MARK: - Actions

    private func restart() async {
        await model.restart()
        await probe()
    }

    private func register() async {
        await model.register()
        // Turning Home on needs the helper, so Home that is on starts now that it can.
        if model.helperState == .registered,
            serverController.computedServiceConfigs.first(where: { $0.service is HomeService })?.binding
                .wrappedValue == true
        {
            try? await HomeService.shared.activate()
        }
        await probe()
    }

    private func unregister() async {
        isUnregistering = true
        defer { isUnregistering = false }
        do {
            try await HomeService.shared.unregister()
            unregisterError = nil
        } catch {
            unregisterError = error.localizedDescription
        }
        answer = .unknown
        await model.check()
    }

    /// Asks a registered helper for its status, which starts it if it isn't running.
    /// iMCP registers a helper again by itself if it doesn't answer.
    private func probe() async {
        lastFailure = await HomeService.shared.lastFailure
        guard HomeService.shared.state() == .registered else {
            answer = .unknown
            return
        }
        answer = .checking
        do {
            _ = try await HomeService.shared.homeKitStatus()
            answer = .answered
        } catch {
            answer = .failed(HelperAccessModel.message(for: error))
        }
        await model.check()
    }

    // MARK: - Helpers

    private struct UseRow: Identifiable {
        let use: HelperUse
        let config: ServiceConfig
        var id: String { use.id }
    }

    /// The services in this build that use the helper, with their settings.
    private func uses(in configs: [ServiceConfig]) -> [UseRow] {
        HelperUse.all.compactMap { use in
            if let engine = use.engine, !EngineCatalog.shared.isBundled(engine.rawValue) { return nil }
            guard let config = configs.first(where: { $0.id == use.serviceID }) else { return nil }
            return UseRow(use: use, config: config)
        }
    }

    private func engineToolCount(_ use: HelperUse, _ config: ServiceConfig) -> Int {
        guard let engine = use.engine else { return 0 }
        return HelperOverview.engineToolCount(
            serviceTools: config.service.tools.map(\.name),
            engineTools: EngineCatalog.shared.toolNames(for: engine.rawValue)
        )
    }

    private func usedBy(_ permission: EnginePermission) -> String {
        if permission == .fullDiskAccess {
            return "For Messages, Notes, Safari, Mail, and Voice Memos"
        }
        let names = HelperEngine.engines(model.engines, needing: permission).map(\.serviceName)
        return "For \(ListFormatter.localizedString(byJoining: names))"
    }

    private func statusProblem(_ status: HelperStatus) -> String? {
        if let unregisterError { return unregisterError }
        if let note = model.note, note.isError { return note.text }
        if case .notAnswering(let reason) = status { return reason }
        if status.needsAttention, let lastFailure { return lastFailure }
        return nil
    }

    private func badgeKind(_ status: HelperStatus) -> StatusBadge.Kind {
        switch status {
        case .running: .good
        case .notRegistered, .needsApproval, .notAnswering: .attention
        case .notBundled, .registered, .checking: .neutral
        }
    }

    private func kind(_ state: PermissionState) -> StatusBadge.Kind {
        switch state {
        case .granted: .good
        case .denied: .attention
        case .notDetermined, .notChecked: .neutral
        }
    }
}

/// The short line about iMCP Helper in a service's pane, with a button that opens the iMCP Helper pane.
/// It says when something the helper needs for this service is missing.
struct HelperServiceSection: View {
    /// The line under the helper's name.
    let line: String
    var isOn: Bool
    /// Adds Home access, which Home needs in its own pane.
    var includesHomeAccess = false

    @AppStorage("settingsPane") private var pane = SettingsPane.general
    @State private var model: HelperAccessModel

    init(
        serverController: ServerController,
        engine: HelperEngine?,
        line: String,
        isOn: Bool,
        includesHomeAccess: Bool = false
    ) {
        self.line = line
        self.isOn = isOn
        self.includesHomeAccess = includesHomeAccess
        _model = State(
            initialValue: HelperAccessModel(
                engines: engine.map { [$0] } ?? [],
                client: .live(serverController: serverController)
            )
        )
    }

    var body: some View {
        Section {
            LabeledContent {
                Button("Show") { pane = .helper }
                    .accessibilityLabel("Show iMCP+ Helper settings")
            } label: {
                RowLabel(title: "iMCP+ Helper", subtitle: line) {
                    SettingsIcon(symbol: SettingsPane.helper.symbol, color: .gray)
                }
            }
            // Checking asks for nothing and doesn't start the helper.
            .task(id: isOn) { await model.check() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await model.check() }
            }

            if includesHomeAccess, model.helperState != .notBundled {
                // Allow registers the helper if it isn't, so the state is read again.
                HomeAccessRow(isHomeOn: isOn) { Task { await model.check() } }
            }
        } footer: {
            if let problem = HelperOverview.serviceProblem(helperState: model.helperState, rows: model.rows) {
                Text(problem)
                    .foregroundStyle(.orange)
            }
        }
    }
}

extension EnginePermission {
    /// The symbol and color of the permission's row, after the service it's for.
    var symbol: String {
        switch self {
        case .fullDiskAccess: "internaldrive.fill"
        case .reminders, .automation(.reminders): "list.bullet"
        case .speechRecognition: "waveform"
        case .automation(.notes): "note.text"
        case .automation(.mail): "envelope.fill"
        }
    }

    var color: Color {
        switch self {
        case .fullDiskAccess: .gray
        case .reminders, .automation(.reminders): .orange
        case .speechRecognition: .red
        case .automation(.notes): .yellow
        case .automation(.mail): .blue
        }
    }
}
