import SwiftUI

/// A service of iMCP on the Mac, with the same name, symbol, color, and description
/// that the Mac app's menu and Settings use, and the Siri actions on this iPhone that reach it.
///
/// Health, Alarms, and Device data come from this iPhone, so they are under "This iPhone", not here.
/// Capture and Photos are excluded from Siri by `SiriToolPolicy` and aren't listed.
struct MacService: Identifiable, Hashable {
    let id: String
    let name: String
    let summary: String
    let symbol: String
    let color: Color
    /// The App Intents that Siri can use on the service, by their titles in Shortcuts.
    let actions: [String]
    /// Actions that are in Shortcuts but aren't Siri tools.
    var shortcutsOnly: [String] = []
    /// Optional policy note shown on the service detail screen (e.g., Terminal read-only).
    var siriNote: String? = nil

    static let all: [MacService] = [
        .init(
            id: "calendar",
            name: "Calendar",
            summary: "View, create, update, and delete calendar events.",
            symbol: "calendar",
            color: .red,
            actions: ["Calendar Events"]
        ),
        .init(
            id: "contacts",
            name: "Contacts",
            summary: "Look up your own contact card, and search, create, and update contacts.",
            symbol: "person.crop.square.filled.and.at.rectangle.fill",
            color: .brown,
            actions: ["Message Mac Contact"],
            shortcutsOnly: ["Search Contacts"]
        ),
        .init(
            id: "files",
            name: "Files",
            summary: "Read and search the folders that you share, and, if you allow it, change files in them.",
            symbol: "folder.fill",
            color: .teal,
            actions: ["Read Mac File", "Search Mac Files"]
        ),
        .init(
            id: "home",
            name: "Home",
            summary: "Control HomeKit accessories, scenes, and automations, and organize rooms and zones.",
            symbol: "house.fill",
            color: .orange,
            actions: ["Home Accessories"]
        ),
        .init(
            id: "location",
            name: "Location",
            summary: "Get your current location, and convert between addresses and coordinates.",
            symbol: "location.fill",
            color: .blue,
            actions: ["Current Location"]
        ),
        .init(
            id: "maps",
            name: "Maps",
            summary: "Search for places, get directions and travel times, and generate map images.",
            symbol: "mappin.and.ellipse",
            color: .purple,
            actions: []
        ),
        .init(
            id: "mail",
            name: "Mail",
            summary: "Search and read the mail stored on your Mac, and open new drafts in your email app.",
            symbol: "envelope.fill",
            color: .blue,
            actions: ["Search Mac Mail", "Read Mac Mail"]
        ),
        .init(
            id: "messages",
            name: "Messages",
            summary:
                "Read, search, and export conversations with their reactions, replies, edits, polls, and attachments, and, if you allow it, send messages and files.",
            symbol: "message.fill",
            color: .green,
            actions: ["Send Mac Message"]
        ),
        .init(
            id: "music",
            name: "Music",
            summary: "See what's playing in Music, control playback, and search the Apple Music catalog.",
            symbol: "music.note",
            color: .black,
            actions: ["Now Playing"]
        ),
        .init(
            id: "notes",
            name: "Notes",
            summary: "Search notes by text, folder, or date, and read them as Markdown.",
            symbol: "note.text",
            color: .yellow,
            actions: ["Read Mac Note", "Create Mac Note", "Append to Mac Note"],
            shortcutsOnly: ["Search Notes"]
        ),
        .init(
            id: "phone",
            name: "Phone",
            summary: "View the call history synced from your iPhone, and start calls with confirmation.",
            symbol: "phone.fill",
            color: .green,
            actions: ["Call History"]
        ),
        .init(
            id: "reminders",
            name: "Reminders",
            summary: "View, create, update, and delete reminders and reminder lists.",
            symbol: "list.bullet",
            color: .orange,
            actions: ["Reminders Due Today"]
        ),
        .init(
            id: "safari",
            name: "Safari",
            summary:
                "See your tabs here and on your other devices, and search bookmarks, the Reading List, and History.",
            symbol: "safari.fill",
            color: .blue,
            actions: ["List Safari Tabs"]
        ),
        .init(
            id: "shortcuts",
            name: "Shortcuts",
            summary:
                "List, run, view, and start creating shortcuts on your Mac. A new shortcut is added only after you confirm it in Shortcuts.",
            symbol: "square.2.layers.3d",
            color: .indigo,
            actions: ["List Shortcuts", "Run Mac Shortcut"]
        ),
        .init(
            id: "terminal",
            name: "Terminal",
            summary: "Offer your own command-line tools to AI apps.",
            symbol: "apple.terminal.fill",
            color: .gray.mix(with: .black, by: 0.5),
            actions: [],
            siriNote: "Read-only through Siri. Commands that make changes run only from your Mac."
        ),
        .init(
            id: "voiceMemos",
            name: "Voice Memos",
            summary: "Fetch recordings from Voice Memos, with their transcripts and audio, and rename them.",
            symbol: "waveform",
            color: .red,
            actions: []
        ),
        .init(
            id: "voicemail",
            name: "Voicemail",
            summary: "Fetch the voicemails synced from your iPhone, with their transcripts and audio.",
            symbol: "recordingtape",
            color: .green,
            actions: ["Fetch Voicemails"]
        ),
        .init(
            id: "weather",
            name: "Weather",
            summary: "Get current weather and daily, hourly, and minute-by-minute forecasts.",
            symbol: "cloud.sun.fill",
            color: .cyan,
            actions: []
        ),
    ]

    static func == (lhs: MacService, rhs: MacService) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The Mac's services, as the Mac app's menu lists them: a circle icon and a name.
struct MacServicesView: View {
    var body: some View {
        List {
            Section {
                ForEach(MacService.all) { service in
                    NavigationLink(value: MacTabRoute.service(service)) {
                        RowLabel(title: service.name, subtitle: subtitle(for: service)) {
                            ServiceIcon(symbol: service.symbol, color: service.color)
                        }
                    }
                }
            } footer: {
                Text(
                    "Each service works while it's on in iMCP+ on your Mac. Siri asks before it changes anything."
                )
            }
        }
        .navigationTitle("Mac Services")
    }

    private func subtitle(for service: MacService) -> String {
        if service.id == "terminal" { return "Read-only via Siri" }
        switch service.actions.count {
        case 0: return "Ask Siri in iMCP+"
        case 1: return service.actions[0]
        default: return "\(service.actions.count) Siri actions"
        }
    }
}

/// One of the Mac's services: what it does, and how to reach it from this iPhone.
struct MacServiceView: View {
    let service: MacService

    var body: some View {
        List {
            Section {
                ServiceHeader(
                    symbol: service.symbol,
                    color: service.color,
                    title: service.name,
                    summary: service.summary
                )
            } footer: {
                Text(
                    service.siriNote
                        ?? "Turn \(service.name) on or off in iMCP+ on your Mac."
                )
            }

            if !service.actions.isEmpty {
                Section {
                    ForEach(service.actions, id: \.self) { action in
                        Label(action, systemImage: "apple.intelligence")
                    }
                } header: {
                    Text("Siri and Shortcuts")
                } footer: {
                    Text("Ask Siri in iMCP+, or find these actions in Shortcuts.")
                }
            }

            Section {
                Label("Run Mac Tool", systemImage: "apple.intelligence")
            } header: {
                Text(service.actions.isEmpty ? "Siri and Shortcuts" : "All Other \(service.name) Tools")
            } footer: {
                Text(
                    service.actions.isEmpty
                        ? "Ask Siri to use \(service.name) in iMCP+, or use Run Mac Tool in Shortcuts. It can call any \(service.name) tool your Mac offers."
                        : "Run Mac Tool calls any other \(service.name) tool your Mac offers."
                )
            }

            if !service.shortcutsOnly.isEmpty {
                Section {
                    ForEach(service.shortcutsOnly, id: \.self) { action in
                        Label(action, systemImage: "square.2.layers.3d")
                    }
                } header: {
                    Text("Shortcuts Only")
                } footer: {
                    Text(
                        "Siri finds your Mac's \(service.name.lowercased()) by name on its own. Use \(service.shortcutsOnly.count == 1 ? "this action" : "these actions") in your shortcuts."
                    )
                }
            }
        }
        .navigationTitle(service.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview("Mac Services") {
    NavigationStack { MacServicesView() }
}

#Preview("Notes") {
    NavigationStack { MacServiceView(service: MacService.all.first { $0.id == "notes" }!) }
}
