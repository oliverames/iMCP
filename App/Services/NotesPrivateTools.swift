import Foundation
import JSONSchema
import MCP
import OrderedCollections

/// The private Notes tools, built on Apple's unsupported NotesShared framework.
/// They are off until "Private Notes features" is turned on in iMCP Settings, and the ones that
/// change a note also need "Allow tools that make changes".
/// While "Allow tools that make changes" is off, a tool that both reads and changes is offered as a read-only tool
/// that has only its reading actions (`NotesPrivate.readActions`).
/// Note ids are the ones the other Notes tools return (`x-coredata://…/ICNote/pN`).
enum NotesPrivateTools {
    private static let idHelp =
        "Note id from notes_get, notes_list_recent, notes_fetch, or notes_create (x-coredata://…/ICNote/pN), or the note's UUID"

    private static let hashHelp: JSONSchema =
        .string(
            description:
                "The contentHash that notes_get returned for the note. The change is refused if the note changed since. Checking it reads the note through the Notes app"
        )

    /// `UserDefaults` is thread safe, so a tool's closure may keep the one it was made with.
    private struct Settings: @unchecked Sendable {
        let defaults: UserDefaults
    }

    private static func make(
        name: String,
        title: String,
        description: String,
        properties: OrderedDictionary<String, JSONSchema>,
        required: [String] = [],
        readOnly: Bool = false,
        destructive: Bool = false,
        defaults: UserDefaults = .standard
    ) -> Tool {
        var description = description
        var properties = properties
        let reads = NotesPrivate.readActions[name]
        // Whether this definition offers only the reading actions of a tool that can also change things.
        let readsOnly = reads != nil && !NotesWriteTools.writesEnabled(in: defaults)
        if readsOnly, let reads {
            properties["action"] = actions(reads)
            description +=
                " \"Allow tools that make changes\" is off, so only \(reads.joined(separator: " and ")) can be used now."
        }
        let settings = Settings(defaults: defaults)
        return Tool(
            name: name,
            description: description,
            inputSchema: .object(
                properties: properties,
                required: required,
                additionalProperties: false
            ),
            annotations: .init(
                title: title,
                readOnlyHint: readOnly || readsOnly,
                destructiveHint: destructive && !readsOnly,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments in
            let plain = try NotesPrivateArguments.plain(arguments)
            // The write gate let this definition through as a reader,
            // so it changes nothing, whatever the setting says by now.
            if readsOnly, NotesPrivate.isWrite(tool: name, arguments: plain) {
                throw WritesDisabledError(tool: name)
            }
            let result = try await NotesPrivate.run(tool: name, arguments: plain, defaults: settings.defaults)
            return try NotesPrivateArguments.value(result)
        }
    }

    private static func actions(_ names: [String]) -> JSONSchema {
        .string(description: "What to do", enum: names.map { .string($0) })
    }

    /// The tools, for the Notes service to append to its own.
    static var tools: [Tool] {
        all(defaults: .standard)
    }

    /// The tools as `defaults` has them. "Allow tools that make changes" decides what the mixed tools offer.
    static func all(defaults: UserDefaults) -> [Tool] {
        [
            structure(defaults: defaults), tags(defaults: defaults), pin(defaults: defaults),
            checklist(defaults: defaults), table(defaults: defaults), link(defaults: defaults),
            appendRich(defaults: defaults), createMarkdown(defaults: defaults),
        ]
    }

    static func structure(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_structure",
            title: "Read Note Structure",
            description:
                "Read a note's native structure from Notes itself: pinned state, native tags, checklist items with their done state, tables with their cells, links to other notes, and (with blocks) every paragraph with its style (title, heading, subheading, body, monospaced, bulleted, dashed, numbered, checklist). Also returns the note's notes:// link. Password protected notes are refused. Requires Private Notes features.",
            properties: [
                "id": .string(description: idHelp),
                "blocks": .boolean(description: "Also return every paragraph as a typed block", default: false),
            ],
            required: ["id"],
            readOnly: true,
            defaults: defaults
        )
    }

    static func tags(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_native_tags",
            title: "Native Note Tags",
            description:
                "Read or change a note's real native tags (the tag chips Notes keeps, not plain #text). Actions: list (the tags of one note with id, the tags used in a folder with folder, or the account-wide inventory with neither), add, remove (only that note's tags; tag definitions stay), and replace (ids or id, old, new: adds the new tag, reads it back, then removes the old one). Tags are single words with or without a leading #. Pass expectedContentHash (or expectedContentHashes for replace on several notes) to refuse a change to a note that changed since it was read. Changes are verified by reading the tags back. Changes need Allow tools that make changes.",
            properties: [
                "action": actions(["list", "add", "remove", "replace"]),
                "id": .string(description: idHelp),
                "ids": .array(description: "Notes to change, for replace (up to 100)", items: .string()),
                "folder": .string(description: "Folder, written as Parent/Child, for list"),
                "account": .string(description: "Account name, to choose among folders with the same name"),
                "tags": .array(description: "Tag names for add and remove", items: .string()),
                "old": .string(description: "Tag to remove, for replace"),
                "new": .string(description: "Tag to add, for replace"),
                "expectedContentHash": hashHelp,
                "expectedContentHashes": .object(
                    description:
                        "For replace on several notes: each note's contentHash from notes_get, keyed by its id as given in ids. Covers every note; the whole call is refused if one changed",
                    additionalProperties: .schema(.string())
                ),
            ],
            required: ["action"],
            defaults: defaults
        )
    }

    static func pin(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_pin",
            title: "Pin or Unpin Note",
            description:
                "Pin a note to the top of its list or unpin it, without touching its text. Pass expected_pinned to refuse the change if the note is not in the state you last saw. Verified by reading the state back. Needs Allow tools that make changes.",
            properties: [
                "id": .string(description: idHelp),
                "pinned": .boolean(description: "true to pin, false to unpin"),
                "expected_pinned": .boolean(
                    description: "The pinned state you last read; the call is refused if it differs"
                ),
            ],
            required: ["id", "pinned"],
            defaults: defaults
        )
    }

    static func checklist(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_checklist",
            title: "Note Checklist",
            description:
                "Work with a note's real checklist items (the tappable circles in Notes). Actions: get (every item with its done state), add (append 1 to 20 one-line items at the end; existing text and styles are untouched), and set (mark one item done or not done, chosen by index from 0 or by its exact text). Pass expectedContentHash to add or set to refuse the change if the note changed since it was read. Verified by reading the checklist back. add and set need Allow tools that make changes.",
            properties: [
                "action": actions(["get", "add", "set"]),
                "id": .string(description: idHelp),
                "items": .array(description: "One-line item texts, for add", items: .string()),
                "done": .boolean(
                    description: "For add, whether the new items start done (default false). For set, the state to set"
                ),
                "index": .integer(
                    description: "Checklist item number counted from 0, as get returns it, for set"
                ),
                "text": .string(description: "Exact item text, for set, when index is not used"),
                "expectedContentHash": hashHelp,
            ],
            required: ["action", "id"],
            defaults: defaults
        )
    }

    static func table(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_table",
            title: "Note Table",
            description:
                "Work with a note's native tables. Actions: get (every table with its cells) and create (append a native table from rectangular rows of one-line strings, 1 to 1000 rows of 1 to 100 cells). Pass expectedContentHash to create to refuse the change if the note changed since it was read. Verified by reading every cell back. create needs Allow tools that make changes.",
            properties: [
                "action": actions(["get", "create"]),
                "id": .string(description: idHelp),
                "rows": .array(
                    description: "Cell text, row by row; every row the same length; no tabs or line breaks",
                    items: .array(items: .string())
                ),
                "expectedContentHash": hashHelp,
            ],
            required: ["action", "id"],
            defaults: defaults
        )
    }

    static func link(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_link",
            title: "Note Links",
            description:
                "Links between notes. Actions: get (the note's real notes://showNote link, which opens it in Notes on Mac and iPhone), list (the links to other notes inside a note), and insert (append a native link chip to another note at the end of the note; label sets the visible text). Pass expectedContentHash to insert to refuse the change if the note (not the target) changed since it was read. insert is verified by reading the link target back and needs Allow tools that make changes.",
            properties: [
                "action": actions(["get", "list", "insert"]),
                "id": .string(description: idHelp),
                "target": .string(description: "The note to link to, for insert. Same forms as id"),
                "label": .string(description: "Visible text of the link, for insert (default: the target's title)"),
                "expectedContentHash": hashHelp,
            ],
            required: ["action", "id"],
            defaults: defaults
        )
    }

    static func appendRich(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_append_rich",
            title: "Append to Note Without Rewriting It",
            description:
                "Append text to the end of a note through Notes' own editor, so existing checklists, tags, tables, links, and attachments are kept (notes_append rewrites the whole body). format markdown uses Notes' native Markdown importer: headings, lists, checklists, bold and italic. It is refused unless expectedContentHash is the contentHash of the note's current text. Verified by reading back that the old text is intact and the new text is present. Needs Allow tools that make changes.",
            properties: [
                "id": .string(description: idHelp),
                "content": .string(description: "The text to append"),
                "format": .string(
                    description: "plaintext (default) or markdown",
                    default: .string("plaintext"),
                    enum: [.string("plaintext"), .string("markdown")]
                ),
                "expectedContentHash": hashHelp,
            ],
            required: ["id", "content", "expectedContentHash"],
            defaults: defaults
        )
    }

    static func createMarkdown(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_create_markdown",
            title: "Create Note From Markdown",
            description:
                "Create a note from Markdown with Notes' own native importer: # becomes the note's title and headings, - [ ] becomes a real checklist, bold and italic are kept. title adds a first heading when the Markdown has none. The note goes in the given folder (Parent/Child) or the account's default folder. Verified by reading the new note back. Needs Allow tools that make changes.",
            properties: [
                "markdown": .string(description: "The note's Markdown"),
                "title": .string(
                    description: "Title, used as a first heading when the Markdown does not start with one"
                ),
                "folder": .string(description: "Folder, written as Parent/Child. Leave out for the default folder"),
                "account": .string(
                    description:
                        "Account name, to choose among folders with the same name or the account for the default folder"
                ),
            ],
            required: ["markdown"],
            defaults: defaults
        )
    }
}

/// MCP arguments as plain JSON values, which is what the pure layer validates.
enum NotesPrivateArguments {
    static func plain(_ arguments: [String: Value]) throws -> [String: Any] {
        let data = try JSONEncoder().encode(arguments)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    /// A result as an MCP value.
    static func value(_ object: [String: Any]) throws -> Value {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(Value.self, from: data)
    }
}
