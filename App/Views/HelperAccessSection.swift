import AppKit
import ServiceManagement
import SwiftUI

/// What an engine adds to Notes, Reminders, or Mail: the permissions that it needs,
/// and how many tools iMCP Helper lists for it.
struct HelperAccessSection: View {
    var isOn: Bool
    var toolCount: Int

    @State private var model: HelperAccessModel

    init(serverController: ServerController, engine: HelperEngine, isOn: Bool, toolCount: Int) {
        self.isOn = isOn
        self.toolCount = toolCount
        _model = State(
            initialValue: HelperAccessModel(
                engine: engine,
                client: .live(engine: engine, serverController: serverController)
            )
        )
    }

    var body: some View {
        Section {
            LabeledContent {
                HStack {
                    if model.isWorking {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Working")
                    }
                    helperButtons
                        .disabled(model.isWorking || !isOn)
                }
            } label: {
                Text("iMCP Helper")
                Text(toolSummary)
            }
            // Permissions can be granted while the service is off. Checking asks for nothing.
            .task(id: isOn) { await model.check() }
            // A grant made in System Settings shows when the person comes back.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await model.check() }
            }

            ForEach(model.rows) { row in
                PermissionRow(
                    name: row.permission.name,
                    status: row.state.text,
                    kind: kind(row.state),
                    isGranted: row.state == .granted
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
        } footer: {
            if let note = model.note {
                if note.isError {
                    Text(note.text)
                        .foregroundStyle(.red)
                } else {
                    Text(note.text)
                }
            }
        }
    }

    private var toolSummary: String {
        switch toolCount {
        case 0: "No tools listed"
        case 1: "1 tool listed"
        default: "\(toolCount) tools listed"
        }
    }

    @ViewBuilder
    private var helperButtons: some View {
        switch model.helperState {
        case nil, .notBundled:
            EmptyView()
        case .notRegistered:
            Button("Register") { Task { await model.register() } }
                .accessibilityLabel("Register iMCP Helper")
        case .needsApproval:
            Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
        case .registered:
            Button("Refresh") { Task { await model.refresh() } }
                .accessibilityLabel("Refresh tools")
            Button("Restart") { Task { await model.restart() } }
                .accessibilityLabel("Restart iMCP Helper")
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

/// A permission or status with its state, and the button that changes it.
struct PermissionRow<Actions: View>: View {
    let name: String
    let status: String
    let kind: StatusBadge.Kind
    var isGranted = false
    var detail: String?
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack {
            // VoiceOver reads the name and its state as one item, and each button as another.
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    if let detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                StatusBadge(text: status, kind: kind, symbol: isGranted ? "checkmark" : nil)
            }
            .accessibilityElement(children: .combine)
            actions()
        }
    }
}

/// Whether HomeKit is ready in iMCP Helper. Asking starts the helper, which asks for Home access the first time.
struct HomeKitStatusRow: View {
    /// Changes when Home is turned on or off, which is a reason to ask again.
    var isHomeOn: Bool

    @State private var model = HomeKitStatusModel(client: .live)

    private static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_HomeKit"
    )!

    var body: some View {
        PermissionRow(
            name: "HomeKit",
            status: status,
            kind: kind,
            isGranted: model.status == .ready,
            detail: detail
        ) {
            if case .notReady = model.status {
                Button("Open Settings") { _ = NSWorkspace.shared.open(Self.settingsURL) }
                    .accessibilityLabel("Open Settings for HomeKit")
                Button("Restart") { Task { await model.restart() } }
                    .accessibilityLabel("Restart iMCP Helper")
                    .disabled(model.isWorking)
            }
        }
        .task(id: isHomeOn) { await model.check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.check() }
        }
    }

    private var status: String {
        switch model.status {
        case .checking: "Checking"
        case .ready: "Ready"
        case .notReady: "Not ready"
        }
    }

    private var kind: StatusBadge.Kind {
        switch model.status {
        case .checking: .neutral
        case .ready: .good
        case .notReady: .attention
        }
    }

    private var detail: String? {
        if case .notReady(let reason) = model.status { reason } else { nil }
    }
}

extension HelperEngine {
    /// The engine that adds tools to `service`, if one does.
    init?(service: any Service) {
        switch service {
        case is NotesService: self = .notes
        case is RemindersService: self = .reminders
        case is MailService: self = .mail
        default: return nil
        }
    }
}

extension HelperAccessModel.Client {
    /// This Mac's permissions and this build's iMCP Helper. Tools that it lists anew go on to clients.
    static func live(engine: HelperEngine, serverController: ServerController) -> Self {
        Self(
            permissionState: { await SystemPermissions.state(of: $0) },
            requestPermission: {
                try await SystemPermissions.request($0)
                // iMCP stays behind other windows after a permission prompt closes.
                NSApp.activate(ignoringOtherApps: true)
            },
            helperState: { HomeService.shared.state() },
            refreshTools: {
                guard try await EngineCatalog.shared.refresh(engine.rawValue) else { return }
                serverController.objectWillChange.send()
                serverController.toolListChanged()
            },
            register: { try await HomeService.shared.register() },
            restart: { try await HomeService.shared.restartHelper() }
        )
    }
}

extension HomeKitStatusModel.Client {
    static var live: Self {
        Self(
            status: { try await HomeService.shared.homeKitStatus() },
            restart: { try await HomeService.shared.restartHelper() }
        )
    }
}
