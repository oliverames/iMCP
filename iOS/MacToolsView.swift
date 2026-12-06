import SwiftUI

/// Every Mac domain the iPhone can reach through iMCP, shown as a native iOS 27
/// list so the app is a natural counterpart to the Mac app. Each row names the
/// typed Siri tool that acts on that domain; the generic Run Mac Tool bridge
/// covers everything else.
struct MacToolsView: View {
    struct Domain: Identifiable {
        let id: String
        let name: String
        let symbol: String
        let tint: Color
        let tool: String
    }

    static let domains: [Domain] = [
        .init(id: "mail", name: "Mail", symbol: "envelope", tint: .blue, tool: "Search Mac Mail"),
        .init(id: "messages", name: "Messages", symbol: "message", tint: .green, tool: "Send Mac Message"),
        .init(id: "notes", name: "Notes", symbol: "note.text", tint: .yellow, tool: "Search Notes"),
        .init(id: "safari", name: "Safari", symbol: "safari", tint: .blue, tool: "List Safari Tabs"),
        .init(id: "files", name: "Files", symbol: "folder", tint: .blue, tool: "Read Mac File"),
        .init(id: "reminders", name: "Reminders", symbol: "checklist", tint: .orange, tool: "Reminders Due Today"),
        .init(id: "calendar", name: "Calendar", symbol: "calendar", tint: .red, tool: "Calendar Events"),
        .init(id: "contacts", name: "Contacts", symbol: "person.crop.circle", tint: .gray, tool: "Search Contacts"),
        .init(id: "home", name: "Home", symbol: "house", tint: .orange, tool: "Home Accessories"),
        .init(id: "music", name: "Music", symbol: "music.note", tint: .pink, tool: "Now Playing"),
        .init(id: "shortcuts", name: "Shortcuts", symbol: "wand.and.stars", tint: .purple, tool: "Run Mac Shortcut"),
        .init(id: "terminal", name: "Terminal", symbol: "terminal", tint: .gray, tool: "Run Mac Tool"),
        .init(
            id: "voicemail",
            name: "Voicemail",
            symbol: "phone.badge.waveform",
            tint: .gray,
            tool: "Fetch Voicemails"
        ),
        .init(id: "calls", name: "Calls", symbol: "phone", tint: .green, tool: "Call History"),
        .init(id: "utilities", name: "Utilities", symbol: "ellipsis.circle", tint: .gray, tool: "List Tools on My Mac"),
    ]

    var body: some View {
        List(Self.domains) { domain in
            Label {
                Text(domain.name)
            } icon: {
                Image(systemName: domain.symbol)
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(domain.tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .accessibilityElement(children: .combine)
        }
        .navigationTitle("Mac Tools")
    }
}
