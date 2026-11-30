import AppKit
import EventKit
import ServiceManagement
import SwiftUI

/// The Settings pane for one service:
/// whether the service is on, and which of its tools clients can use.
struct ServiceSettingsView: View {
    @ObservedObject var serverController: ServerController
    let config: ServiceConfig

    var body: some View {
        let isOn = config.binding.wrappedValue

        Form {
            Section {
                HStack(spacing: 12) {
                    ServiceIcon(config: config, isOn: isOn, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(config.name)
                            .font(.headline)
                        Text(config.summary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    // A regular switch for the service and mini switches for its tools
                    // show which setting the others depend on.
                    Toggle(config.name, isOn: serviceBinding)
                        .toggleStyle(.switch)
                        .controlSize(.regular)
                        .labelsHidden()
                }
            }

            if config.service is HomeService {
                HomeHelperSection(isHomeOn: isOn)
            }

            if let engine = HelperEngine(service: config.service),
                EngineCatalog.shared.isBundled(engine.rawValue)
            {
                HelperAccessSection(
                    serverController: serverController,
                    engine: engine,
                    isOn: isOn,
                    toolCount: EngineCatalog.shared.tools(for: engine.rawValue).count
                )
            }

            if config.service is FilesService {
                FilesFoldersSection()
                    .disabled(!isOn)
            }

            if config.service is CalendarService {
                CalendarSelectionSection(isCalendarOn: isOn)
            }

            if config.service.hasWriteTools {
                WritesSection(serverController: serverController, service: config.service, name: config.name)
                    .disabled(!isOn)
            }

            if config.service is NotesService {
                PrivateNotesSection()
                    .disabled(!isOn)
            }

            if config.service is RemindersService {
                PrivateRemindersSection()
            }

            Section {
                ForEach(config.service.tools, id: \.name) { tool in
                    Toggle(isOn: toolBinding(tool.name)) {
                        HStack(spacing: 6) {
                            if let title = tool.annotations.title {
                                Text(title)
                            } else {
                                // Without a title, show the name that clients call the tool by.
                                Text(tool.name)
                                    .monospaced()
                            }
                            if tool.isWrite, !config.service.areWritesEnabled() {
                                Text("Writes off")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if tool.annotations.readOnlyHint == true {
                                Text("Read-only")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(firstSentence(of: tool.description))
                    }
                    .controlSize(.mini)
                    .help(tool.description)
                    // While the service is off, its tools keep their own settings,
                    // but a disabled switch alone still looks on, so dim the whole row.
                    .disabled(!isOn)
                    .opacity(isOn ? 1 : 0.5)
                }
            } header: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tools")
                    if !isOn {
                        Text("Clients can't use these tools while \(config.name) is off.")
                            .font(.subheadline)
                            .fontWeight(.regular)
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Clients can't see or call the tools that you turn off.")
            }
            .animation(.default, value: isOn)
        }
        .formStyle(.grouped)
        .navigationTitle(config.name)
    }

    // Delegate to ServerController so toggling activates the service (permission
    // prompt, revert on failure) and pushes updated bindings to connected clients.
    private var serviceBinding: Binding<Bool> {
        Binding(
            get: { config.binding.wrappedValue },
            set: { serverController.setService(config, enabled: $0) }
        )
    }

    private func toolBinding(_ name: String) -> Binding<Bool> {
        Binding(
            get: { serverController.isToolEnabled(name) },
            set: { serverController.setTool(name, enabled: $0) }
        )
    }

    /// The sentence that says what a tool does.
    /// The rest of a tool's description tells clients how to call it,
    /// so Settings shows it only in the tool's help tag.
    private func firstSentence(of description: String) -> String {
        var sentence = description
        description.enumerateSubstrings(in: description.startIndex..., options: .bySentences) { substring, _, _, stop in
            if let substring {
                sentence = substring.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            stop = true
        }
        return sentence
    }
}

/// The switch for the Reminders tools that use Apple's private ReminderKit framework:
/// tags, rich links, sections, subtasks, flags, list icons, groups, smart lists, and templates.
private struct PrivateRemindersSection: View {
    @AppStorage(RemindersPrivate.settingKey) private var isEnabled = false

    var body: some View {
        Section {
            Toggle("Private Reminders features", isOn: $isEnabled)
        } footer: {
            Text(
                "Lets clients change tags, rich links, sections, subtasks, flags, list icons, groups, smart lists, and templates. These use Apple's unsupported ReminderKit framework, which can change in any macOS update. Changes are saved through Reminders, never by editing its database. Off by default."
            )
        }
    }
}

/// A service's symbol on a circle,
/// in the service's color while the service is on and in gray while it's off,
/// as in the menu.
struct ServiceIcon: View {
    let config: ServiceConfig
    let isOn: Bool
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: config.iconName)
            .resizable()
            .scaledToFit()
            .foregroundStyle(.white)
            .padding(size * 0.2)
            .frame(width: size, height: size)
            .background(isOn ? config.color : .gray, in: Circle())
            .animation(.default, value: isOn)
            .accessibilityHidden(true)
    }
}

/// The "Allow writes" switch of a service that has tools that change things.
///
/// Services that had write tools before this setting existed start on, so an update changes nothing for them.
/// The others start off, until the person turns the switch on.
private struct WritesSection: View {
    @ObservedObject var serverController: ServerController
    let service: any Service
    let name: String
    @AppStorage private var isWriteEnabled: Bool
    @AppStorage(MusicPlaylistWrites.settingKey) private var isPlaylistWriteEnabled = false

    init(serverController: ServerController, service: any Service, name: String) {
        self.serverController = serverController
        self.service = service
        self.name = name
        _isWriteEnabled = AppStorage(
            wrappedValue: service.writesEnabledByDefault,
            ServiceWrites.settingKey(forService: service.serviceID)
        )
    }

    var body: some View {
        Section {
            Toggle("Allow writes", isOn: $isWriteEnabled)
                .onChange(of: isWriteEnabled) {
                    // Redraw the tool list's "Writes off" labels, and tell clients to list the tools again.
                    serverController.objectWillChange.send()
                    serverController.toolListChanged()
                }
            if service is MusicService {
                Toggle("Allow playlist changes", isOn: $isPlaylistWriteEnabled)
                    .disabled(!isWriteEnabled)
            }
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text =
            "Lets clients create, change, and delete things in \(name). Tools that only read are always available."
        if service is NotesService {
            text +=
                " In Notes they can create, edit, move, and delete notes and folders. Deleted notes go to Recently Deleted. An edit replaces a note's text and is refused if the note changed since the client read it. The first time, macOS asks whether iMCP may control Notes."
        }
        if service is MusicService {
            text +=
                " Playlist tools also need \"Allow playlist changes\", which is off until you turn it on. They can create playlists and add or remove tracks, and never delete a playlist."
        }
        return text
    }
}

/// The switch for the Notes tools that use Apple's private NotesShared framework:
/// native tags, checklists, tables, pinning, note links, rich append, and Markdown notes.
private struct PrivateNotesSection: View {
    @AppStorage(NotesPrivate.settingKey) private var isEnabled = false

    var body: some View {
        Section {
            Toggle("Private Notes features", isOn: $isEnabled)
        } footer: {
            Text(
                "Lets clients read and change native tags, checklists, tables, pins, links between notes, and Markdown notes. These use Apple's unsupported NotesShared framework, which can change in any macOS update, and need the Notes folder access above. Changes also need \"Allow writes\". Saved through Notes' own code, never by editing its database. Off by default."
            )
        }
    }
}

/// The folders that the Files service shares.
private struct FilesFoldersSection: View {
    @State private var folders: [(id: UUID, status: FilesRootStatus)] = []
    @State private var errorMessage: String?

    var body: some View {
        Section {
            if folders.isEmpty {
                Text("No folders are shared. Clients can't see any files until you add one.")
                    .foregroundStyle(.secondary)
            }
            ForEach(folders, id: \.id) { folder in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.status.name)
                        Text(folder.status.path ?? "Can't be opened")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if folder.status.state == .needsReAdd {
                            Text("Remove this folder and add it again.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    Button("Remove", role: .destructive) {
                        FilesRootStore.shared.remove(folder.id)
                        reload()
                    }
                }
            }
            Button("Add Folder…", action: addFolder)
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Shared Folders")
        } footer: {
            Text(
                "Clients can read and search these folders and everything inside them, and nothing else. Remove a folder to stop sharing it. iMCP never opens a Photos library."
            )
        }
        .task { reload() }
    }

    private func reload() {
        folders = FilesRootStore.shared.summaries()
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Share Folder"
        panel.message = "Choose a folder to share with the apps that use iMCP."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try FilesRootStore.shared.add(url)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        reload()
    }
}

/// Whether iMCP Helper's launch agent is registered, which Home needs.
private struct HomeHelperSection: View {
    var isHomeOn: Bool

    @State private var state = HomeService.shared.state()
    @State private var isWorking = false
    @State private var isConfirmingUnregister = false
    @State private var errorMessage: String?

    var body: some View {
        Section {
            LabeledContent {
                switch state {
                case .notBundled:
                    EmptyView()
                case .notRegistered:
                    Button("Register") { register() }
                        .disabled(isWorking)
                case .needsApproval:
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                case .registered:
                    Button("Unregister…") { isConfirmingUnregister = true }
                        .disabled(isWorking)
                }
            } label: {
                Text("iMCP Helper")
                Text(description)
            }
            // An approval given in Login Items shows when the person comes back.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                let current = HomeService.shared.state()
                if current != state {
                    state = current
                    errorMessage = nil
                }
            }

            if state == .registered {
                HomeKitStatusRow(isHomeOn: isHomeOn)
            }
        } footer: {
            // Once the helper is registered, the HomeKit row says what's wrong.
            if let errorMessage, state != .registered {
                Text(errorMessage)
                    .foregroundStyle(.red)
            } else if state == .notBundled {
                Text("This build of iMCP doesn't include iMCP Helper, which Home needs to reach HomeKit.")
            }
        }
        .confirmationDialog("Unregister iMCP Helper?", isPresented: $isConfirmingUnregister) {
            Button("Unregister", role: .destructive) {
                Task {
                    isWorking = true
                    defer { isWorking = false }
                    do {
                        try await HomeService.shared.unregister()
                        errorMessage = nil
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                    state = HomeService.shared.state()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("iMCP Helper stops, and Home tools stop working until you register it again or turn Home on.")
        }
        // Turning Home on registers the helper, and turns Home off again if that fails.
        .task(id: isHomeOn) {
            state = HomeService.shared.state()
            errorMessage = await HomeService.shared.lastFailure
        }
    }

    private var description: String {
        switch state {
        case .notBundled: "Not included in this build"
        case .notRegistered: "Not registered"
        case .needsApproval: "Waiting for your approval in Login Items"
        case .registered: "Registered. macOS starts it when iMCP needs HomeKit."
        }
    }

    private func register() {
        Task {
            isWorking = true
            defer { isWorking = false }
            do {
                try await HomeService.shared.register()
                errorMessage = nil
                if isHomeOn { try await HomeService.shared.activate() }
            } catch {
                errorMessage = error.localizedDescription
            }
            state = HomeService.shared.state()
        }
    }
}

/// Which calendars clients can see, grouped by account.
private struct CalendarSelectionSection: View {
    var isCalendarOn: Bool

    private let store = CalendarService.shared.calendarSelectionStore

    @State private var selection = CalendarSelection()
    @State private var accounts: [(source: String, calendars: [EKCalendar])] = []

    var body: some View {
        Group {
            Section {
                Toggle("Show new calendars automatically", isOn: showsNewCalendars)
            } footer: {
                Text("Clients can only see and change events in the calendars that you choose.")
            }

            ForEach(accounts, id: \.source) { account in
                Section(account.source) {
                    ForEach(account.calendars, id: \.calendarIdentifier) { calendar in
                        Toggle(calendar.title, isOn: binding(for: calendar))
                    }
                }
            }
        }
        .disabled(!isCalendarOn)
        .opacity(isCalendarOn ? 1 : 0.5)
        .task(id: isCalendarOn) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
            reload()
        }
    }

    private var showsNewCalendars: Binding<Bool> {
        Binding(
            get: { selection.showsNewCalendars },
            set: { newValue in
                selection.setShowsNewCalendars(
                    newValue,
                    existing: accounts.flatMap(\.calendars).map(\.calendarIdentifier)
                )
                store.selection = selection
            }
        )
    }

    private func binding(for calendar: EKCalendar) -> Binding<Bool> {
        Binding(
            get: { selection.isSelected(calendar.calendarIdentifier) },
            set: { newValue in
                selection.setSelected(newValue, for: calendar.calendarIdentifier)
                store.selection = selection
            }
        )
    }

    private func reload() {
        selection = store.selection
        accounts = CalendarService.shared.calendarsBySource()
    }
}
