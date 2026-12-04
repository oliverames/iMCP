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

    var body: some View {
        Section {
            if endpoint != nil {
                LabeledContent("Mac", value: "Configured")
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
                LabeledContent("Mac", value: "Paired")
            }
        } header: {
            Text("Mac Connection")
        } footer: {
            Text(
                "Create an access token in iMCP on your Mac (Settings > Advanced), then enter the Mac address and token here. The token is stored in the Keychain and never leaves this device except to call the Mac."
            )
        }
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
