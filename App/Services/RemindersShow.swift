import AppKit
import JSONSchema
import MCP

/// `reminders_show`: opens one reminder in the Reminders app on this Mac.
///
/// It is part of the Reminders service, so it stays when the Reminders engine is removed.
/// It acts on this Mac's screen, so a client on another device can't use it (`EngineCompanions.localOnly`).
enum RemindersShow {
    static let name = "reminders_show"

    static var tool: Tool { make(defaults: .standard) { url in await MainActor.run { NSWorkspace.shared.open(url) } } }

    /// Shows a reminder, given its deepLink or its identifier.
    /// - Parameters:
    ///   - defaults: Where the person's choice of shared reminder lists is kept.
    ///   - open: Opens the link, and returns whether Reminders took it.
    static func make(defaults: UserDefaults, open: @escaping @Sendable (URL) async -> Bool) -> Tool {
        // `UserDefaults` is thread safe, so the tool may keep the one it was made with.
        struct Settings: @unchecked Sendable { let defaults: UserDefaults }
        let settings = Settings(defaults: defaults)
        return Tool(
            name: name,
            description:
                "Show one reminder in the Reminders app on this Mac, given the deepLink that a reminder result carries or the reminder's identifier. It changes nothing. Only for clients on this Mac.",
            inputSchema: .object(
                properties: [
                    "link": .string(
                        description:
                            "The reminder's deepLink, such as x-apple-reminderkit://REMCDReminder/<UUID>, or its identifier"
                    )
                ],
                required: ["link"],
                additionalProperties: false
            ),
            annotations: .init(title: "Show Reminder", readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            guard case .string(let text) = arguments["link"], let url = RemindersDeepLink.url(from: text) else {
                throw RemindersInputError(
                    code: "invalid_link",
                    message:
                        "link must be a reminder's deepLink, x-apple-reminderkit://REMCDReminder/ and its UUID, or the reminder's identifier."
                )
            }
            // A reminder in a list that isn't shared stays closed too.
            let gate = ReminderListGate.live(defaults: settings.defaults)
            try await gate.check(
                RemindersPrivate.Request(action: "show", args: ["id": url.lastPathComponent]),
                performer: { _ in [:] }
            )
            guard await open(url) else {
                throw RemindersInputError(code: "open_failed", message: "Reminders didn't open the link.")
            }
            return ["shown": .string(url.absoluteString)] as Value
        }
    }
}
