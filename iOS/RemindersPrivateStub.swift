import Foundation
import MCP

/// The iOS stand-in for the Mac's `RemindersPrivate` (App/Services/RemindersPrivate.swift).
///
/// ReminderKit is a private Mac framework, so on iOS every private feature behaves as if the
/// "Private Reminders features" setting were off on the Mac: reads return no private detail with
/// `RemindersRecord.privateOffNote`, list options are refused before anything changes, and bridge
/// calls throw `private_disabled`. Signatures match the real enum exactly; only the bodies differ.
/// The one deliberate omission is `run`'s `confirmer` parameter, whose default type
/// (`MacOutboundConfirmer`) doesn't exist on iOS and which no caller in Reminders.swift passes.
enum RemindersPrivate {
    static let settingKey = "remindersPrivateEnabled"

    /// Private features are always off on iOS.
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool { false }

    /// The names of the private tools, which stay Mac-only. `RemindersPhoneService` refuses them.
    static let toolNames: Set<String> = [
        "reminders_tags", "reminders_add_link", "reminders_flag", "reminders_get_private",
        "reminders_sections", "reminders_subtasks", "reminders_list_appearance", "reminders_groups",
        "reminders_smart_lists", "reminders_templates", "reminders_restore", "reminders_list_pin",
        "reminders_sharees", "reminders_list_sharing", "reminders_recently_deleted",
        "reminders_flagged", "reminders_urgent", "reminders_assign", "reminders_early_reminder",
        "reminders_messaging_contact", "reminders_attachments", "reminders_attachment_add", "reminders_move",
        "reminders_smart_list_items", "reminders_smart_filter_preview", "reminders_export",
        "reminders_import", "reminders_stats",
    ]

    static let disabledMessage =
        "Private Reminders features are not available in iMCP+ on iOS. They use Apple's unsupported ReminderKit framework, which is only available on the Mac."

    /// One call into the bridge. There is no bridge on iOS; `perform` refuses every request.
    struct Request {
        let action: String
        let args: [String: Any]

        var json: String {
            let object: [String: Any] = ["action": action, "args": args]
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// A contact found by name, with every phone number and email address it carries.
    struct MessagingCandidate: Equatable {
        var identifier: String
        var name: String
        var phones: [String]
        var emails: [String]
    }

    /// Looks contacts up by name. The live one reads the Contacts store; tests replace it.
    typealias MessagingLookup = (String) throws -> [MessagingCandidate]

    /// The internal tools that the create and update writes go through, never listed.
    static let fieldsTool = "reminders_fields"
    static let subtaskCreateTool = "reminders_subtask_create"
    static let cloneTool = "reminders_clone"

    /// The list options that need ReminderKit. None are accepted on iOS.
    static let listOptionKeys: Set<String> = []

    static func usesPrivateListOptions(_ args: [String: Any]) -> Bool { false }

    /// Whether "Allow tools that make changes" is on for Reminders.
    static func writesEnabled(in defaults: UserDefaults) -> Bool {
        ServiceWrites.isEnabled(serviceID: "RemindersService", defaultValue: true, defaults: defaults)
    }

    private static var disabled: RemindersInputError {
        RemindersInputError(code: "private_disabled", message: disabledMessage)
    }

    // MARK: - Argument helpers

    static func cleanTag(_ raw: Any) throws -> String { throw disabled }

    static func validatedLink(_ text: String) throws -> String { throw disabled }

    static func resolveAddresses(_ host: String) async -> [String]? { nil }

    static func verifyResolution(
        of link: String,
        resolver: (String) async -> [String]? = { await RemindersPrivate.resolveAddresses($0) }
    ) async throws { throw disabled }

    static func classifyMessaging(_ values: [String]) throws -> (phones: [String], emails: [String], names: [String]) {
        throw disabled
    }

    static func resolveMessaging(names: [String], lookup: MessagingLookup) throws -> (
        phones: [String], emails: [String]
    ) { throw disabled }

    static func defaultMessagingLookup(_ name: String) throws -> [MessagingCandidate] { throw disabled }

    static func shareAddress(_ text: String) throws -> String { throw disabled }

    static func tagFilter(_ tags: [String]) -> [String: Any] { [:] }

    // MARK: - Calling the bridge

    static func perform(_ request: Request) async throws -> [String: Any] { throw disabled }

    static func run(
        tool: String,
        arguments: [String: Any],
        defaults: UserDefaults = .standard,
        performer: (Request) async throws -> [String: Any] = { try await RemindersPrivate.perform($0) },
        resolver: (String) async -> [String]? = { await RemindersPrivate.resolveAddresses($0) },
        messagingLookup: MessagingLookup = defaultMessagingLookup,
        listGate: ReminderListGate? = nil
    ) async throws -> [String: Any] { throw disabled }

    static func preflight(
        tool: String,
        arguments: [String: Any],
        defaults: UserDefaults = .standard
    ) throws -> Request { throw disabled }

    // MARK: - Reading many reminders at once

    /// What ReminderKit adds to these reminders. Always the off result on iOS.
    static func details(
        ids: [String],
        fields: [String] = [],
        defaults: UserDefaults = .standard,
        performer: (Request) async throws -> [String: Any] = { try await RemindersPrivate.perform($0) }
    ) async -> (rows: [String: RemindersRecord.Details]?, note: String?) {
        (nil, RemindersRecord.privateOffNote)
    }

    static func flaggedIDs(
        urgent: Bool,
        defaults: UserDefaults = .standard,
        performer: (Request) async throws -> [String: Any] = { try await RemindersPrivate.perform($0) }
    ) async throws -> [String] { [] }

    static func linkMatches(
        query: String,
        listIDs: [String],
        defaults: UserDefaults = .standard,
        performer: (Request) async throws -> [String: Any] = { try await RemindersPrivate.perform($0) }
    ) async -> Set<String> { [] }
}

/// The list gate `RemindersPrivate.run` takes. Only `.open` is used by Reminders.swift.
struct ReminderListGate {
    /// A gate that checks nothing, for reads whose reminders the caller already limited to the shared lists.
    static var open: ReminderListGate { ReminderListGate() }
}

/// Only the helper the public Reminders tools use; the private tools themselves stay on the Mac
/// (App/Services/RemindersPrivateTools.swift). This conversion is pure and runs on both platforms.
enum RemindersPrivateTools {
    /// MCP arguments as plain JSON values, which is what the pure layer validates.
    static func plainArguments(_ arguments: [String: Value]) throws -> [String: Any] {
        let data = try JSONEncoder().encode(arguments)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
}

/// A value decoded from plain JSON objects, arrays, strings, numbers, and booleans.
/// The Mac defines this in RemindersPrivateTools.swift; the public Reminders tools use it on both platforms.
extension Value {
    init(jsonObject: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: jsonObject)
        self = try JSONDecoder().decode(Value.self, from: data)
    }
}
