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
        let fields = try AppWidget.listing(of: tool, defaults: defaults)._meta?.fields ?? [:]
        return fields["ui"] != nil || fields["ui/resourceUri"] != nil || fields["openai/outputTemplate"] != nil
    }

    func testEveryResultGetsACardByDefault() throws {
        XCTAssertTrue(try hasWidget(tool("messages_fetch", readOnly: true)))
        XCTAssertTrue(try hasWidget(tool("messages_send", readOnly: false)))
    }

    func testOnlyChangesGetACardWhenTurnedOn() throws {
        defaults.set(true, forKey: AppWidget.changesOnlyKey)
        XCTAssertFalse(try hasWidget(tool("messages_fetch", readOnly: true)))
        // A tool's own widget, as Notes and Calendar reads carry, goes too.
        XCTAssertFalse(try hasWidget(tool("notes_get", readOnly: true, meta: AppWidget.view.toolMeta(kind: "note"))))
        XCTAssertTrue(try hasWidget(tool("messages_send", readOnly: false)))
        XCTAssertTrue(try hasWidget(tool("notes_create", readOnly: false)))
        // A tool that doesn't say it only reads counts as a change.
        XCTAssertTrue(try hasWidget(tool("unmarked", readOnly: nil, meta: AppWidget.view.toolMeta(kind: "note"))))
        // A change that the card could only list as fields comes back as text.
        XCTAssertFalse(try hasWidget(tool("example_change", readOnly: false)))
        // A change named in kind(forTool:) gets a card that says what it did.
        XCTAssertTrue(try hasWidget(tool("files_write", readOnly: false)))
        XCTAssertFalse(try hasWidget(tool("unmarked", readOnly: nil)))
    }

    func testAReviewedPreviewKeepsItsCardWhenOnlyChangesGetOne() throws {
        defaults.set(true, forKey: AppWidget.changesOnlyKey)
        let widget: [String: Value] = ["ui": ["resourceUri": "ui://notes/widget.html"]]
        XCTAssertTrue(try hasWidget(tool("notes_preview_edit", readOnly: true, meta: widget)))
        XCTAssertFalse(try hasWidget(tool("notes_search", readOnly: true, meta: widget)))
    }

    func testAReadActionOfAToolThatChangesThingsGetsNoCardWhenOnlyChangesGetOne() {
        defaults.set(true, forKey: AppWidget.changesOnlyKey)
        let checklist = tool("notes_checklist", readOnly: false)
        let hidden = AppWidget.resultMeta(for: checklist, viewData: [AppWidget.hideCardKey: true], defaults: defaults)
        XCTAssertEqual(hidden?.fields[AppWidget.viewKey], .string(AppWidget.hiddenKind))
        let shown = AppWidget.resultMeta(for: checklist, viewData: ["note": ["title": "T"]], defaults: defaults)
        XCTAssertEqual(shown?.fields[AppWidget.viewKey], .string("note"))
        XCTAssertNil(shown?.fields[AppWidget.viewDataKey]?.objectValue?[AppWidget.hideCardKey])
    }

    func testAResultWithoutACardTellsTheViewToDrawNothing() throws {
        defaults.set(true, forKey: AppWidget.changesOnlyKey)
        let meta = AppWidget.resultMeta(for: tool("example_change", readOnly: false), defaults: defaults)
        XCTAssertEqual(meta?.fields[AppWidget.viewKey], .string(AppWidget.hiddenKind))
        let shown = AppWidget.resultMeta(for: tool("notes_create", readOnly: false), defaults: defaults)
        XCTAssertEqual(shown?.fields[AppWidget.viewKey], .string("note"))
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
