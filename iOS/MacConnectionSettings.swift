import SwiftUI

/// Enter the Mac's `/mcp` address and an iMCP access token so the Siri tools can
/// reach the Mac. The values are stored in the Keychain and never shown again.
struct MacConnectionSection: View {
    @State private var endpoint = MacEndpoint.load()
    @State private var isPaired = PhoneCredentials.load() != nil
    @State private var urlText = ""
    @State private var tokenText = ""
    @State private var error: String?
    @State private var saved = false
    @State private var findsMacItems = MacEntityIndex.isEnabled
    @State private var macItemsSummary = "Lets Siri find your Mac's notes and contacts by name."

    var body: some View {
        Section {
            if endpoint != nil {
                RowLabel(title: "Configured", subtitle: endpoint?.url.absoluteString) {
                    SettingsIcon(symbol: "point.3.connected.trianglepath.dotted", color: .green)
                }
                Button("Change", role: .destructive) { clear() }
            } else if !isPaired {
                TextField("https://imcp.dev/mcp", text: $urlText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("Access token (imcp_…)", text: $tokenText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save") { save() }
                    .disabled(
                        urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                if saved {
                    Text("Saved. The Siri tools can reach the Mac now.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                RowLabel(
                    title: "Paired",
                    subtitle: PhoneCredentials.load()?.macName ?? "Your Mac"
                ) {
                    SettingsIcon(symbol: "link", color: .blue)
                }
            }
            if isPaired || endpoint != nil {
                Toggle(isOn: $findsMacItems) {
                    Text("Find Mac Notes and Contacts")
                    Text(macItemsSummary)
                }
                .onChange(of: findsMacItems) { _, on in
                    UserDefaults.standard.set(on, forKey: MacEntityIndex.enabledKey)
                    Task {
                        if on {
                            try? await MacEntityIndex.refresh(force: true)
                        } else {
                            await MacEntityIndex.removeAll()
                        }
                        await loadMacItemsSummary()
                    }
                }
                .task { await loadMacItemsSummary() }
            }
        } header: {
            Text("Mac Connection")
        } footer: {
            Text(
                isPaired
                    ? "Siri can read from this Mac through the pairing. To let Siri change things after you confirm, turn on \"Siri can make changes\" for this iPhone in iMCP on your Mac (Settings > iPhone & iPad)."
                    : "Enter the Mac address and an access token from iMCP on your Mac (Settings > Advanced), or pair from the status screen. The token stays in the Keychain and is only sent to that Mac."
            )
        }
    }

    /// How many of the Mac's notes and contacts this iPhone keeps for Siri.
    private func loadMacItemsSummary() async {
        let held = await MacEntityStore.shared.load()
        guard findsMacItems, held.refreshedAt != nil else {
            macItemsSummary =
                "Lets Siri find your Mac's notes and contacts by name. Titles, folders, names, phone numbers, and email addresses stay on this iPhone."
            return
        }
        macItemsSummary =
            "\(held.notes.count) notes and \(held.contacts.count) contacts from your Mac, kept on this iPhone for Siri. Note text stays on the Mac."
    }

    private func save() {
        let url = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: url), parsed.scheme == "https" || parsed.scheme == "http" else {
            error = "Enter a full http:// or https:// address."
            return
        }
        let value = MacEndpoint(url: parsed, token: token)
        do {
            try value.save()
            endpoint = value
            tokenText = ""
            error = nil
            saved = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func clear() {
        MacEndpoint.delete()
        endpoint = nil
        urlText = ""
        tokenText = ""
        saved = false
    }
}
