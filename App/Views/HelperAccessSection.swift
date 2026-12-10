import AppKit
import SwiftUI

/// A permission or status with its state, and the button that changes it.
struct PermissionRow<Actions: View>: View {
    let name: String
    let status: String
    let kind: StatusBadge.Kind
    var isGranted = false
    var detail: String?
    /// The row's icon, so permission rows line up with the other rows in Settings.
    var symbol: String?
    var color: Color = .gray
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack {
            // VoiceOver reads the name and its state as one item, and each button as another.
            HStack(spacing: 10) {
                if let symbol {
                    SettingsIcon(symbol: symbol, color: color)
                }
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

/// Full Disk Access status and System Settings shortcut, shared between Onboarding and Settings.
struct FullDiskAccessRow: View {
    var hint: String?

    @State private var isGranted = false

    var body: some View {
        PermissionRow(
            name: EnginePermission.fullDiskAccess.name,
            status: isGranted ? "Allowed" : "Not allowed",
            kind: isGranted ? .good : .neutral,
            isGranted: isGranted,
            detail: isGranted ? nil : hint,
            symbol: EnginePermission.fullDiskAccess.symbol,
            color: EnginePermission.fullDiskAccess.color
        ) {
            if !isGranted {
                Button("Open Settings") {
                    _ = NSWorkspace.shared.open(EnginePermission.fullDiskAccess.settingsURL)
                }
                .accessibilityLabel("Open Settings for Full Disk Access")
            }
        }
        .task { await check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await check() }
        }
    }

    private func check() async {
        isGranted = await SystemPermissions.state(of: .fullDiskAccess) == .granted
    }
}

/// Home access, which macOS asks for only when the person presses Allow here,
/// in the Home settings or the setup window.
struct HomeAccessRow: View {
    /// Changes when Home is turned on or off, which is a reason to read access again.
    var isHomeOn: Bool
    /// Said under the name while access wasn't asked for.
    var hint: String?
    /// Called after an action, which can register the helper.
    var helperChanged: () -> Void = {}

    @State private var model = HomeAccessModel(client: .live)

    private static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_HomeKit"
    )!

    var body: some View {
        PermissionRow(
            name: "Home Access",
            status: status,
            kind: kind,
            isGranted: model.status == .allowed(problem: nil),
            detail: detail,
            symbol: "house.fill",
            color: .orange
        ) {
            switch model.status {
            case .notAllowed:
                Button("Allow") { run { await model.allow() } }
                    .accessibilityLabel("Allow Home Access")
            case .denied:
                Button("Open Settings") { _ = NSWorkspace.shared.open(Self.settingsURL) }
                    .accessibilityLabel("Open Settings for Home Access")
                restartButton
            case .allowed(problem: .some), .unavailable:
                restartButton
            case .checking, .allowed(problem: .none):
                EmptyView()
            }
        }
        // Reading asks macOS for nothing.
        .task(id: isHomeOn) { await model.check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.check() }
        }
    }

    private var restartButton: some View {
        Button("Restart") { run { await model.restart() } }
            .accessibilityLabel("Restart iMCP+ Helper")
            .disabled(model.isWorking)
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        Task {
            await action()
            helperChanged()
            // iMCP stays behind other windows after a permission prompt closes.
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private var status: String {
        switch model.status {
        case .checking: "Checking"
        case .notAllowed: "Not allowed"
        case .allowed: "Allowed"
        case .denied: "Denied"
        case .unavailable: "Unavailable"
        }
    }

    private var kind: StatusBadge.Kind {
        switch model.status {
        case .checking, .notAllowed: .neutral
        case .allowed: .good
        case .denied, .unavailable: .attention
        }
    }

    private var detail: String? {
        switch model.status {
        case .notAllowed: hint
        case .allowed(let problem): problem
        case .unavailable(let reason): reason
        case .checking, .denied: nil
        }
    }
}

extension HelperEngine {
    /// The engine that adds tools to `service`, if one does.
    init?(service: any Service) {
        switch service {
        case is NotesService: self = .notes
        case is MailService: self = .mail
        default: return nil
        }
    }
}

extension HelperAccessModel.Client {
    /// This Mac's permissions and this build's iMCP Helper. Tools that it lists anew go on to clients.
    static func live(serverController: ServerController) -> Self {
        Self(
            permissionState: { await SystemPermissions.state(of: $0) },
            requestPermission: {
                try await SystemPermissions.request($0)
                // iMCP stays behind other windows after a permission prompt closes.
                NSApp.activate(ignoringOtherApps: true)
            },
            helperState: { HomeService.shared.state() },
            refreshTools: { engine in
                guard try await EngineCatalog.shared.refresh(engine.rawValue) else { return }
                serverController.objectWillChange.send()
                serverController.toolListChanged()
            },
            register: { try await HomeService.shared.register() },
            restart: { try await HomeService.shared.restartHelper() }
        )
    }
}

extension HomeAccessModel.Client {
    static var live: Self {
        Self(
            helperState: { HomeService.shared.state() },
            status: { try await HomeService.shared.homeKitStatus() },
            allow: { try await HomeService.shared.requestHomeAccess() },
            restart: { try await HomeService.shared.restartHelper() }
        )
    }
}
