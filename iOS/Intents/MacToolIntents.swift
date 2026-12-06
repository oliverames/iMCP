import AppIntents
import Foundation
import MCP

// The Siri tool layer. Every intent is a thin wrapper over one Mac MCP tool call:
// read/search/preview intents return a JSON value with no dialog so Siri can chain
// them; outbound and destructive intents confirm on the device before dispatching,
// and the Mac skips its own window for a Siri-confirmed call on a scoped token.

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
    private struct Catalog: Encodable {
        let count: Int
        let areas: [String: [String]]
    }

    private struct Area: Encodable {
        let area: String
        let count: Int
        let tools: [Detail]
        /// How many of the area's tools were left out to keep the list short.
        let more: Int?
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

    /// The most tools one area lists with details.
    private static let detailLimit = 40

    /// The area a tool belongs to, which its name starts with: `safari_tabs_list` is in `safari`.
    static func area(of tool: String) -> String {
        tool.prefix(while: { $0 != "_" }).lowercased()
    }

    static func json(_ tools: [MCP.Tool], area filter: String) -> String {
        let wanted = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value: Encodable
        if wanted.isEmpty {
            var groups: [String: [String]] = [:]
            for tool in tools {
                groups[area(of: tool.name), default: []].append(tool.name)
            }
            value = Catalog(count: tools.count, areas: groups.mapValues { $0.sorted() })
        } else {
            // An area names its tools, and so does the start of a tool's name, such as `events_fetch`.
            let matched = tools.filter { area(of: $0.name) == wanted || $0.name.lowercased().hasPrefix(wanted) }
            if matched.isEmpty {
                value = Nothing(
                    areas: Set(tools.map { area(of: $0.name) }).sorted(),
                    note: "No tool on the Mac is in \"\(filter)\"."
                )
            } else {
                value = Area(
                    area: wanted,
                    count: matched.count,
                    tools: matched.prefix(detailLimit).map(detail),
                    more: matched.count > detailLimit ? matched.count - detailLimit : nil
                )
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
        "Lists the tools on the user's Mac through iMCP. Call this tool for any request that names iMCP or the Mac, including which tools, actions, or capabilities it has, and what it can do. With no area it returns the tool count, the area counts, and one line per tool. Name a single area, such as notes or safari, for that area's tools with a short description and arguments. This tool's result is the answer: say the count and at most three example tool names in one sentence. Never read the result out, never name more than three tools, and never add tools that aren't in it.",
        searchKeywords: ["mac", "tools", "list", "available", "capabilities", "catalog", "discover", "what can"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary {
        Summary("List \(\.$area) tools on my Mac")
    }

    @Parameter(
        title: "Area",
        description:
            "An area of the Mac to list in detail, such as notes, mail, safari, files, reminders, or terminal. Leave it out for every tool's name.",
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
struct CallMacToolIntent: LongRunningIntent {
    static let title: LocalizedStringResource = "Run Mac Tool"
    static let description = IntentDescription(
        "Runs a tool on the user's Mac by its tool name, such as safari_tabs_list or notes_fetch, with its arguments as a JSON object. Use it whenever the user names a tool or asks to run or call one, even when another iMCP action covers the same area, and for any Mac tool that no other action covers. List My Mac's Tools gives the names and, for one area, each tool's arguments. Use {} for a tool that takes no arguments.",
        searchKeywords: ["mac", "tool", "run", "call", "execute", "iMCP"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$toolName) with \(\.$argumentsJSON)")
    }

    @Parameter(
        title: "Tool Name",
        description: "The tool's exact name on the Mac, such as safari_tabs_list or files_read."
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
        progress.localizedDescription = "Running \(toolName) on the Mac…"
        let arguments = try MacMCPClient.arguments(fromJSON: argumentsJSON)
        let result = try await performBackgroundTask(options: []) {
            try await runMacTool(toolName, arguments, timeout: MacToolCallBudget.long)
        }
        return .result(value: result)
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct SearchMacMailIntent {
    static let title: LocalizedStringResource = "Search Mac Mail"
    static let description = IntentDescription(
        "Searches the local Mail index on the user's Mac by sender and subject, newest first. Returns message ids for Read Mac Mail. Does not search bodies.",
        searchKeywords: ["mail", "email", "search", "inbox", "mac"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search Mac mail for \(\.$query)") }

    @Parameter(title: "Query", description: "Words to match in the sender or subject.")
    var query: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(
            value: try await runMacTool("mail_messages_search", ["sender": .string(query), "subject": .string(query)])
        )
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ReadMacMailIntent {
    static let title: LocalizedStringResource = "Read Mac Mail"
    static let description = IntentDescription(
        "Reads one local message on the user's Mac by its id from Search Mac Mail. HTML is returned as labeled data; remote content is never loaded.",
        searchKeywords: ["mail", "email", "read", "message", "mac"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Read Mac mail \(\.$id)") }

    @Parameter(title: "Message Id", description: "The message id from Search Mac Mail.")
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
        "Sends a text message from the Messages app on the user's Mac. Confirms the recipient and text before sending. The Mac skips its own confirmation window for a Siri-confirmed send.",
        searchKeywords: ["message", "text", "send", "imessage", "mac"]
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
            value: try await runMacTool("messages_send", ["recipient": .string(recipient), "text": .string(text)])
        )
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ListSafariTabsIntent {
    static let title: LocalizedStringResource = "List Safari Tabs"
    static let description = IntentDescription(
        "Lists the tabs open in Safari on the user's Mac, window by window, front window first, with each tab's title and address.",
        searchKeywords: ["safari", "tabs", "browser", "mac"]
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
        "Reads a file from a folder the user shared with iMCP on the Mac. The path starts with the shared folder's name, then the file inside it, such as Documents/notes.txt.",
        searchKeywords: ["file", "read", "document", "mac", "files"]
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
        "Runs a named shortcut from the Shortcuts app on the user's Mac, optionally with text input. Confirms before running.",
        searchKeywords: ["shortcut", "run", "automation", "mac"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$name)") }

    @Parameter(title: "Name", description: "The shortcut's name, exactly as it appears in Shortcuts.")
    var name: String

    @Parameter(title: "Input", description: "Optional text to pass to the shortcut.", default: "")
    var input: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(actionName: .run, dialog: "Run the shortcut \(name) on your Mac?")
        return .result(value: try await runMacTool("shortcuts_run", ["name": .string(name), "input": .string(input)]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct SearchMacFilesIntent {
    static let title: LocalizedStringResource = "Search Mac Files"
    static let description = IntentDescription(
        "Searches the folders shared with iMCP on the Mac for files by name and, optionally, for text inside them. Leave the path out to search every shared folder.",
        searchKeywords: ["file", "search", "find", "document", "mac", "files"]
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
        "Lists the reminders due today and overdue on the user's Mac, sorted by due date.",
        searchKeywords: ["reminder", "today", "due", "overdue", "tasks", "mac"]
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
        "Reads the events on the user's Mac calendar in a date range. Defaults to the next week from now.",
        searchKeywords: ["calendar", "event", "schedule", "meeting", "mac"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Calendar events") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("events_fetch", [:]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct HomeAccessoriesIntent {
    static let title: LocalizedStringResource = "Home Accessories"
    static let description = IntentDescription(
        "Lists the HomeKit accessories on the user's Mac with room, bridge, and reachability, and can read live values.",
        searchKeywords: ["home", "homekit", "accessory", "device", "mac"]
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
        "Returns the track currently playing in the Music app on the user's Mac.",
        searchKeywords: ["music", "song", "playing", "now", "mac"]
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
        "Fetches the recent phone call history synced from the user's iPhone to the Mac.",
        searchKeywords: ["call", "history", "phone", "missed", "mac"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Call history") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("phone_calls_fetch", [:]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct SearchNotesIntent {
    static let title: LocalizedStringResource = "Search Notes"
    static let description = IntentDescription(
        "Searches the Apple Notes on the user's Mac by text, with each note's title, folder, and dates. Use Read Mac Note with an identifier from the result.",
        searchKeywords: ["note", "notes", "search", "mac"]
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
        "Creates a new note in Apple Notes on the user's Mac, not on this device, with a title and body. Confirms before creating. Searches and edits go through Search Notes and Run Mac Tool.",
        searchKeywords: ["note", "create", "write", "mac"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Create Mac note \(\.$title)") }

    @Parameter(title: "Title", description: "The note's title (first line).")
    var title: String

    @Parameter(title: "Body", description: "The note's body text.", default: "")
    var body: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(actionName: .create, dialog: "Create the note \(title) on your Mac?")
        return .result(value: try await runMacTool("notes_create", ["title": .string(title), "body": .string(body)]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct SearchContactsIntent {
    static let title: LocalizedStringResource = "Search Contacts"
    static let description = IntentDescription(
        "Searches the Contacts on the user's Mac by name, phone number, or email address.",
        searchKeywords: ["contact", "contacts", "search", "phone", "mac"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search contacts for \(\.$query)") }

    @Parameter(title: "Query", description: "Name, phone number, or email to search for.")
    var query: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("contacts_search", ["name": .string(query)]))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ListShortcutsIntent {
    static let title: LocalizedStringResource = "List Shortcuts"
    static let description = IntentDescription(
        "Lists the shortcuts available in the Shortcuts app on the user's Mac, with folder names.",
        searchKeywords: ["shortcut", "shortcuts", "list", "mac"]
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
        "Fetches the voicemail list from the user's Mac, including carrier voicemail and FaceTime audio messages.",
        searchKeywords: ["voicemail", "voicemails", "call", "mac"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Fetch voicemails") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await runMacTool("voicemails_fetch", [:]))
    }
}
