import Foundation
import MCP

/// Whether iMCP answers its own confirmation requests without showing a window.
///
/// This is the setting for a headless, unattended Mac:
/// while it is on, nothing in iMCP blocks on a popup.
/// It adds no permissions. The per-service Allow tools that make changes switches
/// still decide what clients may change.
/// See `ServiceWrites` and `OutboundConfirmation`.
enum Unattended {
    /// The `UserDefaults` key of the setting.
    static let defaultsKey = "unattendedAutoApprove"
    /// The key of the approval modes this setting replaces.
    /// Its value decides the default until the new setting is chosen.
    static let legacyDefaultsKey = "approvalMode"

    /// Whether confirmations are auto-approved, using `false` until the person chooses.
    /// A choice made under the replaced approval modes decides the default:
    /// the full-access modes that never showed iMCP windows become `true`, and the rest become `false`.
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: defaultsKey) != nil {
            return defaults.bool(forKey: defaultsKey)
        }
        switch defaults.string(forKey: legacyDefaultsKey) {
        case "agentManaged", "allowEverything":
            return true
        default:
            return false
        }
    }

    static func setEnabled(_ isEnabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(isEnabled, forKey: defaultsKey)
        defaults.removeObject(forKey: legacyDefaultsKey)
    }
}

/// Calls one tool after the client's access token and the service's Allow tools that make changes switch.
///
/// iMCP shows no window of its own here: the switch is what stands between
/// clients and the tools that change things, and the outbound sends that
/// need a person's answer confirm through `OutboundConfirmation`,
/// which `Unattended` can auto-approve.
enum ToolCallApproval {
    /// Runs `tool`, the very definition that `isToolAllowed` and the switch were asked about.
    ///
    /// A service builds its tools again each time it is asked for them, and a definition can follow
    /// a setting. Running another copy could allow more than what was checked: a tool offered
    /// to a read-only token as a reader could be rebuilt as one that writes.
    /// So `tool` has to be one of `service`'s tools, and it is never looked up again.
    static func execute(
        tool: Tool,
        in service: any Service,
        arguments: [String: Value],
        clientName: String?,
        defaults: UserDefaults = .standard,
        isToolAllowed: (@Sendable (Tool) async -> Bool)? = nil,
        effectiveIsWrite: Bool? = nil
    ) async throws -> Value {
        if let isToolAllowed, await !isToolAllowed(tool) {
            throw ToolNotAllowedError(tool: tool.name)
        }
        // The argument-aware classification, when the caller computed one: a
        // dry run or workspace preview of a write tool is a read, so the
        // writes switch alone must not refuse it before its handler (which
        // re-checks per call) can preview. Defaults to the annotation.
        let isWrite = effectiveIsWrite ?? tool.isWrite
        if isWrite, !service.areWritesEnabled(defaults: defaults) {
            throw WritesDisabledError(tool: tool.name)
        }
        // A write tool has passed the token check and the switch. A reader may change things only if
        // the token allows changes through a tool it can't name; a local client without a token may.
        let mayMakeChanges: Bool
        if isWrite {
            mayMakeChanges = true
        } else if let isToolAllowed {
            mayMakeChanges = await isToolAllowed(changing(tool))
        } else {
            mayMakeChanges = true
        }

        return try await ToolCallContext.$mayMakeChanges.withValue(mayMakeChanges) {
            try await ToolCallContext.$clientName.withValue(
                clientName,
                operation: {
                    try await tool.callAsFunction(arguments)
                }
            )
        }
    }

    /// `tool` as one that only reads, to ask the caller's read permissions about a call that the
    /// arguments make a read, such as a dry run of a tool that changes things. It is never called.
    static func reading(_ tool: Tool) -> Tool {
        var annotations = tool.annotations
        annotations.readOnlyHint = true
        return Tool(
            name: tool.name,
            description: tool.description,
            inputSchema: tool.inputSchema,
            rawInputSchema: tool.rawInputSchema,
            annotations: annotations,
            meta: tool.meta
        ) { arguments in
            try await tool.callAsFunction(arguments)
        }
    }

    /// `tool` as one that changes things, to ask the caller's permissions about it. It is never called.
    ///
    /// Its name is one that no token lists, so a token that names its tools gets changes only through
    /// the tools it named as they are offered: naming a reader doesn't let that reader make changes.
    /// Only a token that allows every tool, and checks by kind rather than name, allows the copy.
    static func changing(_ tool: Tool) -> Tool {
        var annotations = tool.annotations
        annotations.readOnlyHint = false
        return Tool(
            name: tool.name + changingSuffix,
            description: tool.description,
            inputSchema: tool.inputSchema,
            rawInputSchema: tool.rawInputSchema,
            annotations: annotations,
            meta: tool.meta
        ) { arguments in
            try await tool.callAsFunction(arguments)
        }
    }
}

extension ToolCallApproval {
    /// Ends the name of a tool's changing copy. Tool names never hold `#`.
    static let changingSuffix = "#changes"
}

/// The client's access token doesn't allow the tool it called.
struct ToolNotAllowedError: LocalizedError, CustomStringConvertible, Equatable {
    let tool: String

    var description: String {
        "The iMCP+ access token for this client doesn't allow the tool \(tool)."
    }

    var errorDescription: String? { description }
}
