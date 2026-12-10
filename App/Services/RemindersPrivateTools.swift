import Foundation
import JSONSchema
import MCP
import OrderedCollections

/// The private Reminders tools, built on Apple's unsupported ReminderKit framework.
/// They work while "Private Reminders features" is on in iMCP Settings, which it is unless the person turns it off.
/// While "Allow tools that make changes" is off, a tool that both reads and changes is offered as a read-only tool
/// that has only its reading actions (`RemindersPrivate.readActions`).
/// Identifiers are the ones the other Reminders tools return (`calendarItemIdentifier`
/// and `calendarIdentifier`), which are the same UUIDs ReminderKit uses.
enum RemindersPrivateTools {
    private static let idHelp =
        "Reminder identifier from reminders_fetch, reminders_get, or reminders_create, or its deepLink"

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
        let reads = RemindersPrivate.readActions[name]
        // Whether this definition offers only the reading actions of a tool that can also change things.
        let readsOnly = reads != nil && !RemindersPrivate.writesEnabled(in: defaults)
        if readsOnly, let reads {
            properties["action"] = actions(reads)
            description +=
                " \"Allow tools that make changes\" is off, so only \(reads.joined(separator: " and ")) can be used now."
        }
        if !(readOnly || readsOnly), properties["operation_id"] == nil {
            properties["operation_id"] = .string(
                description:
                    "A unique ID for this write (12 to 128 letters, digits, hyphens, or underscores). Repeating the same call returns the first result instead of changing Reminders again."
            )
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
            let plain = try plainArguments(arguments)
            // The write gate let this definition through as a reader,
            // so it changes nothing, whatever the setting says by now.
            if readsOnly, RemindersPrivate.isWrite(tool: name, arguments: plain) {
                throw WritesDisabledError(tool: name)
            }
            let result = try await RemindersPrivate.run(tool: name, arguments: plain, defaults: settings.defaults)
            return try Value(jsonObject: result)
        }
    }

    /// MCP arguments as plain JSON values, which is what the pure layer validates.
    static func plainArguments(_ arguments: [String: Value]) throws -> [String: Any] {
        let data = try JSONEncoder().encode(arguments)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private static func actions(_ names: [String]) -> JSONSchema {
        .string(description: "What to do", enum: names.map { .string($0) })
    }

    static var tags: Tool { tagsTool(defaults: .standard) }

    static func tagsTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_tags",
            title: "Reminder Tags",
            description:
                "Read or change a reminder's real synced tags (not hashtags in the title). Actions: add (keeps existing tags), set (replaces the tag set), remove, clear, and list (the tags in use, with counts, in one list, or across every shared list when no list is given). Tags are single words, with or without a leading #. Verified by reading the tags back.",
            properties: [
                "action": actions(["list", "add", "set", "remove", "clear"]),
                "id": .string(description: idHelp),
                "tags": .array(description: "Tag names for add, set, and remove", items: .string()),
                "list": .string(description: "List name, for action list"),
                "list_id": .string(description: "List identifier, for action list"),
            ],
            required: ["action"],
            defaults: defaults
        )
    }

    static var addLink: Tool {
        make(
            name: "reminders_add_link",
            title: "Add Reminder Rich Link",
            description:
                "Attach a rich link to a reminder: a public http or https page, or an app link such as obsidian://open?vault=Notes&file=Plan. Additive; existing links stay. Local, private, and file-server addresses are refused. Verified by reading the links back.",
            properties: [
                "id": .string(description: idHelp),
                "url": .string(description: "The link", format: .uri),
            ],
            required: ["id", "url"]
        )
    }

    static var flag: Tool {
        make(
            name: "reminders_flag",
            title: "Flag or Mark Urgent",
            description:
                "Flag or unflag a reminder, and turn its urgent state on or off. Pass flagged, urgent, or both. Verified by reading the state back.",
            properties: [
                "id": .string(description: idHelp),
                "flagged": .boolean(description: "Flag (true) or unflag (false)"),
                "urgent": .boolean(description: "Mark urgent (true) or not (false)"),
            ],
            required: ["id"]
        )
    }

    static var getPrivate: Tool {
        make(
            name: "reminders_get_private",
            title: "Get Reminder Private Details",
            description:
                "Read what EventKit cannot: a reminder's tags, rich links, flag, urgent state, section, and parent reminder.",
            properties: ["id": .string(description: idHelp)],
            required: ["id"],
            readOnly: true
        )
    }

    static var sections: Tool { sectionsTool(defaults: .standard) }

    static func sectionsTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_sections",
            title: "Reminder Sections",
            description:
                "Manage a list's sections. Actions: list, create (name), rename (section or section_id, then name), delete (reminders in it move out, they are not deleted), assign (put a reminder, by id, in a section), and unassign (take a reminder, by id, out of the section it is in, which leaves it in its list). Pick a list by list (name) or list_id, and a section by section (name) or section_id; a duplicate name is refused with the ids to choose from. With smart_list or smart_list_id instead of a list, action list shows a custom smart list's sections.",
            properties: [
                "action": actions(["list", "create", "rename", "delete", "assign", "unassign"]),
                "list": .string(description: "List name"),
                "list_id": .string(description: "List identifier"),
                "smart_list": .string(description: "Custom smart list name, for list"),
                "smart_list_id": .string(description: "Custom smart list identifier, for list"),
                "section": .string(description: "Section name"),
                "section_id": .string(description: "Section identifier from action list"),
                "name": .string(description: "New section name, for create and rename"),
                "id": .string(description: "Reminder identifier or deepLink, for assign and unassign"),
            ],
            required: ["action"],
            destructive: true,
            defaults: defaults
        )
    }

    static var subtasks: Tool { subtasksTool(defaults: .standard) }

    static func subtasksTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_subtasks",
            title: "Reminder Subtasks",
            description:
                "Create subtasks and move reminders between levels. Actions: create (parent_id, title), list (parent_id), and move (id, then parent_id to nest it, or top_level true to make it a top-level reminder). The reminder keeps its identifier; nothing is cloned. Reminders allows one level of subtasks and has no subtasks of subtasks, so a parent cannot itself be a subtask, a reminder with subtasks cannot be nested, and a parent must be in the same list.",
            properties: [
                "action": actions(["create", "list", "move"]),
                "id": .string(description: "Reminder to move, by identifier or deepLink"),
                "parent_id": .string(description: "Parent reminder identifier or deepLink"),
                "title": .string(description: "Subtask title, for create"),
                "top_level": .boolean(description: "For move: make it a top-level reminder"),
            ],
            required: ["action"],
            defaults: defaults
        )
    }

    static var listAppearance: Tool {
        make(
            name: "reminders_list_appearance",
            title: "List Icon or Emoji",
            description:
                "Set a list's icon to one of Reminders' own emblem names (for example education3; arbitrary SF Symbol names fall back to the default icon and are refused), or to an emoji. Pass icon or emoji, not both. Verified by reading the badge back.",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(description: "List identifier"),
                "icon": .string(description: "Reminders emblem name such as education3"),
                "emoji": .string(description: "A single emoji such as 🎯"),
            ]
        )
    }

    static var groups: Tool { groupsTool(defaults: .standard) }

    static func groupsTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_groups",
            title: "Reminder List Groups",
            description:
                "Manage list groups, which are folders that hold lists, not reminders. Actions: list (every group with its lists in the order ReminderKit returns them, each with a position; counts true adds the number of active and completed reminders in each list and group), get (one group, always with counts), create (name, optional add_lists of list names), rename (group or group_id, then name), delete (its lists move to the top level first), add_list and remove_list (group plus list or list_id), and move_list (group, the list to move, then position first, last, before, or after, with sibling or sibling_id for before and after). Counts cover top-level reminders only. The order has not been compared with the order Reminders shows.",
            properties: [
                "action": actions(["list", "get", "create", "rename", "delete", "add_list", "remove_list", "move_list"]
                ),
                "name": .string(description: "Group name, for create; new name, for rename"),
                "group": .string(description: "Group name"),
                "group_id": .string(description: "Group identifier"),
                "add_lists": .array(description: "List names to put in a new group", items: .string()),
                "list": .string(description: "List name"),
                "list_id": .string(description: "List identifier"),
                "counts": .boolean(description: "For action list: include reminder counts"),
                "position": .string(
                    description: "For move_list: where the list goes in the group",
                    enum: [.string("first"), .string("last"), .string("before"), .string("after")]
                ),
                "sibling": .string(
                    description: "For move_list before or after: the name of the list to place it beside"
                ),
                "sibling_id": .string(description: "For move_list before or after: that list's identifier"),
            ],
            required: ["action"],
            destructive: true,
            defaults: defaults
        )
    }

    static var smartLists: Tool { smartListsTool(defaults: .standard) }

    static func smartListsTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_smart_lists",
            title: "Custom Smart Lists",
            description:
                "Manage custom smart lists. Actions: list (custom lists with their filters, and built-in ones when Reminders exposes them), get (smart_list or smart_list_id; one list with its filter and sections), create (name, then tags for a list of reminders carrying any of those tags, or filter with a raw payload in Reminders' own smart-list format), edit (smart_list or smart_list_id, then filter: the new filter replaces the old one), and delete (smart_list or smart_list_id). Built-in smart lists are never changed. Needs an iCloud Reminders account. Created and edited lists are read back, including the filter.",
            properties: [
                "action": actions(["list", "get", "create", "edit", "delete"]),
                "name": .string(description: "Name of the new smart list"),
                "tags": .array(description: "Match reminders with any of these tags", items: .string()),
                "filter": .object(description: "Raw smart-list filter payload", properties: [:]),
                "smart_list": .string(description: "Smart list name"),
                "smart_list_id": .string(description: "Smart list identifier"),
            ],
            required: ["action"],
            destructive: true,
            defaults: defaults
        )
    }

    static var templates: Tool { templatesTool(defaults: .standard) }

    static func templatesTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_templates",
            title: "Reminder Templates",
            description:
                "Manage list templates. Actions: list, get (template or template_id; the template and the reminders it stores), create (name, from a list or list_id, include_completed to keep finished reminders), apply (template or template_id; Reminders names the new list), and delete (the template only, never lists made from it). Needs an iCloud Reminders account.",
            properties: [
                "action": actions(["list", "get", "create", "apply", "delete"]),
                "name": .string(description: "Template name, for create"),
                "list": .string(description: "Source list name, for create"),
                "list_id": .string(description: "Source list identifier, for create"),
                "include_completed": .boolean(description: "Keep completed reminders in the template"),
                "template": .string(description: "Template name"),
                "template_id": .string(description: "Template identifier"),
            ],
            required: ["action"],
            destructive: true,
            defaults: defaults
        )
    }

    static var listPin: Tool {
        make(
            name: "reminders_list_pin",
            title: "Pin or Unpin List",
            description:
                "Pin a list, or a custom smart list, to the top of the Reminders sidebar, or unpin it. Pass list or list_id, or smart_list or smart_list_id, and pinned (true by default; false unpins). Built-in smart lists can't be pinned here. A list already in the asked-for state is left alone. Verified by reading the pin back.",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(description: "List identifier"),
                "smart_list": .string(description: "Custom smart list name"),
                "smart_list_id": .string(description: "Custom smart list identifier"),
                "pinned": .boolean(description: "Pin (true, the default) or unpin (false)"),
            ]
        )
    }

    static var sharees: Tool {
        make(
            name: "reminders_sharees",
            title: "List Sharees",
            description:
                "Read who a list is shared with: each person's identifier, name, address, status, and access level, and which one is the list's owner. Pass list or list_id. An unshared list has none. Each id is ReminderKit's identifier for the person, which reminders_list_sharing takes as sharee_id; the Reminders engine reports the same value as objectUUID (its numeric id is a database row).",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(description: "List identifier"),
            ],
            readOnly: true
        )
    }

    static var listSharing: Tool {
        make(
            name: "reminders_list_sharing",
            title: "Invite or Remove People on a List",
            description:
                "Share a list in an iCloud account with someone, or stop sharing it with them. Actions: invite (list or list_id, and address: their email address or phone number; they may see and change the list's reminders) and remove (list or list_id, and sharee_id from reminders_sharees or their address). The person using iMCP+ approves each invite and removal on the Mac, where the list and the person are shown; declining or not answering changes nothing. Only the list's owner can do this, and never for the owner. iMCP+ doesn't send the person a message: the result has the list's shareURL, which they can open to join. Verified by reading the list's share back; the people reminders_sharees lists can take a moment to catch up.",
            properties: [
                "action": actions(["invite", "remove"]),
                "list": .string(description: "List name"),
                "list_id": .string(description: "List identifier"),
                "address": .string(description: "Email address or phone number of the person to invite or remove"),
                "sharee_id": .string(description: "For remove: the person's id from reminders_sharees"),
            ],
            required: ["action"],
            destructive: true
        )
    }

    static var recentlyDeleted: Tool {
        make(
            name: "reminders_recently_deleted",
            title: "Recently Deleted Reminders",
            description:
                "List the reminders in Reminders' Recently Deleted, from the last 30 days, in pages. Each has its id (for reminders_restore), title, completed, parentId for a subtask, the list it came from (listId, listName, and listDeleted when that list is gone too) when ReminderKit still knows it, and lastModified, which for a deleted reminder is usually when it was deleted. A reminder deleted through reminders_delete or another EventKit app often has no list. While some lists aren't shared with iMCP+, reminders from them and ones whose list is unknown are left out, and leftOut says how many. Pass limit (1 to 500, 100 by default) and offset; while hasMore is true, call again with offset set to nextOffset.",
            properties: [
                "limit": .integer(description: "How many to return, 1 to 500 (100 by default)"),
                "offset": .integer(description: "How many to skip, from nextOffset"),
            ],
            readOnly: true
        )
    }

    /// A view of the flagged or urgent reminders. `read` builds the answer from EventKit and ReminderKit,
    /// and refuses while Private Reminders features is off.
    private static func flaggedView(
        name: String,
        title: String,
        description: String,
        read: @escaping @Sendable () async throws -> Value
    ) -> Tool {
        Tool(
            name: name,
            description: description,
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(title: title, readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            guard arguments.isEmpty else {
                throw RemindersInputError(code: "unknown_property", message: "\(name) takes no properties.")
            }
            return try await read()
        }
    }

    static func flagged(_ read: @escaping @Sendable () async throws -> Value) -> Tool {
        flaggedView(
            name: "reminders_flagged",
            title: "Flagged Reminders",
            description:
                "Every incomplete reminder that is flagged, in shared lists, by due date with the undated last. Each is the complete reminder record: tags, links, flag, urgent state, section, parent, subtasks, and every recurrence rule. Needs Private Reminders features.",
            read: read
        )
    }

    static func urgent(_ read: @escaping @Sendable () async throws -> Value) -> Tool {
        flaggedView(
            name: "reminders_urgent",
            title: "Urgent Reminders",
            description:
                "Every incomplete reminder that is marked urgent, in shared lists, by due date with the undated last. Each is the complete reminder record, as reminders_flagged returns. Needs Private Reminders features.",
            read: read
        )
    }

    /// A smart-list view the service builds itself (contents, filter preview), like the flagged view.
    private static func smartView(
        name: String,
        title: String,
        description: String,
        properties: OrderedDictionary<String, JSONSchema>,
        read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        Tool(
            name: name,
            description: description,
            inputSchema: .object(properties: properties, additionalProperties: false),
            annotations: .init(title: title, readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            try await read(arguments)
        }
    }

    static func smartListItems(
        _ read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        smartView(
            name: "reminders_smart_list_items",
            title: "Smart List Contents",
            description:
                "The reminders in a custom smart list: the complete records its filter matches, by due date, in pages (limit and offset, with nextOffset while hasMore). Pass smart_list or smart_list_id. The filter is evaluated over the reminders iMCP+ can see; with Private Reminders features off only EventKit fields are matched and the reply says so in privateNote.",
            properties: [
                "smart_list": .string(description: "Custom smart list name"),
                "smart_list_id": .string(description: "Custom smart list identifier, from reminders_smart_lists"),
                "limit": .integer(description: "How many to return, 1 to 500 (100 by default)"),
                "offset": .integer(description: "How many to skip, from nextOffset"),
            ],
            read: read
        )
    }

    static func smartFilterPreview(
        _ read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        smartView(
            name: "reminders_smart_filter_preview",
            title: "Preview Smart List Filter",
            description:
                "Preview a smart-list filter without saving anything: pass filter in Reminders' own smart-list format, or tags for a tags filter, and get how many visible reminders it matches plus the first few complete records. An invalid filter is refused with the reason. With Private Reminders features off only EventKit fields are matched and the reply says so in privateNote.",
            properties: [
                "filter": .object(description: "Raw smart-list filter payload", properties: [:]),
                "tags": .array(description: "Match reminders with any of these tags", items: .string()),
                "limit": .integer(description: "How many sample records to return, 1 to 100 (20 by default)"),
            ],
            read: read
        )
    }

    static func exportReminders(
        _ read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        smartView(
            name: "reminders_export",
            title: "Export Reminders",
            description:
                "Export reminders as JSON or CSV text in the result (no file is written on the Mac). Pass list or list_id to export one list, or neither for every shared list; completed true also includes completed reminders (default false, subtasks included either way nested under their parent). The reply carries format, content, count, and truncated when the text was cut at the size cap. With Private Reminders features on, exported records also carry tags, links, flag, urgent state, and section.",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(description: "List identifier"),
                "completed": .boolean(description: "Also include completed reminders (default false)"),
                "format": .string(
                    description: "json (default) or csv",
                    enum: [.string("json"), .string("csv")]
                ),
            ],
            read: read
        )
    }

    static func importReminders(
        _ run: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        Tool(
            name: "reminders_import",
            description:
                "Import reminders from an array of reminder objects (the JSON form reminders_export produces, or hand-written objects with the same fields reminders_create takes: title, notes, due, start, priority, recurrence, alarms, url, list, tags, links, flagged, urgent, section, subtasks). With dry_run true everything is validated and nothing is created. Otherwise reminders are created in order; the reply lists created identifiers and per-item failures, and a failed item never stops the rest. Private fields need Private Reminders features. Completed reminders in the file are created incomplete.",
            inputSchema: .object(
                properties: [
                    "reminders": .array(
                        description: "Reminder objects to import, at most 500",
                        items: .object(properties: [:], additionalProperties: true)
                    ),
                    "dry_run": .boolean(description: "Validate only; create nothing (default false)"),
                    "operation_id": .string(
                        description:
                            "A unique ID for this import (12 to 128 letters, digits, hyphens, or underscores). Repeating the same call returns the first result instead of importing again."
                    ),
                ],
                required: ["reminders"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Import Reminders",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: true
            )
        ) { arguments in
            try await run(arguments)
        }
    }

    static func stats(
        _ read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        smartView(
            name: "reminders_stats",
            title: "Reminder Statistics",
            description:
                "Counts over the reminders iMCP+ can see: total, active, completed, overdue, flagged, urgent, lists, and sections. Flagged, urgent, and sections need Private Reminders features; while they are off they count as zero and privateNote says so. Pass list or list_id to count one list only.",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(description: "List identifier"),
            ],
            read: read
        )
    }

    static var move: Tool {
        make(
            name: "reminders_move",
            title: "Move Reminder Order",
            description:
                "Change a reminder's manual order in its list (or in a custom smart list with smart_list or smart_list_id): first, last, before another reminder, or after another one. Pass id and action, plus target_id for before and after. Subtasks move among their siblings the same way. To nest a reminder under a parent or take it back to the top level, use reminders_subtasks. Verified by reading the order back. Needs Private Reminders features.",
            properties: [
                "action": actions(["first", "last", "before", "after"]),
                "id": .string(description: idHelp),
                "target_id": .string(
                    description: "For before and after: the sibling to move next to, or its deepLink"
                ),
                "smart_list": .string(
                    description: "Name of a custom smart list to reorder in, instead of the reminder's list"
                ),
                "smart_list_id": .string(description: "Identifier of a custom smart list, from reminders_smart_lists"),
            ],
            required: ["action", "id"]
        )
    }

    static var assign: Tool {
        make(
            name: "reminders_assign",
            title: "Assign Reminder",
            description:
                "Assign a reminder to a person the list is shared with, or clear its assignment. Actions: set (id, and exactly one of sharee_id from reminders_sharees, address, or name; \"me\" names the list's owner) and clear (id only). Works only on shared lists, where the person must be one of its sharees. Verified by reading the assignment back. The complete record carries the assignment as assignee and originator.",
            properties: [
                "action": actions(["set", "clear"]),
                "id": .string(description: idHelp),
                "sharee_id": .string(description: "For set: the person's id from reminders_sharees"),
                "address": .string(description: "For set: their email address or phone number"),
                "name": .string(
                    description: "For set: their name as reminders_sharees shows it, or me for the list's owner"
                ),
            ],
            required: ["action", "id"]
        )
    }

    static var earlyReminder: Tool {
        make(
            name: "reminders_early_reminder",
            title: "Early Reminder",
            description:
                "Set or clear a reminder's early reminder: the extra alert before its due date (\"15m\", \"1h\", \"2d\", \"1w\", \"1mo\", or clear). The reminder needs a due date. This is separate from its alarms and from the urgent state. Verified by reading it back. The complete record carries it as earlyReminder and earlyReminders.",
            properties: [
                "id": .string(description: idHelp),
                "early_reminder": .string(description: "Like 15m, 1h, 2d, 1w, or 1mo, or clear to remove it"),
            ],
            required: ["id", "early_reminder"]
        )
    }

    static var messagingContact: Tool {
        make(
            name: "reminders_messaging_contact",
            title: "When Messaging a Person",
            description:
                "Set who Reminders suggests when you message someone about this reminder (its When Messaging a Person trigger), or clear it. Actions: set (id, and messaging_contact: up to 10 names, phone numbers, or email addresses; a name is looked up in Contacts and all of its phone numbers and email addresses are used, which needs Contacts access in System Settings > Privacy & Security > Contacts) and clear (id only). Verified by reading it back. The complete record carries it as messagingContact.",
            properties: [
                "action": actions(["set", "clear"]),
                "id": .string(description: idHelp),
                "messaging_contact": .array(
                    description: "Names, phone numbers, or email addresses, up to 10",
                    items: .string(description: "A name, phone number, or email address")
                ),
            ],
            required: ["action", "id"]
        )
    }

    static var attachments: Tool {
        make(
            name: "reminders_attachments",
            title: "Reminder Attachments",
            description:
                "List a reminder's image and file attachments, or read one attachment's bytes. Actions: list (id) shows each attachment's filename, type, and size in pixels when known, in order; get (id, index from list) returns filename, mimeType, and dataBase64, at most 8 MB, when the file is on this Mac. Rich links are not attachments here; reminders_get carries them as links. Needs Private Reminders features.",
            properties: [
                "action": actions(["list", "get"]),
                "id": .string(description: idHelp),
                "index": .integer(description: "For get: the attachment's position from action list"),
            ],
            required: ["action", "id"],
            readOnly: true
        )
    }

    static var attachmentAdd: Tool {
        make(
            name: "reminders_attachment_add",
            title: "Add Image Attachment",
            description:
                "Attach an image to a reminder. Pass id, mimeType (image/png, image/jpeg, image/webp, or image/heic), and data as base64, at most 8 MB decoded. No file path is accepted: the bytes arrive with the call, safe for clients on other devices. Verified by reading the attachments back. Needs Private Reminders features.",
            properties: [
                "id": .string(description: idHelp),
                "mimeType": .string(
                    description: "The image type",
                    enum: [.string("image/png"), .string("image/jpeg"), .string("image/webp"), .string("image/heic")]
                ),
                "data": .string(description: "The image bytes as base64"),
            ],
            required: ["id", "mimeType", "data"]
        )
    }

    static var restore: Tool {
        make(
            name: "reminders_restore",
            title: "Restore Deleted Reminder",
            description:
                "Restore a reminder from Recently Deleted by its id (reminders_recently_deleted lists them). Without list or list_id it goes back to the list it came from, when ReminderKit still knows it; a reminder deleted through EventKit often has no list, and then you name the list to restore into.",
            properties: [
                "id": .string(description: idHelp),
                "list": .string(description: "List name to restore into"),
                "list_id": .string(description: "List identifier to restore into"),
            ],
            required: ["id"]
        )
    }
}

extension Value {
    /// A value decoded from plain JSON objects, arrays, strings, numbers, and booleans.
    init(jsonObject: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: jsonObject)
        self = try JSONDecoder().decode(Value.self, from: data)
    }
}
