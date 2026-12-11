import AppIntents
import Foundation
import MCP

// Local macOS 27.3 Siri tool layer. Every intent delegates to `LocalSiriBridge`,
// which enforces `SiriToolPolicy` (excluding Capture and Photos and keeping
// Terminal read-only) and requires explicit user confirmation before any write.

@available(macOS 27.3, *)
@AppIntent(.tool)
struct ListLocalToolsIntent {
    static let title: LocalizedStringResource = "List Tools"
    static let description = IntentDescription(
        "Gets how many tools this computer has, by area, with example names. Use it for questions about this computer's tools or abilities. Give an area, such as notes, for its tool names, or a tool name for its arguments. Reply in one sentence with the count and at most three names; never read the result out.",
        searchKeywords: ["computer", "tools", "list", "available", "capabilities", "catalog", "discover", "what can"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Get available tool count") }

    @Parameter(
        title: "Area",
        description:
            "An area on this computer, such as notes, mail, safari, files, reminders, or terminal, or the start of a tool's name. Leave it out for every tool's count.",
        default: ""
    )
    var area: String

    func perform() async throws -> some ReturnsValue<String> {
        let tools = try await LocalSiriBridge.listTools()
        return .result(value: MacToolCatalog.json(tools, area: area))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct CallLocalToolIntent {
    static let title: LocalizedStringResource = "Run Tool"
    static let description = IntentDescription(
        "Runs a tool on this computer by its exact name, such as safari_tabs_list, with its arguments as a JSON object. Use it when the user names a tool or asks to run one, and for any tool that no other action covers. A tool that can change something asks the user to confirm first.",
        searchKeywords: ["computer", "tool", "run", "call", "execute", "iMCP"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$toolName) with \(\.$argumentsJSON)")
    }

    @Parameter(
        title: "Tool Name",
        description: "The tool's exact name on this computer, such as safari_tabs_list or files_read."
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
        let arguments = try LocalSiriBridge.arguments(fromJSON: argumentsJSON)
        guard let annotations = try await LocalSiriBridge.annotations(of: toolName) else {
            if MacToolCatalog.isCatalogRequest(toolName) {
                let tools = try await LocalSiriBridge.listTools()
                return .result(value: MacToolCatalog.json(tools, area: ""))
            }
            throw LocalSiriError.toolFailed(
                "No available tool is named \(LocalSiriError.spoken(toolName)). List Tools gives the names."
            )
        }
        if annotations.readOnlyHint != true {
            try await requestConfirmation(
                actionName: .run,
                dialog: "Run \(toolName) with \(MacToolArguments.summary(arguments))?"
            )
            return .result(
                value: try await LocalSiriBridge.runToolJSON(
                    toolName,
                    arguments,
                    confirmed: true,
                    timeout: .seconds(45)
                )
            )
        }
        return .result(
            value: try await LocalSiriBridge.runToolJSON(
                toolName,
                arguments,
                confirmed: false,
                timeout: .seconds(45)
            )
        )
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct SearchLocalMailIntent {
    static let title: LocalizedStringResource = "Search Mail"
    static let description = IntentDescription(
        "Searches the local Mail index on this computer for messages whose sender or subject matches, newest first. Returns message ids for reading one message. Does not search bodies.",
        searchKeywords: ["mail", "email", "search", "inbox", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search mail for \(\.$query)") }

    @Parameter(title: "Query", description: "Words to match in the sender or subject.")
    var query: String

    func perform() async throws -> some ReturnsValue<String> {
        let values = try await LocalSiriBridge.callTools([
            ("mail_messages_search", ["sender": .string(query)]),
            ("mail_messages_search", ["subject": .string(query)]),
        ])
        return .result(value: MacMailResults.merged(values))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct ReadLocalMailIntent {
    static let title: LocalizedStringResource = "Read Mail"
    static let description = IntentDescription(
        "Reads one local message on this computer by its id from a mail search. HTML is returned as labeled data; remote content is never loaded.",
        searchKeywords: ["mail", "email", "read", "message", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Read mail \(\.$id)") }

    @Parameter(title: "Message Id", description: "The message id from a mail search.")
    var id: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("mail_messages_read", ["id": .string(id)]))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct SendLocalMessageIntent {
    static let title: LocalizedStringResource = "Send iMCP+ Message"
    static let description = IntentDescription(
        "Sends a text message through iMCP+ using Messages on this computer, confirming the recipient and text before sending.",
        searchKeywords: ["message", "text", "send", "imessage", "computer", "iMCP"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Send \(\.$text) to \(\.$recipient) via iMCP+") }

    @Parameter(title: "Recipient", description: "Phone number or email address to send to.")
    var recipient: String

    @Parameter(title: "Text", description: "The message text to send.")
    var text: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(
            actionName: .send,
            dialog: "Send this message to \(recipient)? \(text)"
        )
        return .result(
            value: try await LocalSiriBridge.runToolJSON(
                "messages_send",
                ["recipient": .string(recipient), "text": .string(text)],
                confirmed: true
            )
        )
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct ListLocalSafariTabsIntent {
    static let title: LocalizedStringResource = "List Safari Tabs"
    static let description = IntentDescription(
        "Lists the tabs open in Safari on this computer, window by window, front window first, with each tab's title and address.",
        searchKeywords: ["safari", "tabs", "browser", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("List Safari tabs") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("safari_tabs_list", [:]))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct ReadLocalFileIntent {
    static let title: LocalizedStringResource = "Read Shared File"
    static let description = IntentDescription(
        "Reads a file from a folder the user shared with iMCP+ on this computer. The path starts with the shared folder's name, then the file inside it, such as Documents/notes.txt.",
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
        return .result(value: try await LocalSiriBridge.runToolJSON("files_read", ["path": .string(path)]))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct RunLocalShortcutIntent {
    static let title: LocalizedStringResource = "Run Shortcut"
    static let description = IntentDescription(
        "Runs a named shortcut from the Shortcuts app on this computer, optionally with text input. Confirms before running.",
        searchKeywords: ["shortcut", "run", "automation", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$name)") }

    @Parameter(title: "Name", description: "The shortcut's name, exactly as it appears in Shortcuts.")
    var name: String

    @Parameter(title: "Input", description: "Optional text to pass to the shortcut.", default: "")
    var input: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(actionName: .run, dialog: "Run the shortcut \(name)?")
        return .result(
            value: try await LocalSiriBridge.runToolJSON(
                "shortcuts_run",
                ["name": .string(name), "input": .string(input)],
                confirmed: true
            )
        )
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct SearchLocalFilesIntent {
    static let title: LocalizedStringResource = "Search Shared Files"
    static let description = IntentDescription(
        "Searches the folders shared with iMCP+ on this computer for files by name and, optionally, for text inside them. Leave the path out to search every shared folder.",
        searchKeywords: ["file", "search", "find", "document", "computer", "files"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search shared files for \(\.$name)") }

    @Parameter(title: "Name", description: "A glob such as *.swift, or part of a file name.")
    var name: String

    @Parameter(title: "Content", description: "Optional text to find inside files.", default: "")
    var content: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(
            value: try await LocalSiriBridge.runToolJSON(
                "files_search",
                ["name": .string(name), "content": .string(content)]
            )
        )
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct LocalRemindersTodayIntent {
    static let title: LocalizedStringResource = "Reminders Due Today"
    static let description = IntentDescription(
        "Lists the reminders due today and overdue on this computer, sorted by due date.",
        searchKeywords: ["reminder", "today", "due", "overdue", "tasks", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Reminders due today") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("reminders_today", [:]))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct LocalCalendarEventsIntent {
    static let title: LocalizedStringResource = "Calendar Events"
    static let description = IntentDescription(
        "Reads the events on this computer's calendar in a date range. Defaults to the next week from now.",
        searchKeywords: ["calendar", "event", "schedule", "meeting", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Calendar events") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("events_fetch", [:]))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct LocalLocationCurrentIntent {
    static let title: LocalizedStringResource = "Current Location"
    static let description = IntentDescription(
        "Gets the user's current location. Uses the paired mobile device's fix when available, otherwise this computer's location.",
        searchKeywords: ["location", "current", "where am i", "gps", "here", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Where am I?") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("location_current", [:]))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct LocalHomeAccessoriesIntent {
    static let title: LocalizedStringResource = "Home Accessories"
    static let description = IntentDescription(
        "Lists the HomeKit accessories on this computer with room, bridge, and reachability, and can read live values.",
        searchKeywords: ["home", "homekit", "accessory", "device", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Home accessories") }

    @Parameter(title: "Include Values", description: "Read live values such as temperature and power.", default: false)
    var includeValues: Bool

    func perform() async throws -> some ReturnsValue<String> {
        return .result(
            value: try await LocalSiriBridge.runToolJSON(
                "accessories_list",
                ["include_values": .bool(includeValues)]
            )
        )
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct LocalMusicNowPlayingIntent {
    static let title: LocalizedStringResource = "Now Playing"
    static let description = IntentDescription(
        "Returns the track currently playing in the Music app on this computer.",
        searchKeywords: ["music", "song", "playing", "now", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Now playing") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("music_now_playing", [:]))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct LocalCallHistoryIntent {
    static let title: LocalizedStringResource = "Call History"
    static let description = IntentDescription(
        "Fetches the recent phone call history synced from the user's phone to this computer.",
        searchKeywords: ["call", "history", "phone", "missed", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Call history") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("phone_calls_fetch", [:]))
    }
}

// Spotlight resolves notes via LocalNoteEntity, so this stays a Shortcuts action, not a tool.
@available(macOS 27.3, *)
struct SearchLocalNotesIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Notes"
    static let description = IntentDescription(
        "Searches the Notes on this computer by text, with each note's title, folder, and dates.",
        searchKeywords: ["note", "notes", "search", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search notes for \(\.$query)") }

    @Parameter(title: "Query", description: "Text to search for in note titles and bodies.")
    var query: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("notes_fetch", ["query": .string(query)]))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct CreateLocalNoteIntent {
    static let title: LocalizedStringResource = "Create iMCP+ Note"
    static let description = IntentDescription(
        "Creates a new note through iMCP+ in Notes on this computer with a title and body, confirming before creating. To add to an existing note, append to it instead.",
        searchKeywords: ["note", "create", "write", "computer", "iMCP"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Create iMCP+ note \(\.$title)") }

    @Parameter(title: "Title", description: "The note's title (first line).")
    var title: String

    @Parameter(title: "Body", description: "The note's body text.", default: "")
    var body: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(actionName: .create, dialog: "Create the note \(title)?")
        let value = try await LocalSiriBridge.runToolJSON(
            "notes_create",
            ["title": .string(title), "body": .string(body)],
            confirmed: true
        )
        Task { try? await LocalEntityIndex.refresh(force: true) }
        return .result(value: value)
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct ReadLocalNoteIntent {
    static let title: LocalizedStringResource = "Read Note"
    static let description = IntentDescription(
        "Reads the full text of a note in Notes on this computer, as plain text. Use it to answer questions about what one of those notes says.",
        searchKeywords: ["note", "read", "open", "contents", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Read \(\.$note)") }

    @Parameter(title: "Note", description: "The note on this computer to read.")
    var note: LocalNoteEntity

    func perform() async throws -> some ReturnsValue<String> {
        return .result(
            value: try await LocalSiriBridge.runToolJSON(
                "notes_read",
                ["id": .string(note.id), "format": .string("plain")]
            )
        )
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct AppendToLocalNoteIntent {
    static let title: LocalizedStringResource = "Append to Note"
    static let description = IntentDescription(
        "Adds text to the end of a note in Notes on this computer, after confirming on this device.",
        searchKeywords: ["note", "add", "append", "write", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Add \(\.$text) to \(\.$note)") }

    @Parameter(title: "Note", description: "The note on this computer to add to.")
    var note: LocalNoteEntity

    @Parameter(title: "Text", description: "The text to add at the end of the note, exactly as the user wants it.")
    var text: String

    func perform() async throws -> some ReturnsValue<String> {
        try await requestConfirmation(actionName: .add, dialog: "Add this to \(note.title)? \(text)")
        return .result(
            value: try await LocalSiriBridge.runToolJSON(
                "notes_append",
                ["id": .string(note.id), "text": .string(text), "format": .string("plaintext")],
                confirmed: true
            )
        )
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct MessageLocalContactIntent {
    static let title: LocalizedStringResource = "Message Contact"
    static let description = IntentDescription(
        "Sends a text message from the Messages app on this computer to a person in Contacts, after confirming on this device. Uses the contact's first phone number, or their first email address when they have no phone number.",
        searchKeywords: ["message", "text", "send", "imessage", "contact", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Send \(\.$text) to \(\.$contact)") }

    @Parameter(title: "Contact", description: "The person in Contacts on this computer to message.")
    var contact: LocalContactEntity

    @Parameter(title: "Text", description: "The message to send, exactly as the user wants it.")
    var text: String

    func perform() async throws -> some ReturnsValue<String> {
        guard let recipient = contact.phoneNumbers.first ?? contact.emailAddresses.first else {
            throw LocalSiriError.toolFailed(
                "\(contact.name) has no phone number or email address in Contacts."
            )
        }
        try await requestConfirmation(
            actionName: .send,
            dialog: "Send this message to \(contact.name) at \(recipient)? \(text)"
        )
        return .result(
            value: try await LocalSiriBridge.runToolJSON(
                "messages_send",
                ["recipient": .string(recipient), "text": .string(text)],
                confirmed: true
            )
        )
    }
}

// Spotlight resolves contacts via LocalContactEntity, so this stays a Shortcuts action, not a tool.
@available(macOS 27.3, *)
struct SearchLocalContactsIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Contacts"
    static let description = IntentDescription(
        "Searches the Contacts on this computer by name, phone number, or email address.",
        searchKeywords: ["contact", "contacts", "search", "phone", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Search contacts for \(\.$query)") }

    @Parameter(title: "Query", description: "Name, phone number, or email to search for.")
    var query: String

    func perform() async throws -> some ReturnsValue<String> {
        return .result(
            value: try await LocalSiriBridge.runToolJSON(
                "contacts_search",
                [ContactQuery.field(for: query): .string(query)]
            )
        )
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct ListLocalShortcutsIntent {
    static let title: LocalizedStringResource = "List Shortcuts"
    static let description = IntentDescription(
        "Lists the shortcuts available in the Shortcuts app on this computer, with folder names.",
        searchKeywords: ["shortcut", "shortcuts", "list", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("List shortcuts") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("shortcuts_list", [:]))
    }
}

@available(macOS 27.3, *)
@AppIntent(.tool)
struct FetchLocalVoicemailsIntent {
    static let title: LocalizedStringResource = "Fetch Voicemails"
    static let description = IntentDescription(
        "Fetches the voicemail list on this computer, including carrier voicemail and FaceTime audio messages.",
        searchKeywords: ["voicemail", "voicemails", "call", "computer"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("Fetch voicemails") }

    func perform() async throws -> some ReturnsValue<String> {
        return .result(value: try await LocalSiriBridge.runToolJSON("voicemails_fetch", [:]))
    }
}
