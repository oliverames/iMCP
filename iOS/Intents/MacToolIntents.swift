import AppIntents
import Foundation
import MCP

// The Siri tool layer. Every intent is a thin wrapper over one Mac MCP tool call:
// read/search/preview intents return a JSON value with no dialog so Siri can chain
// them; outbound and destructive intents confirm on the device before dispatching,
// and send a confirmation signed with the pairing key, so the Mac runs that one change
// without its own window when the device is allowed to make changes.

private func runMacTool(
    _ name: String,
    _ arguments: [String: Value],
    timeout: Duration = MacToolCallBudget.default
) async throws -> String {
    let value = try await MacMCPClient.callTool(name, arguments, timeout: timeout)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}

/// Runs a Mac tool that changes something, once the person has confirmed it in Siri.
private func runConfirmedMacTool(
    _ name: String,
    _ arguments: [String: Value],
    timeout: Duration = MacToolCallBudget.default
) async throws -> String {
    let value = try await MacMCPClient.callConfirmedTool(name, arguments, timeout: timeout)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}

/// How long a tool call may take. iOS gives a plain background intent about 30 seconds; an intent
/// that runs as a long-running task can take longer, but Siri still waits only about a minute.
enum MacToolCallBudget {
    static let `default` = MacMCPClient.callTimeout
    static let long: Duration = .seconds(45)
    /// Showing the catalog is formatting a list the Mac already answered with.
    static let catalog: Duration = .seconds(12)
}

/// The Mac's tool list in a form Siri can read in one turn: every tool's name grouped by area,
/// or one area's tools with a description and the arguments for each.
enum MacToolCatalog {
    /// The whole list as counts. Siri reads every name out when it has them and runs out of time,
    /// so it gets the total, each area's count, and a few names to mention.
    private struct Catalog: Encodable {
        let count: Int
        let areas: [String: Int]
        let examples: [String]
    }

    /// An area's tools by name. Siri reads a long area out tool by tool and runs out of time,
    /// so a whole area lists names only.
    private struct Area: Encodable {
        let area: String
        let count: Int
        let tools: [String]
    }

    /// A few tools with what Run Mac Tool needs to call them.
    private struct Details: Encodable {
        let area: String
        let count: Int
        let tools: [Detail]
    }

    private struct Detail: Encodable {
        let name: String
        let description: String
        let arguments: [String: String]
    }

    private struct Nothing: Encodable {
        let count = 0
        let areas: [String]
        let note: String
    }

    /// The most tools a request can match and still get each one's description and arguments.
    static let detailLimit = 5

    /// The area a tool belongs to, which its name starts with: `safari_tabs_list` is in `safari`.
    static func area(of tool: String) -> String {
        tool.prefix(while: { $0 != "_" }).lowercased()
    }

    /// Whether a tool name that the Mac doesn't have asks for the tool list itself, such as
    /// list_my_mac_s_tools or mac_tools.
    static func isCatalogRequest(_ name: String) -> Bool {
        let words = Set(name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        guard words.contains("tools") || words.contains("tool") else { return false }
        return !words.isDisjoint(with: ["list", "mac", "my", "available", "all", "get", "show"])
    }

    static func json(_ tools: [MCP.Tool], area filter: String) -> String {
        let wanted = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value: Encodable
        if wanted.isEmpty {
            var groups: [String: Int] = [:]
            for tool in tools { groups[area(of: tool.name), default: 0] += 1 }
            let preferred = ["safari_tabs_list", "notes_fetch", "mail_messages_search", "events_fetch"]
            let names = Set(tools.map(\.name))
            let examples =
                preferred.filter(names.contains) + tools.map(\.name).sorted().filter { !preferred.contains($0) }
            value = Catalog(count: tools.count, areas: groups, examples: Array(examples.prefix(3)))
        } else {
            // An area names its tools, and so does the start of a tool's name, such as `events_fetch`.
            let matched = tools.filter { area(of: $0.name) == wanted || $0.name.lowercased().hasPrefix(wanted) }
            if matched.isEmpty {
                value = Nothing(
                    areas: Set(tools.map { area(of: $0.name) }).sorted(),
                    note: "No tool on the Mac is in \"\(filter)\"."
                )
            } else if matched.count <= detailLimit {
                value = Details(area: wanted, count: matched.count, tools: matched.map(detail))
            } else {
                value = Area(area: wanted, count: matched.count, tools: matched.map(\.name).sorted())
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(value)) ?? Data("{}".utf8), as: UTF8.self)
    }

    private static func detail(_ tool: MCP.Tool) -> Detail {
        Detail(
            name: tool.name,
            description: summary(tool.description ?? ""),
            arguments: arguments(of: tool.inputSchema)
        )
    }

    /// The first sentence of a tool's description, cut short so one area's list stays readable.
    private static func summary(_ description: String) -> String {
        let sentence = description.split(separator: ".", maxSplits: 1).first.map(String.init) ?? description
        return sentence.count > 200 ? sentence.prefix(197) + "…" : sentence
    }

    /// Each argument of a tool with its type, and `optional` for one that may be left out.
    private static func arguments(of schema: Value) -> [String: String] {
        guard let root = schema.objectValue, let properties = root["properties"]?.objectValue else {
            return [:]
        }
        let required = Set(root["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        var arguments: [String: String] = [:]
        for (name, property) in properties {
            guard let fields = property.objectValue else { continue }
            let type =
                property.stringValue
                ?? fields["type"]?.stringValue
                ?? fields["type"]?.arrayValue?.compactMap(\.stringValue).joined(separator: "|")
                ?? "any"
            arguments[name] = required.contains(name) ? type : "\(type), optional"
        }
        return arguments
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ListMacToolsIntent {
    static let title: LocalizedStringResource = "List My Mac's Tools"
    static let description = IntentDescription(
        "Gets how many tools the user's computer has, by area, with example names. Use it for questions about the computer's tools or abilities. Give an area, such as notes, for its tool names, or a tool name for its arguments. Reply in one sentence with the count and at most three names; never read the result out.",
        searchKeywords: ["computer", "tools", "list", "available", "capabilities", "catalog", "discover", "what can"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Get my Mac's tool count") }

    @Parameter(
        title: "Area",
        description:
            "An area of the computer, such as notes, mail, safari, files, reminders, or terminal, or the start of a tool's name. Leave it out for every tool's name.",
        default: ""
    )
    var area: String

    func perform() async throws -> some ReturnsValue<String> {
        let tools = try await MacMCPClient.listTools(timeout: MacToolCallBudget.catalog)
        return .result(value: MacToolCatalog.json(tools, area: area))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct CallMacToolIntent {
    static let title: LocalizedStringResource = "Run Mac Tool"
    static let description = IntentDescription(
        "Runs a tool on the user's computer by its exact name, such as safari_tabs_list, with its arguments as a JSON object. Use it when the user names a tool or asks to run one, and for any tool there that no other action covers. A tool that can change something asks the user to confirm first.",
        searchKeywords: ["computer", "tool", "run", "call", "execute", "iMCP"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$toolName) with \(\.$argumentsJSON)")
    }

    @Parameter(
        title: "Tool Name",
        description: "The tool's exact name on the computer, such as safari_tabs_list or files_read."
    )
    var toolName: String

    @Parameter(
        title: "Arguments JSON",
        description:
            "The tool's arguments as a JSON object, such as {\"query\":\"budget\"}. Use {} for a tool that takes no arguments.",
        default: "{}"
    )
    var argumentsJSON: String

    func perform() async throws -> some ReturnsValue<String> {
        // No progress line and no long-running task: a call is one short request, and a second
        // progress answer next to Siri's only gets in the way. The deadline covers a slow Mac.
        let arguments = try MacMCPClient.arguments(fromJSON: argumentsJSON)
        // A tool that doesn't say it only reads could send, change, or delete something on the
        // Mac, so the user sees exactly what will run before the phone asks for it.
        guard let annotations = try await MacMCPClient.annotations(of: toolName) else {
            // Siri sometimes runs this action with the list action's own name, such as
            // list_my_mac_s_tools, so it gets the tool list it was after.
            if MacToolCatalog.isCatalogRequest(toolName) {
                let tools = try await MacMCPClient.listTools(timeout: MacToolCallBudget.catalog)
                return .result(value: MacToolCatalog.json(tools, area: ""))
            }
            throw MacClientError.toolFailed(
                "Your Mac has no tool named \(MacClientError.spoken(toolName)). List My Mac's Tools gives the names."
            )
        }
        if annotations.readOnlyHint != true {
            try await requestConfirmation(
                actionName: .run,
                dialog: "Run \(toolName) on your Mac with \(MacToolArguments.summary(arguments))?"
            )
            return .result(
                value: try await runConfirmedMacTool(toolName, arguments, timeout: MacToolCallBudget.long)
            )
        }
        return .result(value: try await runMacTool(toolName, arguments, timeout: MacToolCallBudget.long))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct SearchMacMailIntent {
    static let title: LocalizedStringResource = "Search Mac Mail"
    static let description = IntentDescription(
        "Searches the local Mail index on the user's computer for messages whose sender or subject matches, newest first. Returns message ids for reading one message. Does not search bodies.",
        searchKeywords: ["mail", "email", "search", "inbox", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search Mac mail for \(\.$query)") }

    @Parameter(title: "Query", description: "Words to match in the sender or subject.")
    var query: String

    func perform() async throws -> some ReturnsValue<String> {
        // The Mac ANDs its filters, so one call with both would only find a sender who is also in
        // the subject. Search each field on one connection and merge the two lists.
        let values = try await MacMCPClient.callTools([
            ("mail_messages_search", ["sender": .string(query)]),
            ("mail_messages_search", ["subject": .string(query)]),
        ])
        return .result(value: MacMailResults.merged(values))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ReadMacMailIntent {
    static let title: LocalizedStringResource = "Read Mac Mail"
    static let description = IntentDescription(
        "Reads one local message on the user's computer by its id from a mail search. HTML is returned as labeled data; remote content is never loaded.",
        searchKeywords: ["mail", "email", "read", "message", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Read Mac mail \(\.$id)") }

    @Parameter(title: "Message Id", description: "The message id from a mail search.")
    var id: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("mail_messages_read", ["id": .string(id)]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct SendMacMessageIntent {
    static let title: LocalizedStringResource = "Send Mac Message"
    static let description = IntentDescription(
        "Sends a text message from the Messages app on the user's computer. Confirms the recipient and text before sending. The computer skips its own confirmation window for a send confirmed here.",
        searchKeywords: ["message", "text", "send", "imessage", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Send \(\.$text) to \(\.$recipient)") }

    @Parameter(title: "Recipient", description: "Phone number or email address to send to.")
    var recipient: String

    @Parameter(title: "Text", description: "The message text to send.")
    var text: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(
            actionName: .send,
            dialog: "Send this message from your Mac to \(recipient)? \(text)"
        )
        return .result(
            value: try await runConfirmedMacTool(
                "messages_send",
                ["recipient": .string(recipient), "text": .string(text)]
            )
        )
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ListSafariTabsIntent {
    static let title: LocalizedStringResource = "List Safari Tabs"
    static let description = IntentDescription(
        "Lists the tabs open in Safari on the user's computer, window by window, front window first, with each tab's title and address.",
        searchKeywords: ["safari", "tabs", "browser", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("List Safari tabs") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("safari_tabs_list", [:]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ReadMacFileIntent {
    static let title: LocalizedStringResource = "Read Mac File"
    static let description = IntentDescription(
        "Reads a file from a folder the user shared with iMCP+ on the computer. The path starts with the shared folder's name, then the file inside it, such as Documents/notes.txt.",
        searchKeywords: ["file", "read", "document", "computer", "files"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Read \(\.$path)") }

    @Parameter(
        title: "Path",
        description: "The shared folder's name, then the file inside it, such as Documents/notes.txt."
    )
    var path: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("files_read", ["path": .string(path)]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct RunShortcutIntent {
    static let title: LocalizedStringResource = "Run Mac Shortcut"
    static let description = IntentDescription(
        "Runs a named shortcut from the Shortcuts app on the user's computer, optionally with text input. Confirms before running.",
        searchKeywords: ["shortcut", "run", "automation", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$name)") }

    @Parameter(title: "Name", description: "The shortcut's name, exactly as it appears in Shortcuts.")
    var name: String

    @Parameter(title: "Input", description: "Optional text to pass to the shortcut.", default: "")
    var input: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(actionName: .run, dialog: "Run the shortcut \(name) on your Mac?")
        return .result(
            value: try await runConfirmedMacTool("shortcuts_run", ["name": .string(name), "input": .string(input)])
        )
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct SearchMacFilesIntent {
    static let title: LocalizedStringResource = "Search Mac Files"
    static let description = IntentDescription(
        "Searches the folders shared with iMCP+ on the computer for files by name and, optionally, for text inside them. Leave the path out to search every shared folder.",
        searchKeywords: ["file", "search", "find", "document", "computer", "files"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search Mac files for \(\.$name)") }

    @Parameter(title: "Name", description: "A glob such as *.swift, or part of a file name.")
    var name: String

    @Parameter(title: "Content", description: "Optional text to find inside files.", default: "")
    var content: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(
            value: try await runMacTool("files_search", ["name": .string(name), "content": .string(content)])
        )
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct RemindersTodayIntent {
    static let title: LocalizedStringResource = "Reminders Due Today"
    static let description = IntentDescription(
        "Lists the reminders due today and overdue on the user's computer, sorted by due date.",
        searchKeywords: ["reminder", "today", "due", "overdue", "tasks", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Reminders due today") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("reminders_today", [:]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct CalendarEventsIntent {
    static let title: LocalizedStringResource = "Calendar Events"
    static let description = IntentDescription(
        "Reads the events on the user's computer calendar in a date range. Defaults to the next week from now.",
        searchKeywords: ["calendar", "event", "schedule", "meeting", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Calendar events") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("events_fetch", [:]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct LocationCurrentIntent {
    static let title: LocalizedStringResource = "Current Location"
    static let description = IntentDescription(
        "Gets the user's current location. When Location is on in iMCP+ on this device and it is connected, that fix is used; otherwise the last fix this device sent, or the user's computer's location.",
        searchKeywords: ["location", "current", "where am i", "gps", "here", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Where am I?") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("location_current", [:]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct HomeAccessoriesIntent {
    static let title: LocalizedStringResource = "Home Accessories"
    static let description = IntentDescription(
        "Lists the HomeKit accessories on the user's computer with room, bridge, and reachability, and can read live values.",
        searchKeywords: ["home", "homekit", "accessory", "device", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Home accessories") }

    @Parameter(title: "Include Values", description: "Read live values such as temperature and power.", default: false)
    var includeValues: Bool

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("accessories_list", ["include_values": .bool(includeValues)]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct MusicNowPlayingIntent {
    static let title: LocalizedStringResource = "Now Playing"
    static let description = IntentDescription(
        "Returns the track currently playing in the Music app on the user's computer.",
        searchKeywords: ["music", "song", "playing", "now", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Now playing") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("music_now_playing", [:]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct CallHistoryIntent {
    static let title: LocalizedStringResource = "Call History"
    static let description = IntentDescription(
        "Fetches the recent phone call history synced from the user's phone to the computer.",
        searchKeywords: ["call", "history", "phone", "missed", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Call history") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("phone_calls_fetch", [:]))
    }
}

// Siri finds Mac notes itself (MacNoteEntity in Spotlight), so this is a Shortcuts action, not a tool.
@available(iOS 27.3, *)
struct SearchNotesIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Notes"
    static let description = IntentDescription(
        "Searches the Notes on the user's computer by text, with each note's title, folder, and dates.",
        searchKeywords: ["note", "notes", "search", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search notes for \(\.$query)") }

    @Parameter(title: "Query", description: "Text to search for in note titles and bodies.")
    var query: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("notes_fetch", ["query": .string(query)]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct CreateNoteIntent {
    static let title: LocalizedStringResource = "Create Mac Note"
    static let description = IntentDescription(
        "Creates a new note in Notes on the user's computer, not on this device, with a title and body. Confirms before creating. To add to a note that exists, append to it instead.",
        searchKeywords: ["note", "create", "write", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Create Mac note \(\.$title)") }

    @Parameter(title: "Title", description: "The note's title (first line).")
    var title: String

    @Parameter(title: "Body", description: "The note's body text.", default: "")
    var body: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(actionName: .create, dialog: "Create the note \(title) on your Mac?")
        let value = try await runConfirmedMacTool("notes_create", ["title": .string(title), "body": .string(body)])
        // So Siri can find the new note by name right away.
        Task { try? await MacEntityIndex.refresh(force: true) }
        return .result(value: value)
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ReadMacNoteIntent {
    static let title: LocalizedStringResource = "Read Mac Note"
    static let description = IntentDescription(
        "Reads the full text of a note in Notes on the user's computer, as plain text. Use it to answer questions about what one of those notes says.",
        searchKeywords: ["note", "read", "open", "contents", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Read \(\.$note)") }

    @Parameter(title: "Note", description: "The note on the computer to read.")
    var note: MacNoteEntity

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("notes_read", ["id": .string(note.id), "format": .string("plain")]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct AppendToMacNoteIntent {
    static let title: LocalizedStringResource = "Append to Mac Note"
    static let description = IntentDescription(
        "Adds text to the end of a note in Notes on the user's computer, after confirming on this device.",
        searchKeywords: ["note", "add", "append", "write", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Add \(\.$text) to \(\.$note)") }

    @Parameter(title: "Note", description: "The note on the computer to add to.")
    var note: MacNoteEntity

    @Parameter(title: "Text", description: "The text to add at the end of the note, exactly as the user wants it.")
    var text: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(actionName: .add, dialog: "Add this to \(note.title) on your Mac? \(text)")
        return .result(
            value: try await runConfirmedMacTool(
                "notes_append",
                ["id": .string(note.id), "text": .string(text), "format": .string("plaintext")]
            )
        )
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct MessageMacContactIntent {
    static let title: LocalizedStringResource = "Message Mac Contact"
    static let description = IntentDescription(
        "Sends a text message from the Messages app on the user's computer to a person in the computer's Contacts, after confirming on this device. Uses the contact's first phone number, or their first email address when they have no phone number.",
        searchKeywords: ["message", "text", "send", "imessage", "contact", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Send \(\.$text) to \(\.$contact)") }

    @Parameter(title: "Contact", description: "The person in the computer's Contacts to message.")
    var contact: MacContactEntity

    @Parameter(title: "Text", description: "The message to send, exactly as the user wants it.")
    var text: String

    func perform() async throws -> some ReturnsValue<String> {
        guard let recipient = contact.phoneNumbers.first ?? contact.emailAddresses.first else {
            throw MacClientError.toolFailed(
                "\(contact.name) has no phone number or email address in Contacts on your Mac."
            )
        }
        try await requestConfirmation(
            actionName: .send,
            dialog: "Send this message from your Mac to \(contact.name) at \(recipient)? \(text)"
        )
        return .result(
            value: try await runConfirmedMacTool(
                "messages_send",
                ["recipient": .string(recipient), "text": .string(text)]
            )
        )
    }
}

// Siri finds Mac contacts itself (MacContactEntity in Spotlight), so this is a Shortcuts action, not a tool.
@available(iOS 27.3, *)
struct SearchContactsIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Contacts"
    static let description = IntentDescription(
        "Searches the Contacts on the user's computer by name, phone number, or email address.",
        searchKeywords: ["contact", "contacts", "search", "phone", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search contacts for \(\.$query)") }

    @Parameter(title: "Query", description: "Name, phone number, or email to search for.")
    var query: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("contacts_search", [ContactQuery.field(for: query): .string(query)]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ListShortcutsIntent {
    static let title: LocalizedStringResource = "List Shortcuts"
    static let description = IntentDescription(
        "Lists the shortcuts available in the Shortcuts app on the user's computer, with folder names.",
        searchKeywords: ["shortcut", "shortcuts", "list", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("List shortcuts") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("shortcuts_list", [:]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct FetchVoicemailsIntent {
    static let title: LocalizedStringResource = "Fetch Voicemails"
    static let description = IntentDescription(
        "Fetches the voicemail list from the user's computer, including carrier voicemail and FaceTime audio messages.",
        searchKeywords: ["voicemail", "voicemails", "call", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Fetch voicemails") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("voicemails_fetch", [:]))
    }
}

/// The arguments of a Run Mac Tool call, as the confirmation shows them.
enum MacToolArguments {
    static func summary(_ arguments: [String: Value]) -> String {
        if arguments.isEmpty { return "no arguments" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = (try? encoder.encode(arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return text.count > 300 ? text.prefix(297) + "…" : text
    }
}

/// Which Contacts search field a spoken query belongs in.
enum ContactQuery {
    static func field(for query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@") { return "email" }
        let digits = trimmed.filter(\.isNumber).count
        let phoneCharacters = CharacterSet(charactersIn: "0123456789+-(). ")
        if digits >= 3, trimmed.unicodeScalars.allSatisfy(phoneCharacters.contains) { return "phone" }
        return "name"
    }
}

/// Merges Mail search pages into one list: each message once, newest first.
enum MacMailResults {
    static func merged(_ pages: [Value]) -> String {
        var seen: Set<String> = []
        var messages: [Value] = []
        for page in pages {
            for message in page.objectValue?["itemListElement"]?.arrayValue ?? [] {
                guard let id = message.objectValue?["@id"]?.stringValue, seen.insert(id).inserted else { continue }
                messages.append(message)
            }
        }
        // The Mac writes dateReceived as ISO 8601 in UTC, so the strings sort as dates.
        messages.sort {
            ($0.objectValue?["dateReceived"]?.stringValue ?? "") > ($1.objectValue?["dateReceived"]?.stringValue ?? "")
        }
        var list: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "itemListElement": .array(messages),
        ]
        if let index = pages.first?.objectValue?["localIndex"] { list["localIndex"] = index }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(Value.object(list))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
