import Foundation
import MCP

/// The note that a result card draws, which only the view gets: the model already has the note as text.
enum NoteCard {
    /// Draws the note on the card of the running call, from the HTML that Notes reports or was given.
    static func show(title: String, html: String, folder: String?, account: String?, status: String? = nil) {
        guard let viewData = ToolCallContext.viewData else { return }
        viewData.set("note", value(title: title, html: html, folder: folder, account: account, status: status))
    }

    /// The card's note: its Markdown without a first line that only repeats the title, which the card shows already.
    static func value(title: String, html: String, folder: String?, account: String?, status: String?) -> Value {
        var note: [String: Value] = [
            "title": .string(title),
            "markdown": .string(markdown(fromHTML: html, title: title)),
        ]
        if let folder, !folder.isEmpty { note["folder"] = .string(folder) }
        if let account, !account.isEmpty { note["account"] = .string(account) }
        if let status { note["status"] = .string(status) }
        return .object(note)
    }

    static func markdown(fromHTML html: String, title: String) -> String {
        var lines = NotesHTMLToMarkdown.markdown(fromHTML: html).components(separatedBy: "\n")
        if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            let bare = lines[first].trimmingCharacters(in: CharacterSet(charactersIn: "#*_ \t"))
            if bare == title.trimmingCharacters(in: .whitespaces) { lines.removeSubrange(...first) }
        }
        return lines.joined(separator: "\n")
    }

    /// Draws a note made from `markdown`, whose first heading is its title.
    static func showMarkdown(_ markdown: String, title: String?, folder: String?, account: String?, status: String) {
        guard let viewData = ToolCallContext.viewData else { return }
        var lines = markdown.components(separatedBy: "\n")
        var noteTitle = title ?? ""
        if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
            lines[first].hasPrefix("# ")
        {
            noteTitle = String(lines[first].dropFirst(2)).trimmingCharacters(in: .whitespaces)
            lines.removeSubrange(...first)
        }
        var note: [String: Value] = [
            "title": .string(noteTitle),
            "markdown": .string(lines.joined(separator: "\n")),
            "status": .string(status),
        ]
        // A folder path names its last folder, as Notes shows it.
        if let folder = folder?.split(separator: "/").last { note["folder"] = .string(String(folder)) }
        if let account, !account.isEmpty { note["account"] = .string(account) }
        viewData.set("note", .object(note))
    }

    /// iMCP's own tools that read or change one note, by its `id`. Their card draws the note as it is after the call,
    /// read again through the Notes app. Tools that move, trash or touch several notes are left out.
    static let readBackTools: Set<String> = [
        "notes_update", "notes_append", "notes_append_rich", "notes_edit", "notes_checklist", "notes_table",
        "notes_tags", "notes_pin", "notes_link", "notes_add_attachment",
    ]

    /// `tool`, made to draw its note on its card after it runs.
    static func readingBack(_ tool: Tool, runner: any NotesScriptRunning, mapper: any NotesIDMapping) -> Tool {
        guard readBackTools.contains(tool.name) else { return tool }
        return Tool(
            name: tool.name,
            description: tool.description,
            inputSchema: tool.inputSchema,
            rawInputSchema: tool.rawInputSchema,
            annotations: tool.annotations,
            meta: tool.meta
        ) { arguments in
            let result = try await tool(arguments)
            await showAfter(tool: tool, arguments: arguments, runner: runner, mapper: mapper)
            return result
        }
    }

    /// Reads the note that `arguments` name and draws it. Best effort: the call already did its work.
    private static func showAfter(
        tool: Tool,
        arguments: [String: Value],
        runner: any NotesScriptRunning,
        mapper: any NotesIDMapping
    ) async {
        guard ToolCallContext.viewData != nil, AppWidget.showsCard(for: tool),
            arguments["dryRun"]?.boolValue != true,
            let id = arguments["id"]?.stringValue,
            let reference = try? NotesOrganizeInput.validatedNoteReference(id),
            let resolved = try? await mapper.resolve(reference, kind: .note),
            let note = try? await NotesOrganizeTools.fetchNote(resolved.scriptID, runner: runner),
            !note.isPasswordProtected
        else { return }
        let plain = (try? NotesPrivateArguments.plain(arguments)) ?? [:]
        let changed = tool.annotations.readOnlyHint != true && NotesPrivate.isWrite(tool: tool.name, arguments: plain)
        show(
            title: note.title,
            html: note.bodyHTML,
            folder: note.folder,
            account: note.account,
            status: changed ? "Note updated" : nil
        )
    }
}
