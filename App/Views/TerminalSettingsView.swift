import AppKit
import SwiftUI

/// The person's own command-line tools, in the Terminal service's pane.
///
/// Each tool is one program that takes any arguments, which follows Terminal's "Allow tools that make changes".
/// Its read-only commands run without asking when their paths are in folders shared in Files;
/// the person approves every other run.
struct TerminalToolsSection: View {
    @ObservedObject var serverController: ServerController
    let isOn: Bool

    private let store = TerminalService.shared.store
    private let isHelperBundled = HomeService.shared.state() != .notBundled

    @AppStorage private var areWritesEnabled: Bool
    @State private var definitions: [TerminalToolDefinition] = []
    @State private var edited: TerminalToolDefinition?
    @State private var found: [TerminalSuggestion] = []
    @State private var others: [TerminalOtherTool] = []
    @State private var showsOthers = false
    @State private var otherFilter = ""
    @State private var newPrograms: Set<String> = []
    @State private var lookError: String?
    @State private var addError: String?
    @State private var isLooking = false

    init(serverController: ServerController, isOn: Bool) {
        self.serverController = serverController
        self.isOn = isOn
        _areWritesEnabled = AppStorage(
            wrappedValue: TerminalService.shared.writesEnabledByDefault,
            ServiceWrites.settingKey(forService: TerminalService.shared.serviceID)
        )
    }

    /// Found programs that don't have a tool yet.
    private var suggestions: [TerminalSuggestion] {
        found.filter { !TerminalDiscovery.isAdded($0, given: definitions) }
    }

    /// Other programs that don't have a tool yet.
    private var otherSuggestions: [TerminalOtherTool] {
        others.filter { !TerminalDiscovery.isAdded($0, given: definitions) }
    }

    /// The other programs whose name or path contains the filter, all of them when it's empty.
    private var filteredOtherSuggestions: [TerminalOtherTool] {
        TerminalDiscovery.matching(otherSuggestions, filter: otherFilter)
    }

    var body: some View {
        Group {
            toolsSection
            if isHelperBundled, !suggestions.isEmpty || !otherSuggestions.isEmpty || isLooking || lookError != nil {
                foundSection
            }
        }
        .task {
            definitions = store.definitions
            if isHelperBundled { await look() }
        }
        // A tool that a client added.
        .onReceive(serverController.objectWillChange.receive(on: RunLoop.main)) {
            definitions = store.definitions
        }
        .onChange(of: areWritesEnabled) {
            // Tell clients to list the tools again.
            serverController.toolListChanged()
        }
        .sheet(item: $edited) { definition in
            TerminalToolEditor(
                original: definition,
                isNew: !definitions.contains { $0.id == definition.id },
                onSave: save,
                onDelete: delete
            )
        }
    }

    private var toolsSection: some View {
        Section {
            if definitions.isEmpty {
                Text("No tools yet. Add a command-line program to offer it to AI apps.")
                    .foregroundStyle(.secondary)
            }
            ForEach(definitions) { definition in
                row(definition)
            }
            HStack {
                Button("Add Tool…", action: chooseProgram)
                    .disabled(!isHelperBundled)
                if let addError {
                    Text(addError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
        } header: {
            HStack {
                Text("Tools")
                Spacer()
                Text(Self.writesTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Toggle(Self.writesTitle, isOn: $areWritesEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .disabled(!isOn)
            }
        } footer: {
            Text(
                isHelperBundled
                    ? "Each tool runs one program with the arguments the AI app gives, without a shell, in iMCP Pro Helper. Each tool needs \(Self.writesTitle). Read-only commands, such as git log or rg, run without asking when every path they name is in a folder shared in Files. You approve every other run unless Approve automatically is on in General."
                    : "This build of iMCP Pro doesn't include iMCP Pro Helper, which runs Terminal tools."
            )
        }
    }

    /// The setting's name, as other services' panes and the refusal message say it.
    private static let writesTitle = "Allow tools that make changes"

    private var foundSection: some View {
        Section {
            if isLooking, suggestions.isEmpty {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Looking for tools…").foregroundStyle(.secondary)
                }
            }
            ForEach(suggestions) { suggestion in
                suggestionRow(suggestion)
            }
            if !otherSuggestions.isEmpty {
                DisclosureGroup(isExpanded: $showsOthers) {
                    TextField("Filter by name or folder", text: $otherFilter)
                        .textFieldStyle(.roundedBorder)
                    ForEach(filteredOtherSuggestions) { tool in
                        otherRow(tool)
                    }
                    if filteredOtherSuggestions.isEmpty {
                        Text("No tool matches “\(otherFilter)”.").foregroundStyle(.secondary)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("Other command-line tools (\(otherSuggestions.count))")
                        if otherSuggestions.contains(where: { newPrograms.contains($0.id) }) {
                            Text("New").font(.caption2.bold()).foregroundStyle(.tint)
                        }
                    }
                }
            }
            Button("Look Again") { Task { await look(refresh: true) } }
                .disabled(isLooking)
        } header: {
            Text("Found on this Mac")
        } footer: {
            Text(
                lookError
                    ?? "iMCP Pro looked in the usual folders for command-line tools. Nothing is added until you choose Add."
            )
        }
    }

    private func suggestionRow(_ suggestion: TerminalSuggestion) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(suggestion.entry.title)
                    if newPrograms.contains(suggestion.id) {
                        Text("New").font(.caption2.bold()).foregroundStyle(.tint)
                    }
                }
                Text(suggestion.entry.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text([suggestion.version, suggestion.path].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Add…") { edited = suggestion.entry.definition(programPath: suggestion.path) }
        }
    }

    private func otherRow(_ tool: TerminalOtherTool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(tool.name)
                    if newPrograms.contains(tool.id) {
                        Text("New").font(.caption2.bold()).foregroundStyle(.tint)
                    }
                }
                Text(
                    ([tool.isScript ? "Script" : nil].compactMap { $0 } + [tool.path])
                        .joined(separator: " · ")
                )
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            Spacer()
            Button("Add…") { edited = TerminalService.definition(forProgramAt: tool.path) }
        }
    }

    /// Asks for a program, then opens the add sheet for it. Nothing is saved until the person adds it.
    private func chooseProgram() {
        addError = nil
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        // Homebrew's /opt/homebrew/bin entries are links into versioned Cellar folders.
        // Keeping the link means the tool still works after the program is upgraded.
        panel.resolvesAliases = false
        // Programs that people install for themselves often live in hidden folders, such as ~/.local/bin.
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        panel.prompt = "Choose"
        panel.message = "Choose a command-line program, such as one in /opt/homebrew/bin or ~/.local/bin."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let path = try await TerminalService.shared.resolve(url.path)
                if let existing = definitions.first(where: { $0.programKey == path }) {
                    addError = "\(existing.toolName) already runs this program."
                    return
                }
                edited = TerminalService.definition(forProgramAt: path)
            } catch {
                addError = error.localizedDescription
            }
        }
    }

    /// Shows the scan that iMCP made at launch, or makes one. Shared with `terminal_discover`.
    private func look(refresh: Bool = false) async {
        guard !isLooking else { return }
        isLooking = true
        defer { isLooking = false }
        do {
            let result = try await TerminalService.shared.discover(refresh: refresh).scan
            found = result.suggestions
            others = result.others
            newPrograms = result.newPrograms
            lookError = nil
        } catch {
            lookError = error.localizedDescription
        }
    }

    private func row(_ definition: TerminalToolDefinition) -> some View {
        let command = try? TerminalCommand(definition.command)
        var notes: [String] = []
        if let command {
            if definition.isEffectivelyReadOnly(command) {
                notes.append("Only reads")
            } else {
                let count = definition.allReadOnlyCommands(for: command).count
                if count > 0 { notes.append(count == 1 ? "1 read-only command" : "\(count) read-only commands") }
                if !areWritesEnabled { notes.append("Off") }
            }
        } else {
            notes.append("Needs fixing")
        }
        if definition.inheritsPermissions { notes.append("iMCP Pro's permissions") }

        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(definition.toolName)
                    .monospaced()
                Text(definition.programPath.isEmpty ? definition.command : definition.programPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(notes.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(command == nil ? Color.orange : .secondary)
            }
            Spacer()
            Button("Edit…") { edited = definition }
            Toggle(definition.toolName, isOn: enabledBinding(definition.toolName))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .disabled(!isOn)
        }
    }

    private func enabledBinding(_ name: String) -> Binding<Bool> {
        Binding(
            get: { serverController.isToolEnabled(name) },
            set: { serverController.setTool(name, enabled: $0) }
        )
    }

    private func save(_ definition: TerminalToolDefinition) throws {
        try store.save(definition)
        changed()
    }

    private func delete(_ definition: TerminalToolDefinition) {
        store.remove(definition.id)
        serverController.setTool(definition.toolName, enabled: true)
        changed()
    }

    private func changed() {
        definitions = store.definitions
        serverController.objectWillChange.send()
        serverController.toolListChanged()
    }
}

/// The sheet that adds a Terminal tool or changes its advanced settings.
struct TerminalToolEditor: View {
    let isNew: Bool
    let onSave: (TerminalToolDefinition) throws -> Void
    let onDelete: (TerminalToolDefinition) -> Void

    private let original: TerminalToolDefinition

    @Environment(\.dismiss) private var dismiss
    @State private var draft: TerminalToolDefinition
    @State private var saveError: String?
    @State private var isConfirmingDelete = false
    @State private var showsAdvanced = false

    init(
        original: TerminalToolDefinition,
        isNew: Bool,
        onSave: @escaping (TerminalToolDefinition) throws -> Void,
        onDelete: @escaping (TerminalToolDefinition) -> Void
    ) {
        self.original = original
        self.isNew = isNew
        self.onSave = onSave
        self.onDelete = onDelete
        _draft = State(initialValue: original)
    }

    var body: some View {
        let command = try? TerminalCommand(draft.command)
        let forms = command.map(draft.allReadOnlyCommands) ?? []
        let isAnyArguments = command?.acceptsOptions == true

        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Program") {
                        Text(draft.programPath.isEmpty ? (command?.program ?? draft.command) : draft.programPath)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                    if !isAnyArguments {
                        LabeledContent("Command") {
                            Text(draft.command)
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                } footer: {
                    Text(
                        isAnyArguments
                            ? "AI apps see this tool as \(draft.toolName) and can pass it any arguments."
                            : "AI apps see this tool as \(draft.toolName). It was made with an earlier version of iMCP Pro and runs only this command."
                    )
                }

                if !forms.isEmpty {
                    Section {
                        ForEach(forms, id: \.self) { form in
                            Text(form)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    } header: {
                        Text("Always runs")
                    } footer: {
                        Text(
                            "These commands only read, so they run without asking, even while Allow tools that make changes is off. Anything else needs that setting and your approval."
                        )
                    }
                }

                Section {
                    DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                        Toggle(isOn: $draft.inheritsPermissions) {
                            Text("Use iMCP Pro's permissions")
                            Text(
                                "Gives this program Full Disk Access and iMCP Pro's other macOS permissions. When off, macOS asks for the program's own access."
                            )
                        }
                        LabeledContent("Folder") {
                            TextField("Folder", text: $draft.workingDirectory, prompt: Text("Home folder"))
                                .labelsHidden()
                            Button("Choose…", action: chooseFolder)
                        }
                        Picker("Stop after", selection: $draft.timeoutSeconds) {
                            ForEach(timeoutChoices, id: \.self) { seconds in
                                Text(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds])))
                                    .tag(seconds)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if !isNew {
                    Button("Delete…", role: .destructive) { isConfirmingDelete = true }
                }
                if let saveError {
                    Text(saveError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isNew && draft == original)
            }
            .padding()
        }
        .frame(width: 520, height: 480)
        .onChange(of: draft) { saveError = nil }
        .confirmationDialog("Delete \(original.toolName)?", isPresented: $isConfirmingDelete) {
            Button("Delete", role: .destructive) {
                onDelete(original)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("AI apps can no longer use it.")
        }
    }

    /// The common limits, and the tool's own if it differs.
    private var timeoutChoices: [Int] {
        Set([10, 30, 60, 120, 300, 600, original.timeoutSeconds]).sorted()
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder that the program starts in."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        draft.workingDirectory = url.path
    }

    private func save() {
        do {
            try onSave(draft)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

#Preview("Add tool") {
    TerminalToolEditor(
        original: TerminalService.definition(forProgramAt: "/usr/bin/git"),
        isNew: true,
        onSave: { _ in },
        onDelete: { _ in }
    )
}
