import Foundation
import MCP
import XCTest

/// These tests use a private `UserDefaults` suite and fake services; they change no real data.
final class ServiceWritesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ServiceWritesTests.\(UUID().uuidString)"
        defaults = TestDefaults.suite(named: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// A service with one read tool, one tool that says it writes,
    /// and one that doesn't say either way, which MCP treats as a write.
    private final class FakeService: Service, @unchecked Sendable {
        let writesEnabledByDefault: Bool
        let ran = OSAllocatedCounter()

        init(writesEnabledByDefault: Bool) {
            self.writesEnabledByDefault = writesEnabledByDefault
        }

        var tools: [Tool] {
            Tool(
                name: "fake_read",
                description: "Reads",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(readOnlyHint: true, openWorldHint: false)
            ) { _ in
                self.ran.increment()
                return "read"
            }
            Tool(
                name: "fake_write",
                description: "Writes",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)
            ) { _ in
                self.ran.increment()
                return "wrote"
            }
            Tool(
                name: "fake_unmarked",
                description: "Doesn't say",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(destructiveHint: true, openWorldHint: false)
            ) { _ in
                self.ran.increment()
                return "wrote"
            }
        }
    }

    private func listed(_ service: FakeService) -> Set<String> {
        Set(service.listedTools(defaults: defaults).map(\.name))
    }

    // MARK: - Classification

    func testAToolThatDoesNotSayItOnlyReadsIsAWrite() {
        let service = FakeService(writesEnabledByDefault: true)
        XCTAssertEqual(service.writeToolNames, ["fake_write", "fake_unmarked"])
        XCTAssertTrue(service.hasWriteTools)
    }

    func testShippedServicesClassifyTheirWriteTools() {
        XCTAssertEqual(
            MusicService.shared.writeToolNames,
            MusicPlaylistWrites.toolNames.union(["music_control"])
        )
        XCTAssertEqual(
            MailService.shared.writeToolNames,
            [
                "mail_compose", "mail_draft_create", "mail_forward_draft", "mail_reply_draft",
                "mail_messages_archive", "mail_messages_move", "mail_messages_flag",
                "mail_messages_mark_read", "mail_messages_open", "mail_mailboxes_create",
                "mail_rule_set_enabled", "mail_template_save", "mail_template_delete",
            ]
        )
    }

    // MARK: - Defaults

    func testServicesThatAlreadyHadWritesStartWithThemOn() {
        XCTAssertTrue(MusicService.shared.writesEnabledByDefault)
        XCTAssertTrue(MailService.shared.writesEnabledByDefault)
        XCTAssertTrue(MusicService.shared.areWritesEnabled(defaults: defaults))
    }

    func testANewServiceWithWritesStartsWithThemOff() {
        let service = FakeService(writesEnabledByDefault: false)
        XCTAssertFalse(service.areWritesEnabled(defaults: defaults))
        XCTAssertEqual(listed(service), ["fake_read"])
    }

    func testAChoiceOverridesTheDefaultEitherWay() {
        let off = FakeService(writesEnabledByDefault: true)
        ServiceWrites.setEnabled(false, serviceID: off.serviceID, defaults: defaults)
        XCTAssertFalse(off.areWritesEnabled(defaults: defaults))

        defaults.removePersistentDomain(forName: suiteName)
        let on = FakeService(writesEnabledByDefault: false)
        ServiceWrites.setEnabled(true, serviceID: on.serviceID, defaults: defaults)
        XCTAssertTrue(on.areWritesEnabled(defaults: defaults))
    }

    // MARK: - Listing and refusing

    func testListingHidesWriteToolsWhileOffAndShowsThemWhenOn() {
        let service = FakeService(writesEnabledByDefault: false)
        XCTAssertFalse(service.isToolListed("fake_write", defaults: defaults))
        XCTAssertFalse(service.isToolListed("fake_unmarked", defaults: defaults))
        XCTAssertTrue(service.isToolListed("fake_read", defaults: defaults))

        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        XCTAssertEqual(listed(service), ["fake_read", "fake_write", "fake_unmarked"])
    }

    func testCallsToWriteToolsAreRefusedWhileOffAndChangeNothing() async throws {
        let service = FakeService(writesEnabledByDefault: false)
        for name in ["fake_write", "fake_unmarked"] {
            do {
                _ = try await service.call(tool: name, with: [:], defaults: defaults)
                XCTFail("\(name) ran while writes were off")
            } catch {
                XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: name))
                XCTAssertTrue("\(error)".contains("Allow tools that make changes"))
            }
        }
        XCTAssertEqual(service.ran.value, 0)

        let value = try await service.call(tool: "fake_read", with: [:], defaults: defaults)
        XCTAssertEqual(value, "read")
        XCTAssertEqual(service.ran.value, 1)
    }

    func testCallsRunOnceWritesAreOnAndStopWhenTurnedOffAgain() async throws {
        let service = FakeService(writesEnabledByDefault: false)
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        let value = try await service.call(tool: "fake_write", with: [:], defaults: defaults)
        XCTAssertEqual(value, "wrote")

        ServiceWrites.setEnabled(false, serviceID: service.serviceID, defaults: defaults)
        do {
            _ = try await service.call(tool: "fake_write", with: [:], defaults: defaults)
            XCTFail("ran after writes were turned off")
        } catch {
            XCTAssertTrue(error is WritesDisabledError)
        }
    }

    func testAnUnknownToolStillGetsNoAnswer() async throws {
        let service = FakeService(writesEnabledByDefault: false)
        let value = try await service.call(tool: "nope", with: [:], defaults: defaults)
        XCTAssertNil(value)
    }

    func testSettingsAreKeptPerService() {
        let a = FakeService(writesEnabledByDefault: false)
        ServiceWrites.setEnabled(true, serviceID: "OtherService", defaults: defaults)
        XCTAssertFalse(a.areWritesEnabled(defaults: defaults))
        XCTAssertEqual(ServiceWrites.settingKey(forService: "NotesService"), "writesEnabled.NotesService")
    }

    // MARK: - Migration

    private var notesKey: String { ServiceWrites.settingKey(forService: ServiceWrites.notesServiceID) }

    func testTheOldNotesSettingMovesToTheNewKey() {
        defaults.set(true, forKey: ServiceWrites.legacyNotesKey)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: notesKey) as? Bool, true)
        XCTAssertNil(defaults.object(forKey: ServiceWrites.legacyNotesKey))
    }

    func testAnOldOffChoiceStaysOff() {
        defaults.set(false, forKey: ServiceWrites.legacyNotesKey)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: notesKey) as? Bool, false)
    }

    func testMigrationKeepsAChoiceAlreadyMadeUnderTheNewKey() {
        defaults.set(false, forKey: notesKey)
        defaults.set(true, forKey: ServiceWrites.legacyNotesKey)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: notesKey) as? Bool, false)
        XCTAssertNil(defaults.object(forKey: ServiceWrites.legacyNotesKey))
    }

    func testMigrationWithNothingToMoveSetsNothing() {
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: notesKey))
    }

    func testMigratingTwiceChangesNothingMore() {
        defaults.set(true, forKey: ServiceWrites.legacyNotesKey)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        ServiceWrites.setEnabled(false, serviceID: ServiceWrites.notesServiceID, defaults: defaults)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: notesKey) as? Bool, false)
    }

    // MARK: - Settings pane

    func testSettingsPutsReadToolsAndWriteToolsInTheirOwnSections() {
        let sections = ServiceToolSections(tools: FakeService(writesEnabledByDefault: true).tools)
        XCTAssertEqual(sections.readTools.map(\.name), ["fake_read"])
        XCTAssertEqual(sections.writeTools.map(\.name), ["fake_write", "fake_unmarked"])
        XCTAssertEqual(sections.readToolsHeader, "Read-Only Tools")
    }

    func testAServiceWithOnlyOneKindOfToolHasOneSection() {
        let reads = ServiceToolSections(tools: FakeService(writesEnabledByDefault: true).tools.filter { !$0.isWrite })
        XCTAssertEqual(reads.readTools.map(\.name), ["fake_read"])
        XCTAssertTrue(reads.writeTools.isEmpty)
        // Without write tools, "Read-Only" says nothing, so the section is just "Tools".
        XCTAssertEqual(reads.readToolsHeader, "Tools")

        let writes = ServiceToolSections(tools: FakeService(writesEnabledByDefault: true).tools.filter(\.isWrite))
        XCTAssertTrue(writes.readTools.isEmpty)
        XCTAssertEqual(writes.writeTools.map(\.name), ["fake_write", "fake_unmarked"])
    }

    func testAllowWritesIsDimmedWithItsStoredStateWhileTheServiceIsOff() {
        XCTAssertEqual(
            ToolSwitchState.allowWrites(isServiceOn: false, areWritesEnabled: true),
            ToolSwitchState(isOn: true, isEnabled: false)
        )
        XCTAssertEqual(
            ToolSwitchState.allowWrites(isServiceOn: false, areWritesEnabled: false),
            ToolSwitchState(isOn: false, isEnabled: false)
        )
        XCTAssertEqual(
            ToolSwitchState.allowWrites(isServiceOn: true, areWritesEnabled: true),
            ToolSwitchState(isOn: true, isEnabled: true)
        )
        XCTAssertEqual(
            ToolSwitchState.allowWrites(isServiceOn: true, areWritesEnabled: false),
            ToolSwitchState(isOn: false, isEnabled: true)
        )
    }

    func testAWriteToolShowsNoSwitchWhileWritesAreOff() {
        for isServiceOn in [false, true] {
            for isToolEnabled in [false, true] {
                XCTAssertEqual(
                    ToolSwitchState.tool(
                        isWrite: true,
                        isToolEnabled: isToolEnabled,
                        isServiceOn: isServiceOn,
                        areWritesEnabled: false
                    ),
                    // The stored setting is kept for when writes come back on.
                    ToolSwitchState(isOn: isToolEnabled, isEnabled: false, showsSwitch: false)
                )
            }
        }
    }

    func testAWriteToolShowsItsOwnSwitchWhileWritesAreOn() {
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: true, isToolEnabled: true, isServiceOn: true, areWritesEnabled: true),
            ToolSwitchState(isOn: true, isEnabled: true)
        )
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: true, isToolEnabled: false, isServiceOn: true, areWritesEnabled: true),
            ToolSwitchState(isOn: false, isEnabled: true)
        )
        // While the service is off, the row is dimmed but keeps its switch.
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: true, isToolEnabled: true, isServiceOn: false, areWritesEnabled: true),
            ToolSwitchState(isOn: true, isEnabled: false)
        )
    }

    func testAReadToolDoesNotDependOnWrites() {
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: false, isToolEnabled: true, isServiceOn: true, areWritesEnabled: false),
            ToolSwitchState(isOn: true, isEnabled: true)
        )
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: false, isToolEnabled: true, isServiceOn: false, areWritesEnabled: false),
            ToolSwitchState(isOn: true, isEnabled: false)
        )
    }

    /// The server lists a tool when its service is on, `listedTools` includes it, and it isn't turned off.
    /// For every combination of the three switches, a tool's row in Settings is enabled with its switch on exactly then.
    func testEachToolSwitchShowsWhatClientsAreOffered() {
        let service = FakeService(writesEnabledByDefault: false)
        for isServiceOn in [false, true] {
            for areWritesEnabled in [false, true] {
                ServiceWrites.setEnabled(areWritesEnabled, serviceID: service.serviceID, defaults: defaults)
                for tool in service.tools {
                    for isToolEnabled in [false, true] {
                        let state = ToolSwitchState.tool(
                            isWrite: tool.isWrite,
                            isToolEnabled: isToolEnabled,
                            isServiceOn: isServiceOn,
                            areWritesEnabled: service.areWritesEnabled(defaults: defaults)
                        )
                        let isOffered =
                            isServiceOn && isToolEnabled && service.isToolListed(tool.name, defaults: defaults)
                        XCTAssertEqual(
                            state.isAvailable,
                            isOffered,
                            "\(tool.name), service \(isServiceOn), writes \(areWritesEnabled), tool \(isToolEnabled)"
                        )
                    }
                }
            }
        }
    }
}

/// A counter that a `Sendable` tool closure can bump.
final class OSAllocatedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
    func decrement() { lock.withLock { count -= 1 } }
    func raise(to value: Int) { lock.withLock { count = max(count, value) } }
}

/// These tests encode a fake tool; they change no real data.
final class ToolDefinitionTests: XCTestCase {
    private let tool = Tool(
        name: "fake_write",
        description: "Writes a thing.",
        inputSchema: .object(
            properties: ["path": .string(description: "A/B path")],
            required: ["path"],
            additionalProperties: false
        ),
        annotations: .init(title: "Write a Thing", readOnlyHint: false, destructiveHint: true)
    ) { _ in "wrote" }

    func testTheDefinitionIsTheListedToolAsPrettyJSONWithSortedKeys() throws {
        let json = try tool.definitionJSON()

        // The same value that the server lists.
        let listed = try JSONEncoder().encode(try tool.listing())
        XCTAssertEqual(
            try JSONDecoder().decode(Value.self, from: Data(json.utf8)),
            try JSONDecoder().decode(Value.self, from: listed)
        )

        // Clients show the top-level title in place of the name.
        XCTAssertEqual(try tool.listing().title, "Write a Thing")
        XCTAssertTrue(json.contains("\n"))
        XCTAssertTrue(json.contains("A/B path"), "slashes aren't escaped")
        let keys = ["annotations", "description", "inputSchema", "name"]
        let positions = keys.map { json.range(of: "\"\($0)\"")!.lowerBound }
        XCTAssertEqual(positions, positions.sorted())
        XCTAssertTrue(json.contains("\"title\" : \"Write a Thing\""))
    }

    func testClientsReadAnErrorsMessageNotItsSwiftDescription() {
        XCTAssertEqual(
            ToolErrorText.message(for: CalendarSelectionError.notShared("Groceries", kind: .reminderList)),
            CalendarSelectionError.notShared("Groceries", kind: .reminderList).errorDescription
        )
        XCTAssertFalse(
            ToolErrorText.message(for: CalendarSelectionError.notShared("Groceries", kind: .reminderList))
                .contains("SelectionKind")
        )
        XCTAssertEqual(
            ToolErrorText.message(for: WritesDisabledError(tool: "x")),
            WritesDisabledError(tool: "x").description
        )
        struct Plain: Error {}
        XCTAssertEqual(ToolErrorText.message(for: Plain()), "Plain()")
    }
}

/// "Show cards only for changes" leaves the widget off tools that only read, and keeps it on the rest.
final class ResultCardsTests: XCTestCase {
    private let suiteName = "ResultCardsTests.\(UUID().uuidString)"
    private lazy var defaults: UserDefaults = TestDefaults.suite(named: suiteName)!

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func tool(_ name: String, readOnly: Bool?, meta: [String: Value]? = nil) -> Tool {
        Tool(
            name: name,
            description: name,
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(readOnlyHint: readOnly),
            meta: meta
        ) { _ in "ok" }
    }

    private func hasWidget(_ tool: Tool) throws -> Bool {
        let fields = try AppWidget.listing(of: tool)._meta?.fields ?? [:]
        return fields["ui"] != nil || fields["ui/resourceUri"] != nil || fields["openai/outputTemplate"] != nil
    }

    func testOnlyChangesTheCardDrawsGetACard() throws {
        XCTAssertFalse(try hasWidget(tool("messages_fetch", readOnly: true)))
        // A tool's own widget, as Notes and Calendar reads carry, goes too.
        XCTAssertFalse(try hasWidget(tool("notes_get", readOnly: true, meta: AppWidget.view.toolMeta(kind: "note"))))
        XCTAssertTrue(try hasWidget(tool("messages_send", readOnly: false)))
        XCTAssertTrue(try hasWidget(tool("notes_create", readOnly: false)))
        // A tool that doesn't say it only reads counts as a change.
        XCTAssertTrue(try hasWidget(tool("unmarked", readOnly: nil, meta: AppWidget.view.toolMeta(kind: "note"))))
        // A change that the card could only list as fields comes back as text.
        XCTAssertFalse(try hasWidget(tool("example_change", readOnly: false)))
        XCTAssertFalse(try hasWidget(tool("unmarked", readOnly: nil)))
        // A change named in kind(forTool:) gets a card that says what it did.
        XCTAssertTrue(try hasWidget(tool("files_write", readOnly: false)))
        // Opening or showing something on the Mac leaves nothing to check.
        for routine in ["safari_open_url", "notes_show", "reminders_show", "utilities_beep", "notes_sync_nudge"] {
            XCTAssertFalse(try hasWidget(tool(routine, readOnly: false)), routine)
        }
    }

    func testACallThatChangesNothingGetsNoCard() {
        let move = tool("notes_batch_move", readOnly: false)
        XCTAssertEqual(AppWidget.resultMeta(for: move)?.fields[AppWidget.viewKey], .string("done:Notes Moved"))
        // A dry run, or a read action of a tool that also writes.
        let unchanged = AppWidget.resultMeta(for: move, changed: false)
        XCTAssertEqual(unchanged?.fields[AppWidget.viewKey], .string(AppWidget.hiddenKind))
        XCTAssertTrue(AppWidget.asksForDryRun(["dryRun": true]))
        XCTAssertTrue(AppWidget.asksForDryRun(["dry_run": true]))
        XCTAssertFalse(AppWidget.asksForDryRun(["dryRun": false, "ids": ["a"]]))

        let checklist = tool("notes_checklist", readOnly: false)
        let hidden = AppWidget.resultMeta(for: checklist, viewData: [AppWidget.hideCardKey: true])
        XCTAssertEqual(hidden?.fields[AppWidget.viewKey], .string(AppWidget.hiddenKind))
        let shown = AppWidget.resultMeta(for: checklist, viewData: ["note": ["title": "T"]])
        XCTAssertEqual(shown?.fields[AppWidget.viewKey], .string("note"))
        XCTAssertNil(shown?.fields[AppWidget.viewDataKey]?.objectValue?[AppWidget.hideCardKey])
    }

    func testAFailedChangeGetsACardThatSaysSoAndAFailedReadGetsNone() {
        let move = Tool(
            name: "notes_batch_move",
            description: "move",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(title: "Move Notes", readOnlyHint: false)
        ) { _ in "ok" }
        let failed = AppWidget.failureMeta(for: move)
        XCTAssertEqual(failed?.fields[AppWidget.viewKey], .string(AppWidget.failedKind))
        XCTAssertEqual(failed?.fields[AppWidget.viewDataKey]?.objectValue?["title"], .string("Move Notes"))
        XCTAssertEqual(
            AppWidget.failureMeta(for: move, changed: false)?.fields[AppWidget.viewKey],
            .string(AppWidget.hiddenKind)
        )
        XCTAssertNil(AppWidget.failureMeta(for: tool("notes_get", readOnly: true)))
    }

    func testNativeMailAndNotesSpellingsGetTheirCards() {
        let expected: [String: String?] = [
            "mail_messages_flagged": "mail-list",
            "mail_messages_urgent": "mail-list",
            "mail_messages_follow_up": "mail-list",
            "mail_messages_headers": "mail-message",
            "mail_messages_body": "mail-message",
            "mail_messages_links": "mail-message",
            "mail_messages_attachments": "mail-message",
            "mail_messages_unsubscribe_info": "mail-message",
            "mail_messages_archive": "mail-change",
            "mail_messages_move": "mail-change",
            "mail_messages_flag": "mail-change",
            "mail_messages_mark_read": "mail-change",
            "mail_accounts_list": "mail-accounts",
            "mail_store_stats": "mail-stats",
            "mail_mailboxes_create": "done:Mailbox Created",
            "mail_rules_list": "collection:Rules",
            "mail_signatures_list": "collection:Signatures",
            "mail_smart_mailboxes_list": "collection:Smart Mailboxes",
            "mail_templates_list": "collection:Templates",
            "mail_status": "mail-checks",
            "notes_query_workspace": "notes-list",
            "notes_mutate_workspace": "done:Change Applied",
            "notes_list_saved_searches": "collection:Saved Searches",
            "notes_save_saved_search": "done:Search Saved",
            "notes_delete_saved_search": "done:Saved Search Deleted",
            "notes_list_templates": "collection:Templates",
            "notes_template": "collection:Template",
            "notes_save_template": "done:Template Saved",
            "notes_delete_template": "done:Template Deleted",
            "notes_create_smart_folder": "done:Smart Folder Created",
            "notes_delete_smart_folder": "done:Smart Folder Deleted",
            "notes_sync_nudge": "auto",
            "notes_sync_push": "auto",
            "notes_native_tags": "note",
            "notes_tags": "collection:Tags",
            "photos_albums_list": "auto",
            "photo_image_fetch": nil,
            "photos_contact_sheet": nil,
            "notes_attachment_image": nil,
        ]
        for (name, kind) in expected {
            XCTAssertEqual(AppWidget.kind(forTool: name), kind, name)
        }
        XCTAssertTrue(NoteCard.readBackTools.contains("notes_native_tags"))
        XCTAssertFalse(NoteCard.readBackTools.contains("notes_tags"))
    }

    func testRetiredEngineNamesGetNoCardOfTheirOwn() {
        // Retired engine tools are refused by EngineCatalog and never listed, so no widget config
        // can resolve them; a stray one gets the generic field list, never another tool's card.
        let retired = Set(EngineCatalog.retiredRemindersTools.keys)
            .union(EngineCatalog.retiredNotesTools.keys)
            .union(EngineCatalog.retiredMailTools.keys)
        for name in retired {
            XCTAssertEqual(AppWidget.kind(forTool: name), "auto", name)
        }
        // Their native replacements keep their own kinds.
        XCTAssertEqual(AppWidget.kind(forTool: "mail_status"), "mail-checks")
        XCTAssertNil(AppWidget.kind(forTool: "notes_attachment_image"))
    }

    func testNotesDryRunWriteClassificationCoversOrganizeToolsAndFailsClosedOnConflicts() {
        for tool in NotesOrganizeTools.dryRunWriteToolNames {
            XCTAssertFalse(NotesPrivate.isWrite(tool: tool, arguments: ["dryRun": true]), tool)
            XCTAssertFalse(NotesPrivate.isWrite(tool: tool, arguments: ["dry_run": true]), tool)
            XCTAssertTrue(NotesPrivate.isWrite(tool: tool, arguments: [:]), tool)
            XCTAssertTrue(
                NotesPrivate.isWrite(tool: tool, arguments: ["dryRun": true, "dry_run": false]),
                tool
            )
        }
        XCTAssertTrue(
            NotesPrivate.isWrite(tool: "notes_edit", arguments: ["dryRun": true, "dry_run": false])
        )
        XCTAssertTrue(
            NotesPrivate.isWrite(tool: "notes_pin", arguments: ["dryRun": false, "dry_run": true])
        )
    }

    func testPhoneResultTextFallsBackToStructuredContent() throws {
        let long = String(repeating: "QUJD", count: 300)
        let result = MCP.CallTool.Result(
            content: [],
            structuredContent: .object(["count": .int(2), "data": .string(long)])
        )
        let value = ToolResultText.value(from: result)
        XCTAssertEqual(value.objectValue?["count"], .int(2))
        let data = try XCTUnwrap(value.objectValue?["data"]?.stringValue)
        XCTAssertTrue(data.contains("truncated"), data)
        XCTAssertLessThan(data.count, long.count)
    }

    func testPhoneResultTextReportsMediaInsteadOfDroppingIt() throws {
        let imageOnly = MCP.CallTool.Result(
            content: [
                .image(
                    data: String(repeating: "QQ==", count: 40),
                    mimeType: "image/png",
                    annotations: nil,
                    _meta: nil
                )
            ]
        )
        let imageValue = ToolResultText.value(from: imageOnly)
        XCTAssertTrue(imageValue.stringValue?.contains("image/png") == true, "\(imageValue)")
        XCTAssertTrue(imageValue.stringValue?.contains("base64") == true, "\(imageValue)")

        let mixed = MCP.CallTool.Result(
            content: [
                .text(text: "{\"ok\":true}", annotations: nil, _meta: nil),
                .audio(
                    data: String(repeating: "QQ==", count: 10),
                    mimeType: "audio/mpeg",
                    annotations: nil,
                    _meta: nil
                ),
            ]
        )
        let mixedValue = ToolResultText.value(from: mixed)
        let items = try XCTUnwrap(mixedValue.arrayValue)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first?.objectValue?["ok"], .bool(true))
        XCTAssertTrue(items.last?.stringValue?.contains("audio/mpeg") == true, "\(mixedValue)")
    }

    func testPhoneResultTextLeavesLongProseAndEmptyResultsAlone() throws {
        let prose = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 40)
        let structured = MCP.CallTool.Result(
            content: [],
            structuredContent: .object(["content": .string(prose)])
        )
        XCTAssertEqual(
            ToolResultText.value(from: structured).objectValue?["content"],
            .string(prose)
        )
        XCTAssertEqual(ToolResultText.value(from: MCP.CallTool.Result(content: [])), .array([]))
    }

    func testTheNoteCardLeavesOutATitleLineThatRepeatsTheTitle() {
        let html = "<div><h1>Plan</h1></div><div>First line</div>"
        let page = NoteCard.page(title: "Plan", html: html, folder: nil, account: nil)
        XCTAssertEqual(page.markdown.trimmingCharacters(in: .whitespacesAndNewlines), "First line")
        let bold = "<div><b>Plan</b></div><div>Body</div>"
        XCTAssertFalse(NoteCard.page(title: "Plan", html: bold, folder: nil, account: nil).markdown.contains("Plan"))
    }

    func testANoteFromMarkdownTakesItsTitleFromAHeadingOfAnyLevel() {
        let page = NoteCard.page(markdown: "## Trip\n\n- [ ] Pack", title: nil, folder: "Home/Travel", account: nil)
        XCTAssertEqual(page.title, "Trip")
        XCTAssertEqual(page.markdown.trimmingCharacters(in: .whitespacesAndNewlines), "- [ ] Pack")
        XCTAssertEqual(page.folder, "Travel")
        XCTAssertEqual(NoteCard.page(markdown: "Just text", title: "Given", folder: nil, account: nil).title, "Given")
    }

    func testAChangeReadsItsNoteBackForTheCardAndADryRunDoesNot() async throws {
        let edit = Tool(
            name: "notes_checklist",
            description: "",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(readOnlyHint: false)
        ) { _ in "ok" }
        let reads = ReadLog()
        let wrapped = NoteCard.readingBack(edit) { id, fromDatabase in
            await reads.add(id, fromDatabase)
            return NoteCard.Page(title: "List", markdown: "- [x] Done", folder: "F", account: nil)
        }
        let box = ToolViewDataBox()
        _ = try await ToolCallContext.$viewData.withValue(box) {
            try await wrapped(["id": "A", "action": "set", "dryRun": false])
        }
        XCTAssertEqual(box.data["note"]?.objectValue?["markdown"], "- [x] Done")
        XCTAssertEqual(box.data["note"]?.objectValue?["status"], "Note updated")
        let dryRun = ToolViewDataBox()
        _ = try await ToolCallContext.$viewData.withValue(dryRun) { try await wrapped(["id": "B", "dryRun": true]) }
        XCTAssertNil(dryRun.data["note"])
        let logged = await reads.entries
        XCTAssertEqual(logged.map(\.0), ["A"])
        XCTAssertEqual(logged.map(\.1), [true])
    }
}

private actor ReadLog {
    var entries: [(String, Bool)] = []
    func add(_ id: String, _ fromDatabase: Bool) { entries.append((id, fromDatabase)) }
}

/// The tools a client is offered in each access shape, pinned by name.
///
/// The helpers mirror the ListTools handler in ServerNetworkManager
/// (`App/Controllers/ServerController.swift`): every service on, `listedTools`,
/// an empty disabled set, covered and withheld filtering, then
/// `AppWidget.listing`. Services not compiled into this target (Capture,
/// Location, Maps, Utilities, VoiceMemos, Voicemail, and Weather without
/// WEATHERKIT_AVAILABLE) are absent from the replica, so the pinned sets
/// cover the services this target builds. A tool added, removed, or renamed
/// in those services fails here until the pin is updated on purpose.
final class ListedToolsShapeTests: XCTestCase {
    private var suiteName = ""
    private var writesOn: UserDefaults!
    private var writesOff: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ListedToolsShapeTests.\(UUID().uuidString)"
        writesOn = TestDefaults.suite(named: suiteName + ".on")
        writesOff = TestDefaults.suite(named: suiteName + ".off")
        for service in servicesUnderTest {
            let id = String(describing: type(of: service))
            writesOn.set(true, forKey: ServiceWrites.settingKey(forService: id))
            writesOff.set(false, forKey: ServiceWrites.settingKey(forService: id))
        }
    }

    override func tearDown() {
        writesOn.removePersistentDomain(forName: suiteName + ".on")
        writesOff.removePersistentDomain(forName: suiteName + ".off")
        super.tearDown()
    }

    /// `ServiceRegistry.services` without the services this target does not build.
    private var servicesUnderTest: [any Service] {
        var services: [any Service] = [
            AlarmsService.shared,
            CalendarService.shared,
            ContactsService.shared,
            DeviceService.shared,
            FilesService.shared,
            HealthService.shared,
            HomeService.shared,
            MailService.shared,
            MessageService.shared,
            MusicService.shared,
            NotesService.shared,
            PhoneService.shared,
            PhotosService.shared,
            RemindersService.shared,
            SafariService.shared,
            ShortcutsService.shared,
            TerminalService.shared,
        ]
        #if WEATHERKIT_AVAILABLE
            services.append(WeatherService.shared)
        #endif
        return services
    }

    private func offered(
        writesDefaults: UserDefaults,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async -> [Tool] {
        var offered: [Tool] = []
        var names = Set<String>()
        for service in servicesUnderTest {
            for tool in service.listedTools(defaults: writesDefaults) {
                guard names.insert(tool.name).inserted else { continue }
                if let isToolAllowed, await !isToolAllowed(tool) { continue }
                offered.append(tool)
            }
        }
        return offered
    }

    private func listed(
        writesDefaults: UserDefaults,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async throws -> [MCP.Tool] {
        let offered = await offered(writesDefaults: writesDefaults, isToolAllowed: isToolAllowed)
        return try offered.map { try AppWidget.listing(of: $0) }
    }

    /// Changes that leave nothing for the person to check: they open or show something on the Mac,
    /// control a device, or start a sync. Everything else that changes something gets a card.
    private static let routineChanges: Set<String> = [
        "accessories_identify", "characteristics_write", "scenes_execute", "mail_compose", "mail_messages_open",
        "music_control", "notes_show", "notes_show_account", "notes_show_attachment", "notes_show_folder",
        "notes_sync_nudge", "notes_sync_push", "safari_cloud_tabs_open", "safari_open_url",
    ]

    /// The "Result cards" rule in AGENTS.md, over every tool this target builds: a read gets no card, and a
    /// change gets one unless it is a routine action. A new tool fails here until it takes a side.
    func testReadsGetNoCardAndChangesGetOneUnlessRoutine() async {
        for tool in await offered(writesDefaults: writesOn, isToolAllowed: nil) {
            if tool.annotations.readOnlyHint == true {
                XCTAssertFalse(AppWidget.showsCard(for: tool), tool.name)
            } else {
                XCTAssertEqual(AppWidget.showsCard(for: tool), !Self.routineChanges.contains(tool.name), tool.name)
            }
        }
    }

    private static let localWritesOnNames: [String] = [
        "accessories_assign_room", "accessories_get", "accessories_identify", "accessories_list",
        "accessories_remove", "accessories_rename", "alarms_cancel", "alarms_create", "alarms_list",
        "automations_create", "automations_list", "automations_remove", "automations_update",
        "calendars_list", "characteristics_read", "characteristics_write", "clinical_records_fetch",
        "contacts_create", "contacts_list", "contacts_me", "contacts_search", "contacts_update",
        "device_location", "device_motion_activity", "device_status", "events_create",
        "events_delete", "events_fetch", "events_update", "files_append", "files_copy",
        "files_list", "files_mkdir", "files_move", "files_read", "files_roots", "files_search",
        "files_stat", "files_trash", "files_write", "health_fetch", "health_statistics",
        "home_export", "homes_list", "mail_accounts_list", "mail_attachment_fetch",
        "mail_businesses_list", "mail_categories", "mail_compose", "mail_draft_create",
        "mail_drafts", "mail_flags_list", "mail_forward_draft", "mail_inbox", "mail_index_schema",
        "mail_info", "mail_mailboxes_create", "mail_mailboxes_list", "mail_messages_archive",
        "mail_messages_attachments", "mail_messages_body", "mail_messages_events",
        "mail_messages_flag", "mail_messages_flagged", "mail_messages_follow_up",
        "mail_messages_headers", "mail_messages_high_impact", "mail_messages_in_mailbox",
        "mail_messages_links", "mail_messages_mark_read", "mail_messages_move",
        "mail_messages_open", "mail_messages_read", "mail_messages_search",
        "mail_messages_send_later", "mail_messages_unsubscribe_info", "mail_messages_urgent",
        "mail_remind_me_list", "mail_reply_draft", "mail_rule_set_enabled", "mail_rules_list",
        "mail_senders_list", "mail_show", "mail_signatures_list", "mail_smart_mailboxes_list",
        "mail_status", "mail_store_stats", "mail_summaries", "mail_template_delete",
        "mail_template_save", "mail_templates_list", "mail_thread", "mail_vips_list",
        "messages_attachment_read", "messages_attachments", "messages_chats", "messages_export",
        "messages_fetch", "messages_send", "messages_send_attachment", "messages_tapback_types",
        "mobile_status", "music_catalog_search", "music_control", "music_now_playing",
        "music_playlist_add_tracks", "music_playlist_create", "music_playlist_remove_tracks",
        "music_playlist_tracks", "music_playlists_list", "notes_accounts", "notes_add_attachment",
        "notes_append", "notes_append_rich", "notes_attach_clipboard", "notes_attachment_bytes",
        "notes_attachment_image",
        "notes_attachments", "notes_batch_delete", "notes_batch_move", "notes_checklist",
        "notes_create", "notes_create_folder", "notes_create_markdown", "notes_create_smart_folder",
        "notes_deep_link", "notes_default_location", "notes_delete",
        "notes_delete_saved_search", "notes_delete_smart_folder", "notes_delete_template",
        "notes_edit", "notes_export", "notes_export_to_downloads", "notes_fetch",
        "notes_folder_tree", "notes_folders", "notes_get", "notes_link", "notes_list_attachments",
        "notes_list_drawings", "notes_list_links", "notes_list_recent", "notes_list_saved_searches",
        "notes_list_tables", "notes_list_templates", "notes_markdown", "notes_move",
        "notes_mutate_workspace", "notes_native_tags", "notes_paragraph_link",
        "notes_paragraph_link_status", "notes_paragraph_links", "notes_pin",
        "notes_query_workspace", "notes_read", "notes_recent_changes", "notes_recover",
        "notes_rename_folder", "notes_save_attachment", "notes_save_saved_search",
        "notes_save_template", "notes_selected", "notes_show", "notes_show_account",
        "notes_show_attachment", "notes_show_folder", "notes_smart_folders", "notes_stats",
        "notes_status", "notes_stored_transcript", "notes_structure", "notes_sync_nudge",
        "notes_sync_push", "notes_table", "notes_tags", "notes_template", "notes_transcribe_audio",
        "notes_update", "notes_validate_template", "phone_call", "phone_calls_fetch",
        "photo_image_fetch", "photos_albums_list", "photos_contact_sheet", "photos_fetch",
        "photos_pick", "reminders_add_link", "reminders_assign", "reminders_attachment_add",
        "reminders_attachments", "reminders_complete", "reminders_create", "reminders_delete",
        "reminders_delete_batch", "reminders_early_reminder", "reminders_export", "reminders_fetch",
        "reminders_flag", "reminders_flagged", "reminders_get", "reminders_get_private",
        "reminders_groups", "reminders_import", "reminders_list_appearance", "reminders_list_icons",
        "reminders_list_pin", "reminders_list_sharing", "reminders_lists", "reminders_lists_create",
        "reminders_lists_delete", "reminders_lists_get", "reminders_lists_rename",
        "reminders_lists_update", "reminders_messaging_contact", "reminders_move",
        "reminders_overdue", "reminders_recently_deleted", "reminders_resolve_location",
        "reminders_restore", "reminders_search", "reminders_sections", "reminders_sharees",
        "reminders_show", "reminders_smart_filter_preview", "reminders_smart_list_items",
        "reminders_smart_lists", "reminders_stats", "reminders_status", "reminders_subtasks",
        "reminders_tags", "reminders_templates", "reminders_today", "reminders_upcoming",
        "reminders_update", "reminders_urgent", "rooms_create", "rooms_list", "rooms_remove",
        "rooms_rename", "safari_bookmark_folders", "safari_bookmarks_search", "safari_close_tab",
        "safari_cloud_tabs", "safari_cloud_tabs_open", "safari_history_search", "safari_open_url",
        "safari_reading_list", "safari_reading_list_add", "safari_tabs_list", "scenes_create",
        "scenes_execute", "scenes_list", "scenes_remove", "scenes_update", "services_rename",
        "shortcuts_create", "shortcuts_folders", "shortcuts_list", "shortcuts_run",
        "shortcuts_view", "terminal_add_tool", "terminal_discover", "timers_create",
        "workouts_fetch", "zones_create", "zones_list", "zones_remove", "zones_update",
    ]

    private static let readOnlyNames: [String] = [
        "accessories_get", "accessories_list", "alarms_list", "automations_list", "calendars_list",
        "characteristics_read", "clinical_records_fetch", "contacts_list", "contacts_me",
        "contacts_search", "device_location", "device_motion_activity", "device_status",
        "events_fetch", "files_list", "files_read", "files_roots", "files_search", "files_stat",
        "health_fetch", "health_statistics", "home_export", "homes_list", "mail_accounts_list",
        "mail_attachment_fetch", "mail_businesses_list", "mail_categories", "mail_drafts",
        "mail_flags_list", "mail_inbox", "mail_index_schema", "mail_info", "mail_mailboxes_list",
        "mail_messages_attachments", "mail_messages_body", "mail_messages_events",
        "mail_messages_flagged", "mail_messages_follow_up", "mail_messages_headers",
        "mail_messages_high_impact", "mail_messages_in_mailbox", "mail_messages_links",
        "mail_messages_read", "mail_messages_search", "mail_messages_send_later",
        "mail_messages_unsubscribe_info", "mail_messages_urgent", "mail_remind_me_list",
        "mail_rules_list", "mail_senders_list", "mail_show", "mail_signatures_list",
        "mail_smart_mailboxes_list", "mail_status", "mail_store_stats", "mail_summaries",
        "mail_templates_list", "mail_thread", "mail_vips_list", "messages_attachment_read",
        "messages_attachments", "messages_chats", "messages_export", "messages_fetch",
        "messages_tapback_types", "mobile_status", "music_catalog_search", "music_now_playing",
        "music_playlist_tracks", "music_playlists_list", "notes_accounts", "notes_add_attachment",
        "notes_append_rich",
        "notes_attachment_bytes", "notes_attachment_image", "notes_attachments", "notes_batch_delete",
        "notes_batch_move", "notes_checklist",
        "notes_deep_link", "notes_default_location", "notes_delete", "notes_delete_smart_folder",
        "notes_edit",
        "notes_export", "notes_fetch", "notes_folder_tree", "notes_folders", "notes_get", "notes_link",
        "notes_list_attachments", "notes_list_drawings", "notes_list_links", "notes_list_recent",
        "notes_list_saved_searches", "notes_list_tables", "notes_list_templates", "notes_markdown",
        "notes_move",
        "notes_native_tags", "notes_paragraph_link_status", "notes_paragraph_links", "notes_pin",
        "notes_query_workspace",
        "notes_read", "notes_recent_changes", "notes_selected", "notes_smart_folders",
        "notes_stats", "notes_status", "notes_stored_transcript", "notes_structure", "notes_table",
        "notes_tags", "notes_template", "notes_transcribe_audio", "notes_validate_template",
        "phone_calls_fetch", "photo_image_fetch", "photos_albums_list", "photos_contact_sheet",
        "photos_fetch", "photos_pick", "reminders_attachments", "reminders_export",
        "reminders_fetch", "reminders_flagged", "reminders_get", "reminders_get_private",
        "reminders_list_icons", "reminders_lists", "reminders_lists_get", "reminders_overdue",
        "reminders_recently_deleted", "reminders_resolve_location", "reminders_search",
        "reminders_sharees", "reminders_show", "reminders_smart_filter_preview",
        "reminders_smart_list_items", "reminders_stats", "reminders_status", "reminders_today",
        "reminders_upcoming", "reminders_urgent", "rooms_list", "safari_bookmark_folders",
        "safari_bookmarks_search", "safari_cloud_tabs", "safari_history_search",
        "safari_reading_list", "safari_tabs_list", "scenes_list", "shortcuts_folders",
        "shortcuts_list", "shortcuts_view", "terminal_discover", "workouts_fetch", "zones_list",
    ]

    func testLocalClientWithWritesOn() async throws {
        let tools = try await listed(writesDefaults: writesOn, isToolAllowed: nil)
        XCTAssertEqual(tools.map(\.name).sorted(), Self.localWritesOnNames)
    }

    func testReadOnlyTokenClient() async throws {
        let tokenStore = AccessTokenStore(
            storage: InMemoryAccessTokenStorage(),
            defaults: TestDefaults.suite(named: suiteName + ".tokens")!
        )
        let (token, _) = AccessToken.make(name: "Shape", permissions: .readOnly)
        try tokenStore.add(token)
        let tools = try await listed(writesDefaults: writesOn) { tool in
            tokenStore.token(id: token.id)?.permissions.allows(tool) ?? false
        }
        XCTAssertEqual(tools.map(\.name).sorted(), Self.readOnlyNames)
    }

    func testWritesOffClientGetsTheReadOnlyTools() async throws {
        let tools = try await listed(writesDefaults: writesOff, isToolAllowed: nil)
        XCTAssertEqual(tools.map(\.name).sorted(), Self.readOnlyNames)
    }

    /// Listing a tool carries the widget address the process loaded once:
    /// every listed tool that gets the default view meta names the same address.
    func testListedToolsCarryTheOneWidgetAddress() async throws {
        let tools = try await listed(writesDefaults: writesOn, isToolAllowed: nil)
        let widgets = tools.filter {
            AppWidget(uri: $0._meta?.fields["ui/resourceUri"]?.stringValue ?? "") == .view
        }
        XCTAssertFalse(widgets.isEmpty)
        for tool in widgets {
            XCTAssertEqual(tool._meta?.fields["ui/resourceUri"], .string(AppWidget.view.uri), tool.name)
            XCTAssertEqual(tool._meta?.fields["openai/outputTemplate"], .string(AppWidget.view.uri), tool.name)
        }
        XCTAssertEqual(AppWidget.view.toolMeta(kind: "note"), AppWidget.view.toolMeta(kind: "note"))
    }
}
