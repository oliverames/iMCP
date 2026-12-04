import AppIntents
import Foundation

// The Siri tool layer. Every intent is a thin wrapper over one Mac MCP tool call:
// read/search/preview intents return a JSON value with no dialog so Siri can chain
// them; outbound and destructive intents confirm on the device before dispatching,
// and the Mac skips its own window for a Siri-confirmed call on a scoped token.

private let macToolError: @Sendable (String) -> Error = { message in
    NSError(domain: "MacToolIntent", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

private func runMacTool(_ name: String, _ arguments: String) async throws -> String {
    let value = try await MacMCPClient.callTool(name, arguments)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct ListMacToolsIntent {
    static let title: LocalizedStringResource = "List Mac Tools"
    static let description = IntentDescription(
        "Lists the tools available on the user's Mac, such as notes, mail, messages, safari, files, reminders, calendar, home, and terminal. Use it to discover what the Mac can do before calling a tool.",
        searchKeywords: ["mac", "tools", "discover", "capabilities"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary { Summary("List Mac tools") }

    func perform() async throws -> some ReturnsValue<String> {
        let value = try await MacMCPClient.listTools()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        return .result(value: String(decoding: data, as: UTF8.self))
    }
}

@available(iOS 27.3, *)
@AppIntent(.tool)
struct CallMacToolIntent: LongRunningIntent {
    static let title: LocalizedStringResource = "Call Mac Tool"
    static let description = IntentDescription(
        "Calls any tool on the user's Mac by name with JSON arguments. Use List Mac Tools first to find the exact tool name and its input schema. Runs long commands in the background.",
        searchKeywords: ["mac", "tool", "call", "run"]
    )
    static var supportedModes: IntentModes { .background }
    static var parameterSummary: some ParameterSummary {
        Summary("Call \(\.$toolName) with \(\.$argumentsJSON)")
    }

    @Parameter(
        title: "Tool Name",
        description: "The tool's name, exactly as List Mac Tools returns it, such as notes_fetch or files_read."
    )
    var toolName: String

    @Parameter(
        title: "Arguments JSON",
        description:
            "The tool's arguments as a JSON object string, such as {\"query\":\"budget\"}. Use {} for a tool that takes no arguments.",
        default: "{}"
    )
    var argumentsJSON: String

    func perform() async throws -> some ReturnsValue<String> {
        progress.localizedDescription = "Calling \(toolName)…"
        let result = try await performBackgroundTask(options: []) {
            try await runMacTool(toolName, argumentsJSON)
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
            value: try await runMacTool("mail_messages_search", #"{"sender":\#(query), "subject":\#(query)}"#)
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
        return .result(value: try await runMacTool("mail_messages_read", #"{"id":\#(id)}"#))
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
        return .result(value: try await runMacTool("messages_send", #"{"recipient":\#(recipient), "text":\#(text)}"#))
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
        return .result(value: try await runMacTool("safari_tabs_list", "{}"))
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
        return .result(value: try await runMacTool("files_read", #"{"path":\#(path)}"#))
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
        return .result(value: try await runMacTool("shortcuts_run", #"{"name":\#(name), "input":\#(input)}"#))
    }
}
