import Foundation
import XCTest

/// The move of per-tool switches that goes with each step of replacing the Reminders engine.
/// It runs against a throwaway `UserDefaults` suite and never touches Reminders.
final class RemindersMigrationTests: XCTestCase {
    private func defaults(off: Set<String>) throws -> UserDefaults {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "RemindersMigrationTests.\(UUID().uuidString)"))
        if !off.isEmpty { defaults.set(try JSONEncoder().encode(off), forKey: RemindersMigration.disabledToolsKey) }
        return defaults
    }

    private func off(in defaults: UserDefaults) throws -> Set<String> {
        let data = defaults.data(forKey: RemindersMigration.disabledToolsKey)
        return try data.map { try JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
    }

    func testANewToolStartsOffWhenTheEngineToolItReplacesWasOff() throws {
        let defaults = try defaults(off: ["remctl_get_list"])
        let moved = RemindersMigration.migrate(defaults: defaults)
        XCTAssertEqual(moved, [.init(tool: "reminders_sharees", because: "remctl_get_list")])
        XCTAssertEqual(try off(in: defaults), ["remctl_get_list", "reminders_sharees"])
    }

    func testTheCommandToolsGovernPinningAndTheListIcons() throws {
        let run = try defaults(off: ["remctl_run"])
        RemindersMigration.migrate(defaults: run)
        XCTAssertEqual(try off(in: run), ["remctl_run", "reminders_list_pin"])
        let read = try defaults(off: ["remctl_read"])
        RemindersMigration.migrate(defaults: read)
        XCTAssertEqual(
            try off(in: read),
            ["remctl_read", "reminders_sharees", "reminders_list_icons", "reminders_urgent"]
        )
    }

    func testTheViewsStartOffWhenTheEngineViewsWereOff() throws {
        let flagged = try defaults(off: ["remctl_flagged"])
        XCTAssertEqual(
            RemindersMigration.migrate(defaults: flagged),
            [.init(tool: "reminders_flagged", because: "remctl_flagged")]
        )
        XCTAssertEqual(try off(in: flagged), ["remctl_flagged", "reminders_flagged"])
        // The step runs after M1's, so a switch already off for M1's tools is left as it is.
        let outcome = RemindersMigration.apply(from: 1, to: ["remctl_flagged", "remctl_read"])
        XCTAssertEqual(
            outcome.moved,
            [
                .init(tool: "reminders_flagged", because: "remctl_flagged"),
                .init(tool: "reminders_urgent", because: "remctl_read"),
            ]
        )
    }

    func testAssignmentAndAttachmentsStartOffWhenTheirEngineToolsWereOff() throws {
        let outcome = RemindersMigration.apply(from: 2, to: ["remctl_update_reminder", "remctl_export_attachment"])
        XCTAssertEqual(
            outcome.moved,
            [
                .init(tool: "reminders_assign", because: "remctl_update_reminder"),
                .init(tool: "reminders_early_reminder", because: "remctl_update_reminder"),
                .init(tool: "reminders_messaging_contact", because: "remctl_update_reminder"),
                .init(tool: "reminders_attachment_add", because: "remctl_update_reminder"),
                .init(tool: "reminders_attachments", because: "remctl_export_attachment"),
            ]
        )
        XCTAssertTrue(outcome.disabled.contains("reminders_attachment_add"))
        // The workspace mutation tool also governs image attachments and, since M5, order moves.
        let mutated = RemindersMigration.apply(from: 2, to: ["remctl_workspace_mutate"])
        XCTAssertEqual(
            mutated.moved,
            [
                .init(tool: "reminders_attachment_add", because: "remctl_workspace_mutate"),
                .init(tool: "reminders_move", because: "remctl_workspace_mutate"),
            ]
        )
    }

    func testMovesStartOffWhenTheWorkspaceMutationToolWasOff() throws {
        let outcome = RemindersMigration.apply(from: 4, to: ["remctl_workspace_mutate"])
        XCTAssertEqual(outcome.moved, [.init(tool: "reminders_move", because: "remctl_workspace_mutate")])
    }

    func testNothingMovesWhenTheEngineToolsWereOn() throws {
        let defaults = try defaults(off: ["reminders_delete"])
        XCTAssertEqual(RemindersMigration.migrate(defaults: defaults), [])
        XCTAssertEqual(try off(in: defaults), ["reminders_delete"])
        XCTAssertTrue(RemindersMigration.pendingNote(defaults: defaults).isEmpty)
    }

    func testItNeverTurnsAnythingOn() throws {
        let start: Set<String> = [
            "remctl_run", "remctl_read", "reminders_sharees", "reminders_lists", "reminders_create",
        ]
        let defaults = try defaults(off: start)
        RemindersMigration.migrate(defaults: defaults)
        XCTAssertTrue(try off(in: defaults).isSuperset(of: start))
        // Every other tool keeps the state it had.
        XCTAssertFalse(try off(in: defaults).contains("reminders_update"))
    }

    func testExistingNativeSwitchesAreLeftAlone() throws {
        // The engine's list tools were off, but the native list tools already existed: they keep their own switches.
        let defaults = try defaults(off: ["remctl_lists", "remctl_create_list", "remctl_update_list"])
        XCTAssertEqual(RemindersMigration.migrate(defaults: defaults), [])
        XCTAssertEqual(try off(in: defaults), ["remctl_lists", "remctl_create_list", "remctl_update_list"])
    }

    func testItRunsOnceSoAToolTheUserTurnsBackOnStaysOn() throws {
        let defaults = try defaults(off: ["remctl_run"])
        RemindersMigration.migrate(defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: RemindersMigration.versionKey), RemindersMigration.latest)
        // The person turns the new tool on.
        defaults.set(try JSONEncoder().encode(Set(["remctl_run"])), forKey: RemindersMigration.disabledToolsKey)
        XCTAssertEqual(RemindersMigration.migrate(defaults: defaults), [])
        XCTAssertEqual(try off(in: defaults), ["remctl_run"])
    }

    func testTheNoteListsWhatMovedUntilItIsDismissed() throws {
        let defaults = try defaults(off: ["remctl_get_list", "remctl_run"])
        RemindersMigration.migrate(defaults: defaults)
        let note = RemindersMigration.pendingNote(defaults: defaults)
        XCTAssertEqual(
            Set(note),
            [
                "reminders_sharees starts off, because remctl_get_list was off.",
                "reminders_list_pin starts off, because remctl_run was off.",
            ]
        )
        RemindersMigration.dismissNote(defaults: defaults)
        XCTAssertTrue(RemindersMigration.pendingNote(defaults: defaults).isEmpty)
    }

    func testAStepThatWasAlreadyDoneIsNotDoneAgain() throws {
        let moved = RemindersMigration.apply(from: RemindersMigration.latest, to: ["remctl_run"]).moved
        XCTAssertEqual(moved, [])
        let outcome = RemindersMigration.apply(from: 0, to: ["remctl_run"])
        XCTAssertEqual(outcome.disabled, ["remctl_run", "reminders_list_pin"])
    }

    func testEveryNewToolNamedInAStepIsARealNativeTool() {
        let native = Set(RemindersService().tools.map(\.name))
        for (number, steps) in RemindersMigration.steps {
            for step in steps {
                XCTAssertTrue(step.engineTool.hasPrefix("remctl_"), "step \(number) \(step.engineTool)")
                for tool in step.replacements {
                    XCTAssertTrue(native.contains(tool), "step \(number) names \(tool), which is not a Reminders tool")
                }
            }
        }
    }
}
