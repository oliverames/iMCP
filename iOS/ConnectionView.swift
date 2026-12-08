import SwiftUI
import UIKit

/// The paired Mac's page: its routes, which to use, and unpairing.
/// It follows the Mac app's iPhone & iPad settings, where the Mac's owner chooses the routes.
struct ConnectionView: View {
    @ObservedObject var connection: PhoneConnection

    @State private var tailnetHost: String
    @State private var tailnetPort: String
    @State private var funnelURL: String
    @State private var cloudflareURL: String
    @State private var error: String?
    @State private var savedAddresses = false
    @State private var isRefreshing = false
    @State private var refreshMessage: String?
    @State private var confirmingUnpair = false

    init(connection: PhoneConnection) {
        self.connection = connection
        _tailnetHost = State(initialValue: connection.credentials?.tailnetHost ?? "")
        _tailnetPort = State(
            initialValue: connection.credentials?.tailnetPort.map(String.init)
                ?? String(MobileLink.defaultRemotePort)
        )
        _funnelURL = State(initialValue: connection.credentials?.funnelURL ?? "")
        _cloudflareURL = State(initialValue: connection.credentials?.cloudflareURL ?? "")
    }

    private var macName: String { connection.credentials?.macName ?? "Your Mac" }

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") { MacConnectionBadge(connection: connection) }
                if let detail = connection.statusDetail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                if connection.phase == .connected, let transport = connection.activeTransport {
                    LabeledContent("Connected over", value: transport.routeName)
                }
            } footer: {
                Text("Connects over your home network, or through the internet anywhere else. Nothing to set up.")
            }

            // Routes, the route picker and typed addresses are set aside: the phone connects automatically through
            // the hub (2026-12-07).
            /*
            routesSection

            Section {
                Picker(selection: modeBinding) {
                    ForEach(MobileTransportMode.allCases, id: \.self) { mode in
                        Text(mode.routeName).tag(mode)
                    }
                } label: {
                    RowLabel(title: "Connect via") {
                        SettingsIcon(symbol: "point.3.connected.trianglepath.dotted", color: .indigo)
                    }
                }
                .pickerStyle(.menu)
            } footer: {
                Text(
                    connection.transportMode == .automatic
                        ? "Tries each route in your Mac's order."
                        : "Uses \(connection.transportMode.routeName) only."
                )
            }

            if connection.credentials?.configuration == nil {
                addressesSection
            }
            */

            Section {
                Button(role: .destructive) {
                    confirmingUnpair = true
                } label: {
                    Text("Unpair This \(UIDevice.current.model)")
                }
            }
        }
        .navigationTitle(macName)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await refreshConfiguration() }
        .confirmationDialog(
            "Unpair from \(macName)?",
            isPresented: $confirmingUnpair,
            titleVisibility: .visible
        ) {
            Button("Unpair", role: .destructive) { Task { await connection.unpair() } }
        } message: {
            Text(
                "This device stops sending data and asks the Mac to forget it. If no other device is paired, the Mac also deletes its copy of the data. If the Mac can't be reached, remove this device in iMCP Pro Settings on the Mac."
            )
        }
    }

    // MARK: Routes

    @ViewBuilder
    private var routesSection: some View {
        Section {
            if let configuration = connection.credentials?.configuration {
                if configuration.routes.isEmpty {
                    EmptyRow(symbol: "point.3.connected.trianglepath.dotted", text: "Your Mac offers no routes")
                }
                ForEach(configuration.routes) { route in
                    LabeledContent {
                        badge(for: route.kind.mode)
                    } label: {
                        RowLabel(title: route.kind.mode.routeName, subtitle: address(of: route)) {
                            SettingsIcon(symbol: route.kind.mode.routeSymbol, color: .blue)
                        }
                    }
                }
            }
            Button {
                Task { await refreshConfiguration() }
            } label: {
                HStack {
                    Text("Check for Changes")
                    if isRefreshing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(isRefreshing)
        } header: {
            Text("Routes")
        } footer: {
            if let refreshMessage {
                Text(refreshMessage)
            } else if connection.credentials?.configuration == nil {
                Text("Your Mac hasn't sent its routes yet, so this \(UIDevice.current.model) uses the addresses below.")
            } else {
                Text(
                    "Your Mac chooses these in iMCP Pro Settings > iPhone & iPad."
                )
            }
        }
    }

    @ViewBuilder
    private func badge(for mode: MobileTransportMode) -> some View {
        if connection.phase == .connected, connection.activeTransport == mode {
            StatusBadge(text: "Connected", kind: .good)
        } else if connection.transportMode != .automatic, connection.transportMode != mode {
            StatusBadge(text: "Not used")
        } else {
            StatusBadge(text: "Ready")
        }
    }

    private func address(of route: MobileRoute) -> String? {
        if let url = route.url { return url }
        if let host = route.host { return route.port.map { "\(host):\($0)" } ?? host }
        return nil
    }

    // MARK: Addresses set on this device

    @ViewBuilder
    private var addressesSection: some View {
        Section {
            AddressField(title: "Tailscale", prompt: "Host or IP address", text: $tailnetHost)
            AddressField(title: "Tailscale port", prompt: String(MobileLink.defaultRemotePort), text: $tailnetPort)
                .keyboardType(.numberPad)
            AddressField(title: "Tailscale public address", prompt: "wss://mac.tailnet.ts.net/mobile", text: $funnelURL)
            AddressField(title: "Cloudflare Tunnel", prompt: "wss://imcp.example.com/mobile", text: $cloudflareURL)
            Button("Save Addresses", action: saveAddresses)
        } header: {
            Text("Addresses")
        } footer: {
            if let error {
                Text(error).foregroundStyle(.red)
            } else if savedAddresses {
                Text("Saved.")
            } else {
                Text("Used until your Mac sends its own routes.")
            }
        }
    }

    // MARK: Actions

    private var modeBinding: Binding<MobileTransportMode> {
        Binding(
            get: { connection.transportMode },
            set: { connection.setTransportMode($0) }
        )
    }

    private func refreshConfiguration() async {
        isRefreshing = true
        refreshMessage = nil
        refreshMessage = await connection.refreshConfiguration()
        isRefreshing = false
    }

    private func saveAddresses() {
        let trimmedPort = tailnetPort.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort = trimmedPort.isEmpty ? nil : UInt16(trimmedPort)
        if !trimmedPort.isEmpty, parsedPort == nil || parsedPort == 0 {
            error = "Enter a port from 1 to 65535."
            return
        }
        do {
            try connection.updateEndpoints(
                tailnetHost: tailnetHost,
                tailnetPort: parsedPort,
                funnelURL: funnelURL,
                cloudflareURL: cloudflareURL
            )
            error = nil
            savedAddresses = true
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// An address with its name above it, so a long address has the row's whole width.
private struct AddressField: View {
    let title: String
    let prompt: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField(title, text: $text, prompt: Text(prompt))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
        }
    }
}

/// Pairing with a Mac: scan the code it shows, or paste its link.
struct PairingView: View {
    @ObservedObject var connection: PhoneConnection
    let done: () -> Void
    @State private var link = ""
    @State private var error: String?
    @State private var pairing = false

    var body: some View {
        NavigationStack {
            Form {
                if PairingScanner.isAvailable {
                    Section {
                        PairingScanner { text in submit(text) }
                            .aspectRatio(1, contentMode: .fit)
                            .listRowInsets(EdgeInsets())
                            .overlay {
                                if pairing {
                                    ProgressView("Pairing…")
                                        .padding()
                                        .glassEffect(in: .rect(cornerRadius: 16))
                                }
                            }
                    } footer: {
                        Text(
                            "In iMCP Pro on your Mac, open Settings > iPhone & iPad and click Pair a New Device, then point the camera at the code."
                        )
                    }
                }
                Section {
                    TextField("imcp://pair?…", text: $link)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit { submit(link) }
                    Button("Pair") { submit(link) }
                        .disabled(link.isEmpty || pairing)
                } header: {
                    Text("Or Paste the Pairing Link")
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Pair with a Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel, action: done) }
            }
        }
    }

    private func submit(_ text: String) {
        guard !pairing else { return }
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            let code = MobilePairingCode(url: url)
        else {
            error = "That isn't an iMCP Pro pairing code."
            return
        }
        pairing = true
        Task {
            do {
                try await connection.pair(code)
                done()
            } catch {
                self.error = error.localizedDescription
            }
            pairing = false
        }
    }
}
