import Foundation
import MCP

/// The note that a result card draws, which only the view gets: the model already has the note as text.
enum NoteCard {
    /// A note as the card draws it. The title is shown above the body, so the body doesn't repeat it.
    struct Page: Equatable, Sendable {
        var title: String
        var markdown: String
        var folder: String?
        var account: String?
    }

    /// The most Markdown a card is given; the view draws no more than this either.
    static let maximumMarkdown = 40_000

    /// Draws `page` on the card of the running call.
    static func show(_ page: Page, status: String? = nil) {
        guard let viewData = ToolCallContext.viewData else { return }
        viewData.set("note", value(page, status: status))
    }

    /// Draws a note from the HTML that Notes reports or was given.
    static func show(title: String, html: String, folder: String?, account: String?, status: String? = nil) {
        show(page(title: title, html: html, folder: folder, account: account), status: status)
    }

    static func page(title: String, html: String, folder: String?, account: String?) -> Page {
        Page(
            title: title,
            markdown: withoutTitleLine(NotesHTMLToMarkdown.markdown(fromHTML: html), title: title),
            folder: folder,
            account: account
        )
    }

    static func value(_ page: Page, status: String?) -> Value {
        var note: [String: Value] = [
            "title": .string(page.title),
            "markdown": .string(String(page.markdown.prefix(maximumMarkdown))),
        ]
        if let folder = page.folder, !folder.isEmpty { note["folder"] = .string(folder) }
        if let account = page.account, !account.isEmpty { note["account"] = .string(account) }
        if let status { note["status"] = .string(status) }
        return .object(note)
    }

    /// `markdown` without a first line that only repeats `title`, as a heading of any level, bold, or plain text.
    static func withoutTitleLine(_ markdown: String, title: String) -> String {
        var lines = markdown.components(separatedBy: "\n")
        guard let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return markdown
        }
        let bare = lines[first].trimmingCharacters(in: CharacterSet(charactersIn: "#*_ \t"))
        guard bare == title.trimmingCharacters(in: .whitespaces) else { return markdown }
        lines.removeSubrange(...first)
        return lines.joined(separator: "\n")
    }

    /// A note made from `markdown`: its first heading, of any level, is the title; `title` is used without one.
    static func page(markdown: String, title: String?, folder: String?, account: String?) -> Page {
        var lines = markdown.components(separatedBy: "\n")
        var noteTitle = title ?? ""
        if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
            let heading = lines[first].range(of: #"^#{1,6}\s+"#, options: .regularExpression)
        {
            noteTitle = String(lines[first][heading.upperBound...]).trimmingCharacters(in: .whitespaces)
            lines.removeSubrange(...first)
        }
        return Page(
            title: noteTitle.isEmpty ? "New Note" : noteTitle,
            markdown: lines.joined(separator: "\n"),
            // A folder path names its last folder, as Notes shows it.
            folder: folder?.split(separator: "/").last.map(String.init),
            account: account
        )
    }

    /// iMCP's own tools that read or change one note by its `id`. Their card draws the note as it is after the call.
    /// Tools that move or trash a note, or touch several, are left out.
    static let readBackTools: Set<String> = [
        "notes_update", "notes_append", "notes_add_attachment",
        "notes_append_rich", "notes_edit", "notes_checklist", "notes_table", "notes_native_tags", "notes_pin",
        "notes_link",
    ]

    /// The tools that change a note through Notes' own code, which saves to the database at once.
    /// Their card reads the note from the database, which keeps checklist state; the others read it through scripting.
    static let databaseTools: Set<String> = [
        "notes_append_rich", "notes_edit", "notes_checklist", "notes_table", "notes_native_tags", "notes_pin",
        "notes_link",
    ]

    /// Reads the note `id` for a card, from the database or through scripting. Nil when it can't be read.
    typealias Reader = @Sendable (_ id: String, _ fromDatabase: Bool) async -> Page?

    /// `tool`, made to draw its note on its card after it runs.
    static func readingBack(_ tool: Tool, read: @escaping Reader) -> Tool {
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
            let changed = changes(tool, arguments: arguments)
            // With cards for changes only, a read action comes back as text.
            if !changed, UserDefaults.standard.bool(forKey: AppWidget.changesOnlyKey) {
                ToolCallContext.viewData?.set(AppWidget.hideCardKey, .bool(true))
                return result
            }
            // Best effort: the call already did its work.
            if ToolCallContext.viewData != nil, AppWidget.showsCard(for: tool),
                arguments["dryRun"]?.boolValue != true,
                let id = arguments["id"]?.stringValue,
                let page = await read(id, databaseTools.contains(tool.name))
            {
                show(page, status: changed ? "Note updated" : nil)
            }
            return result
        }
    }

    /// Whether this call of `tool` changed the note, rather than reading it through one of its read actions.
    static func changes(_ tool: Tool, arguments: [String: Value]) -> Bool {
        guard tool.annotations.readOnlyHint != true else { return false }
        let plain = (try? NotesPrivateArguments.plain(arguments)) ?? [:]
        return NotesPrivate.isWrite(tool: tool.name, arguments: plain)
    }
}
