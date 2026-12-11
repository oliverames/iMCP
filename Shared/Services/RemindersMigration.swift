import Foundation

/// The one-time move of per-tool switches that goes with each step of replacing the Reminders engine
/// (oliverames/iMCP#18).
///
/// A person who switched an engine tool off meant that kind of access to stay off. When a new native tool takes over
/// that access, it starts off too. The move only ever switches tools off: it never turns anything on, and it leaves
/// the switches of tools that already existed as they are. It runs once per step, and says what it moved.
enum RemindersMigration {
    /// The step that the last migration finished.
    static let versionKey = "remindersSwitchMigrationVersion"
    /// The text of the note that Settings shows, as a list of lines, until the person dismisses it.
    static let noteKey = "remindersSwitchMigrationNote"
    /// The per-tool switches, as `ServerController` stores them: a JSON set of the names that are off.
    static let disabledToolsKey = "disabledTools"

    /// An engine tool and the native tools that are new in a step and take over what it did.
    struct Step: Equatable {
        var engineTool: String
        var replacements: [String]
    }

    /// One switch that was turned off, and the switch that it follows.
    struct Move: Equatable {
        var tool: String
        var because: String
    }

    /// What each step introduces, by step number (the milestone of the plan).
    /// The engine tools keep the names they had when the step shipped (the `remctl_` prefix):
    /// this migration runs before `ToolNameMigration`, which moves the switches to the names iMCP offered after the rename.
    static let steps: [Int: [Step]] = [
        // M1: lists, groups, pins, and sharees. The reads are covered by remctl_get_list and the read-only
        // command line; pinning was a command of the free-form command tool.
        1: [
            Step(engineTool: "remctl_get_list", replacements: ["reminders_sharees"]),
            Step(engineTool: "remctl_read", replacements: ["reminders_sharees", "reminders_list_icons"]),
            Step(engineTool: "remctl_run", replacements: ["reminders_list_pin"]),
        ],
        // M2: the complete record and the flagged and urgent views. Today, upcoming, and overdue already
        // existed natively, so their switches stay as they are. Flagging was the engine's flagged tool,
        // and the urgent view was one of the read-only command line's commands.
        2: [
            Step(engineTool: "remctl_flagged", replacements: ["reminders_flagged"]),
            Step(engineTool: "remctl_read", replacements: ["reminders_urgent"]),
        ],
        // M3: assignment, early reminders, messaging contacts, and image attachments. The engine took
        // assignment, early reminders, and messaging contacts on its reminder writes, and images through
        // the workspace mutation tool; its attachment export was a reading tool.
        3: [
            Step(
                engineTool: "remctl_update_reminder",
                replacements: [
                    "reminders_assign", "reminders_early_reminder", "reminders_messaging_contact",
                    "reminders_attachment_add",
                ]
            ),
            Step(engineTool: "remctl_workspace_mutate", replacements: ["reminders_attachment_add"]),
            Step(engineTool: "remctl_export_attachment", replacements: ["reminders_attachments"]),
        ],
        // M5: manual order. The workspace mutation tool's move kind becomes reminders_move;
        // its other kinds were covered by the M3 and M4 tools.
        5: [
            Step(engineTool: "remctl_workspace_mutate", replacements: ["reminders_move"])
        ],
    ]

    /// The newest step.
    static var latest: Int { steps.keys.max() ?? 0 }

    /// The switches after the steps from `version` up to the newest, and what moved. Pure.
    static func apply(from version: Int, to disabled: Set<String>) -> (disabled: Set<String>, moved: [Move]) {
        var result = disabled
        var moved: [Move] = []
        guard version < latest else { return (result, moved) }
        for number in (version + 1) ... latest {
            for step in steps[number] ?? [] where disabled.contains(step.engineTool) {
                for tool in step.replacements where !result.contains(tool) {
                    result.insert(tool)
                    moved.append(Move(tool: tool, because: step.engineTool))
                }
            }
        }
        return (result, moved)
    }

    /// The note for what moved, one line per tool, or nothing when nothing moved.
    static func note(for moved: [Move]) -> [String] {
        moved.map { "\($0.tool) starts off, because \($0.because) was off." }
    }

    /// Runs the steps that haven't run, once. Returns what moved.
    @discardableResult
    static func migrate(defaults: UserDefaults = .standard) -> [Move] {
        let version = defaults.integer(forKey: versionKey)
        guard version < latest else { return [] }
        let stored =
            defaults.data(forKey: disabledToolsKey)
            .flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
        let outcome = apply(from: version, to: stored)
        if outcome.disabled != stored, let data = try? JSONEncoder().encode(outcome.disabled) {
            defaults.set(data, forKey: disabledToolsKey)
        }
        let lines = note(for: outcome.moved)
        if !lines.isEmpty {
            let kept = defaults.stringArray(forKey: noteKey) ?? []
            defaults.set(kept + lines, forKey: noteKey)
        }
        defaults.set(latest, forKey: versionKey)
        return outcome.moved
    }

    /// The note that Settings shows, if any.
    static func pendingNote(defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: noteKey) ?? []
    }

    static func dismissNote(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: noteKey)
    }
}
