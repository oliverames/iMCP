import Foundation
import MCP
import XCTest

final class EngineTests: XCTestCase {

    // MARK: - Tool name migration

    func testSwitchedOffToolsFollowTheirNewNamesOnce() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let stored: Set<String> = ["remctl_today", "notesctl_search", "mailctl_draft_create", "reminders_update"]
        defaults.set(try JSONEncoder().encode(stored), forKey: ToolNameMigration.disabledToolsKey)
        let moved = ToolNameMigration.migrateDisabledTools(defaults: defaults)
        XCTAssertEqual(
            moved,
            [
                "remctl_today": "reminders_today_numbered",
                "notesctl_search": "notes_search",
                "mailctl_draft_create": "mail_draft_create",
            ]
        )
        let data = try XCTUnwrap(defaults.data(forKey: ToolNameMigration.disabledToolsKey))
        let disabled = try JSONDecoder().decode(Set<String>.self, from: data)
        XCTAssertEqual(
            disabled,
            ["reminders_today_numbered", "notes_search", "mail_draft_create", "reminders_update"]
        )
        XCTAssertEqual(ToolNameMigration.migrateDisabledTools(defaults: defaults), [:])
        let again = try XCTUnwrap(defaults.data(forKey: ToolNameMigration.disabledToolsKey))
        XCTAssertEqual(try JSONDecoder().decode(Set<String>.self, from: again), disabled)
        XCTAssertEqual(
            ToolNameMigration.renaming(ToolNameMigration.renaming(stored)),
            ToolNameMigration.renaming(stored)
        )
        XCTAssertTrue(Set(ToolNameMigration.renames.keys).isDisjoint(with: ToolNameMigration.renames.values))
        XCTAssertEqual(ToolNameMigration.currentName(for: "reminders_today"), "reminders_today")
        let fresh = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        XCTAssertEqual(ToolNameMigration.migrateDisabledTools(defaults: fresh), [:])
        XCTAssertNil(fresh.data(forKey: ToolNameMigration.disabledToolsKey))
    }

    func testTheToolNameMigrationCoversEveryRetiredEngineName() {
        let renames = ToolNameMigration.renames
        XCTAssertEqual(renames.count, 125)
        XCTAssertEqual(renames.filter { $0.key.hasPrefix("remctl_") }.count, 29)
        XCTAssertEqual(renames.filter { $0.key.hasPrefix("notesctl_") }.count, 55)
        XCTAssertEqual(renames.filter { $0.key.hasPrefix("mailctl_") }.count, 41)
        XCTAssertEqual(
            Set(renames.values.filter { $0.hasPrefix("reminders_") }),
            Set(EngineCatalog.retiredRemindersTools.keys)
        )
        XCTAssertEqual(
            Set(renames.values.filter { $0.hasPrefix("notes_") }),
            Set(EngineCatalog.retiredNotesTools.keys)
        )
        XCTAssertTrue(Set(EngineCatalog.retiredMailTools.keys).isSubset(of: Set(renames.values)))
    }

    func testToolPermissionsCarryTheirToolsOverFormerNamesWhenMigrated() {
        let tool = Tool(
            name: "reminders_today_numbered",
            description: "",
            inputSchema: .object(properties: [:]),
            annotations: .init(readOnlyHint: true)
        ) { _ in "" }
        let migrated = ToolPermissions.custom(["remctl_today", "notes_search"]).renamingTools()
        XCTAssertEqual(migrated, .custom(["reminders_today_numbered", "notes_search"]))
        XCTAssertTrue(migrated.allows(tool))
        XCTAssertFalse(ToolPermissions.custom(["remctl_upcoming"]).renamingTools().allows(tool))
        XCTAssertFalse(ToolPermissions.custom(["remctl_today"]).allows(tool))
    }

    func testRemindersShowIsPartOfTheServiceWithoutTheEngine() throws {
        let names = Set(RemindersService().tools.map(\.name))
        XCTAssertTrue(names.contains("reminders_show"))
    }

    // MARK: - Retired & unavailable tools

    func testNotesDeleteFolderIsRefusedWithHelpfulGuidance() {
        let catalog = EngineCatalog()
        let refusal = catalog.engineGatedRefusal(for: "notes_delete_folder")
        XCTAssertNotNil(refusal)
        XCTAssertTrue(refusal?.contains("Delete the folder in the Notes app") == true)
    }

    func testTheEngineGateRefusesNoOtherTool() {
        let catalog = EngineCatalog()
        for tool in ["notes_create_folder", "notes_create_smart_folder", "notes_delete_smart_folder", "notes_status"] {
            XCTAssertNil(catalog.engineGatedRefusal(for: tool), tool)
        }
    }

    func testARetiredToolStillRefusesThroughRetirementAndNotTheEngineGate() {
        let catalog = EngineCatalog()
        XCTAssertEqual(
            catalog.retirementRefusal(for: "notes_doctor"),
            "notes_doctor was retired. Use notes_status instead."
        )
        XCTAssertNil(catalog.engineGatedRefusal(for: "notes_doctor"))
        XCTAssertNil(catalog.retirementRefusal(for: "notes_delete_folder"))
    }

    func testReminderListsAreHiddenOnlyWhenTheSelectionHidesOne() throws {
        let suite = "EngineTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var store = CalendarSelectionStore.reminderLists
        store.defaults = defaults
        XCTAssertFalse(store.selection.hidesAnything)
        var selection = CalendarSelection()
        selection.setSelected(false, for: "L1")
        store.selection = selection
        XCTAssertTrue(store.selection.hidesAnything)
    }

    func testShowReminderRefusesWhileAListIsHiddenAndOpensOtherwise() async throws {
        let suite = "EngineTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let link: Value = ["link": "x-apple-reminderkit://REMCDReminder/11111111-1111-4111-8111-111111111111"]

        let opened = OpenedLinks()
        let tool = RemindersShow.make(defaults: defaults) { url in
            await opened.add(url)
            return true
        }
        _ = try await tool.callAsFunction(link.objectValue ?? [:])
        let afterShared = await opened.count
        XCTAssertEqual(afterShared, 1)

        var store = CalendarSelectionStore.reminderLists
        store.defaults = defaults
        var selection = CalendarSelection()
        selection.setSelected(false, for: "L1")
        store.selection = selection
        do {
            _ = try await tool.callAsFunction(link.objectValue ?? [:])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, "lists_unchecked")
        }
        let afterHidden = await opened.count
        XCTAssertEqual(afterHidden, 1)
    }

    func testMigrateDisabledToolsSettlesHubSettingsStateWithoutBumpingStamp() throws {
        let suite = "EngineTests.hubSettle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacyTools = try JSONEncoder().encode(Set(["mailctl_draft_create"]))
        defaults.set(legacyTools, forKey: ToolNameMigration.disabledToolsKey)
        var hubState = HubSettingsState()
        hubState.values[ToolNameMigration.disabledToolsKey] = .some(SyncedSettings.encode(legacyTools))
        hubState.stamps[ToolNameMigration.disabledToolsKey] = 1_000
        defaults.set(try JSONEncoder().encode(hubState), forKey: HubSettingsState.defaultsKey)

        let moved = ToolNameMigration.migrateDisabledTools(defaults: defaults)
        XCTAssertEqual(moved, ["mailctl_draft_create": "mail_draft_create"])

        let settledData = try XCTUnwrap(defaults.data(forKey: HubSettingsState.defaultsKey))
        var settled = try JSONDecoder().decode(HubSettingsState.self, from: settledData)
        XCTAssertEqual(settled.stamps[ToolNameMigration.disabledToolsKey], 1_000)
        XCTAssertTrue(settled.unsent.isEmpty)

        let currentLocal = try XCTUnwrap(defaults.data(forKey: ToolNameMigration.disabledToolsKey))
        settled.recordLocal(
            [ToolNameMigration.disabledToolsKey: SyncedSettings.encode(currentLocal)],
            now: 5_000,
            firstStamp: 1
        )
        XCTAssertEqual(settled.stamps[ToolNameMigration.disabledToolsKey], 1_000)
        XCTAssertTrue(settled.unsent.isEmpty)
    }
}

private actor OpenedLinks {
    private var urls: [URL] = []
    var count: Int { urls.count }
    func add(_ url: URL) { urls.append(url) }
}
