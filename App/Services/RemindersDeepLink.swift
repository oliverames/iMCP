import Foundation
import MCP

/// A reminder's `x-apple-reminderkit://` deep link, which Reminders opens and which RemCTL's rows carry as `deepLink`.
///
/// The link holds the same UUID that EventKit calls `calendarItemIdentifier` and ReminderKit calls the object id,
/// so a native Reminders tool takes either one wherever it takes a reminder, and its records carry both.
enum RemindersDeepLink {
    static let prefix = "x-apple-reminderkit://REMCDReminder/"

    /// The deep link of the reminder with this identifier.
    static func link(for identifier: String) -> String { prefix + identifier }

    /// The reminder identifier in a deep link, as an uppercase UUID, or `nil` if the text isn't a reminder's deep link.
    static func identifier(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > prefix.count,
            trimmed.range(of: prefix, options: [.caseInsensitive, .anchored]) != nil
        else { return nil }
        let rest = String(trimmed.dropFirst(prefix.count))
        guard rest.count == 36, let uuid = UUID(uuidString: rest) else { return nil }
        return uuid.uuidString
    }

    /// The URL that opens the reminder, from its deep link or its identifier, or `nil` if the text is neither.
    static func url(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier =
            identifier(from: trimmed) ?? (trimmed.count == 36 ? UUID(uuidString: trimmed)?.uuidString : nil)
        return identifier.flatMap { URL(string: link(for: $0)) }
    }

    /// For each native tool, the arguments that name a reminder, one identifier or an array of them.
    static let reminderArguments: [String: Set<String>] = [
        "reminders_get": ["identifier"],
        "reminders_update": ["identifier"],
        "reminders_delete": ["identifier"],
        "reminders_complete": ["identifiers"],
        "reminders_delete_batch": ["identifiers"],
        "reminders_tags": ["id"],
        "reminders_add_link": ["id"],
        "reminders_flag": ["id"],
        "reminders_get_private": ["id"],
        "reminders_sections": ["id"],
        "reminders_subtasks": ["id", "parent_id"],
        "reminders_restore": ["id"],
        "reminders_assign": ["id"],
        "reminders_early_reminder": ["id"],
        "reminders_messaging_contact": ["id"],
        "reminders_attachments": ["id"],
        "reminders_attachment_add": ["id"],
        "reminders_move": ["id", "target_id"],
    ]

    /// The arguments with each deep link in `keys` replaced by the reminder's identifier.
    /// Anything that isn't a deep link, an identifier included, stays as it is.
    static func normalizing(_ arguments: [String: Value], keys: Set<String>) -> [String: Value] {
        var out = arguments
        for key in keys {
            switch arguments[key] {
            case .string(let text)?:
                if let identifier = identifier(from: text) { out[key] = .string(identifier) }
            case .array(let values)?:
                out[key] = .array(
                    values.map { value in
                        if case .string(let text) = value, let identifier = identifier(from: text) {
                            return .string(identifier)
                        }
                        return value
                    }
                )
            default: break
            }
        }
        return out
    }

    /// What a description of an argument that names a reminder adds.
    static let argumentNote = "or its deepLink (x-apple-reminderkit://REMCDReminder/<UUID>)"
}

extension Tool {
    /// The tool, taking a reminder's deep link wherever it takes a reminder's identifier.
    /// A tool that names no reminder comes back as it is.
    func acceptingReminderLinks() -> Tool {
        guard let keys = RemindersDeepLink.reminderArguments[name] else { return self }
        return Tool(
            name: name,
            description: description,
            inputSchema: inputSchema,
            rawInputSchema: rawInputSchema,
            annotations: annotations,
            meta: meta
        ) { arguments in
            try await self(RemindersDeepLink.normalizing(arguments, keys: keys))
        }
    }
}
