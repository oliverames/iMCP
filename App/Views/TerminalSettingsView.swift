import AppKit
import SwiftUI

/// The person's own command-line tools, in the Terminal service's pane.
struct TerminalToolsSection: View {
    @ObservedObject var serverController: ServerController
    let isOn: Bool

    private let store = TerminalService.shared.store
    private let isHelperBundled = HomeService.shared.state() != .notBundled

    @State private var definitions: [TerminalToolDefinition] = []
    @State private var edited: TerminalToolDefinition?
    @State private var found: [TerminalSuggestion] = []
    @State private var others: [TerminalOtherTool] = []
    @State private var showsOthers = false
    @State private var newPrograms: Set<String> = []
    @State private var lookError: String?
    @State private var isLooking = false

    /// Found programs that don't have a tool yet.
    private var suggestions: [TerminalSuggestion] {
        found.filter { !TerminalDiscovery.isAdded($0, given: definitions) }
    }

    /// Other tools whose generic command isn't added yet.
    private var otherSuggestions: [(tool: TerminalOtherTool, template: TerminalCatalogEntry.Template)] {
        others.compactMap { tool in
            guard !TerminalDiscovery.isAdded(tool, given: definitions), let template = tool.template else { return nil }
            return (tool, template)
        }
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
        .sheet(item: $edited) { definition in
            TerminalToolEditor(
                original: definition,
                isNew: !definitions.contains { $0.id == definition.id },
                others: definitions,
                onSave: save,
                onDelete: delete
            )
        }
    }

    private var toolsSection: some View {
        Section {
            if definitions.isEmpty {
                Text("No tools yet. Add a command-line tool to offer it to AI apps.")
                    .foregroundStyle(.secondary)
            }
            ForEach(definitions) { definition in
                row(definition)
            }
            Button("Add Tool…") { edited = TerminalToolDefinition() }
                .disabled(!isHelperBundled)
        } header: {
            Text("Tools")
        } footer: {
            Text(
                isHelperBundled
                    ? "Each tool runs one program with the arguments that you set, without a shell. Tools run in iMCP Helper, outside iMCP's sandbox."
                    : "This build of iMCP doesn't include iMCP Helper, which runs Terminal tools."
            )
        }
    }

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
                    ForEach(otherSuggestions, id: \.tool.id) { item in
                        otherRow(item.tool, template: item.template)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("Other command-line tools (\(otherSuggestions.count))")
                        if otherSuggestions.contains(where: { newPrograms.contains($0.tool.id) }) {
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
                    ?? "iMCP looked in the usual folders for common command-line tools. Nothing is added until you choose Add, and you can change anything before you save."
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

    private func otherRow(_ tool: TerminalOtherTool, template: TerminalCatalogEntry.Template) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(tool.name)
                    if newPrograms.contains(tool.id) {
                        Text("New").font(.caption2.bold()).foregroundStyle(.tint)
                    }
                }
                Text(
                    ([tool.version, tool.isScript ? "Script" : nil].compactMap { $0 } + [tool.path])
                        .joined(separator: " · ")
                )
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            Spacer()
            // Opens the add sheet with the command filled in. Nothing is saved until the person saves it.
            Button("Add…") { edited = template.definition(programPath: tool.path) }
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
        let readOnly = command.map(definition.isEffectivelyReadOnly) ?? false
        var notes: [String] = []
        if command == nil {
            notes.append("Needs fixing")
        } else if readOnly {
            notes.append("Read-only")
        } else {
            if !TerminalService.shared.areWritesEnabled() { notes.append("Writes off") }
            notes.append(definition.confirmsEachRun ? "Asks first" : "Runs without asking")
        }
        if command != nil, !readOnly, definition.confirmsEachRun, !definition.readOnlyCommands.isEmpty {
            notes.append("Read-only forms run without asking")
        }
        if definition.inheritsPermissions { notes.append("iMCP's permissions") }

        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(definition.toolName)
                    .monospaced()
                Text(definition.command)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !definition.programPath.isEmpty {
                    Text("Runs \(definition.programPath)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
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
        let previous = definitions.first { $0.id == definition.id }
        try store.save(definition)
        // A renamed tool that was off stays off.
        if let previous, previous.name != definition.name, !serverController.isToolEnabled(previous.toolName) {
            serverController.setTool(definition.toolName, enabled: false)
            serverController.setTool(previous.toolName, enabled: true)
        }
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

/// The sheet that adds or changes one Terminal tool.
struct TerminalToolEditor: View {
    let isNew: Bool
    let others: [TerminalToolDefinition]
    let onSave: (TerminalToolDefinition) throws -> Void
    let onDelete: (TerminalToolDefinition) -> Void

    private let original: TerminalToolDefinition

    @Environment(\.dismiss) private var dismiss
    @State private var draft: TerminalToolDefinition
    @State private var saveError: String?
    @State private var saving: Task<Void, Never>?
    @State private var isConfirmingDelete = false

    init(
        original: TerminalToolDefinition,
        isNew: Bool,
        others: [TerminalToolDefinition],
        onSave: @escaping (TerminalToolDefinition) throws -> Void,
        onDelete: @escaping (TerminalToolDefinition) -> Void
    ) {
        self.original = original
        self.isNew = isNew
        self.others = others
        self.onSave = onSave
        self.onDelete = onDelete
        _draft = State(initialValue: original)
    }

    var body: some View {
        let command = try? TerminalCommand(draft.command)
        let problem = problem

        VStack(spacing: 0) {
            Form {
                Section {
                    TextField(
                        "Command",
                        text: $draft.command,
                        prompt: Text("rg [--ignore-case] {pattern} {folder}"),
                        axis: .vertical
                    )
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                } footer: {
                    Text(
                        "A program and its arguments. {name} is filled in by the AI app; use {name:integer} or {name:number} for numbers, and {name...} for any number of arguments. [brackets] make a part optional, and a bracketed option such as [--all] becomes a switch."
                    )
                }

                Section {
                    TextField("Name", text: $draft.name, prompt: Text("search_files"))
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        .onChange(of: draft.name) {
                            draft.name = TerminalToolDefinition.sanitizedName(draft.name)
                        }
                    TextField(
                        "Description",
                        text: $draft.summary,
                        prompt: Text("What it does, and when to use it"),
                        axis: .vertical
                    )
                    .lineLimit(2 ... 5)
                } footer: {
                    if !draft.name.isEmpty { Text("AI apps see this tool as \(draft.toolName).") }
                }

                if let command, !command.parameters.isEmpty {
                    Section("Filled in by the AI app") {
                        ForEach(command.parameters, id: \.name) { parameter in
                            TextField(
                                text: description(of: parameter.name),
                                prompt: Text("Describe it (optional)")
                            ) {
                                Text(parameter.name)
                                    .monospaced()
                                Text(label(for: parameter))
                            }
                        }
                    }
                }

                Section("Permissions") {
                    Toggle(isOn: readOnly(command)) {
                        Text("Only reads")
                        Text(
                            command?.acceptsOptions == true
                                ? "Not available, because {name...} lets the AI app add its own options. Putting -- before it helps only if the program treats -- as the end of options."
                                : "Turn on only if the command can't change anything. Other tools need \"Allow tools that make changes\"."
                        )
                    }
                    .disabled(command?.acceptsOptions == true)

                    if command?.acceptsOptions == true, draft.confirmsEachRun {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Run without asking")
                            TextField(
                                "Run without asking",
                                text: readOnlyCommands,
                                prompt: Text("One command per line, such as git status --short"),
                                axis: .vertical
                            )
                            .labelsHidden()
                            .font(.body.monospaced())
                            .lineLimit(1 ... 8)
                            .autocorrectionDisabled()
                            Text(
                                "Runs whose arguments match one of these commands don't ask. Use the same syntax as the command, and list only commands that can't change anything."
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }

                    if !(command.map(draft.isEffectivelyReadOnly) ?? draft.isReadOnly) {
                        Toggle(isOn: $draft.confirmsEachRun) {
                            Text("Ask before each run")
                            Text(
                                Unattended.isEnabled()
                                    ? "Approve automatically is on in General, so iMCP approves these without asking."
                                    : "Shows the exact arguments, and runs only if you approve."
                            )
                        }
                    }

                    Toggle(isOn: $draft.inheritsPermissions) {
                        Text("Use iMCP's permissions")
                        Text(
                            "Gives this program Full Disk Access and iMCP's other macOS permissions. When off, macOS asks for the program's own access."
                        )
                    }
                }

                Section("Running") {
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
            .formStyle(.grouped)

            Divider()

            HStack {
                if !isNew {
                    Button("Delete…", role: .destructive) { isConfirmingDelete = true }
                }
                // Say what is missing only after the person has started.
                if let message = saveError ?? (draft.command.isEmpty ? nil : problem) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
                Spacer()
                if saving != nil { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil || saving != nil)
            }
            .padding()
        }
        .frame(width: 560, height: 620)
        .onChange(of: draft) { saveError = nil }
        // Cancel and Delete also stop a save that still waits for iMCP Helper.
        .onDisappear { saving?.cancel() }
        .confirmationDialog("Delete \(original.toolName)?", isPresented: $isConfirmingDelete) {
            Button("Delete", role: .destructive) {
                saving?.cancel()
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

    /// What stops the tool from being saved.
    private var problem: String? {
        do {
            _ = try draft.validate(against: others)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func readOnly(_ command: TerminalCommand?) -> Binding<Bool> {
        Binding(
            get: { command.map(draft.isEffectivelyReadOnly) ?? draft.isReadOnly },
            set: { draft.isReadOnly = $0 }
        )
    }

    private var readOnlyCommands: Binding<String> {
        Binding(
            get: { draft.readOnlyCommands.joined(separator: "\n") },
            set: { text in
                draft.readOnlyCommands = text.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
        )
    }

    private func description(of name: String) -> Binding<String> {
        Binding(
            get: { draft.parameterDescriptions[name] ?? "" },
            set: { draft.parameterDescriptions[name] = $0.isEmpty ? nil : $0 }
        )
    }

    private func label(for parameter: TerminalCommand.Parameter) -> String {
        let kind =
            switch parameter.kind {
            case .text: "Text"
            case .integer: "Whole number"
            case .number: "Number"
            case .list: "List of arguments"
            case .flag: "Switch"
            }
        return parameter.isRequired ? "\(kind), required" : "\(kind), optional"
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder that the command starts in."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        draft.workingDirectory = url.path
    }

    /// Saves after iMCP Helper confirms that the program exists and may run.
    private func save() {
        guard let command = try? TerminalCommand(draft.command) else { return }
        let names = Set(command.parameters.map(\.name))
        var edited = draft
        edited.parameterDescriptions = draft.parameterDescriptions.filter { names.contains($0.key) }
        saving = Task { [edited] in
            defer { saving = nil }
            var definition = edited
            do {
                definition.programPath = try await TerminalService.shared.resolve(command.program)
                try Task.checkCancellation()
                try onSave(definition)
                dismiss()
            } catch is CancellationError {
                // The person closed the sheet.
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}

#Preview("Add tool") {
    TerminalToolEditor(
        original: TerminalToolDefinition(
            name: "search_files",
            summary: "Search file contents.",
            command: "rg [--ignore-case] [--max-count {limit:integer}] {pattern} {folder}"
        ),
        isNew: true,
        others: [],
        onSave: { _ in },
        onDelete: { _ in }
    )
}
