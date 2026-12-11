import MCP
import XCTest

/// Milestone 0 of the plan to replace the Reminders engine: a replacement that the person switched off keeps
/// the engine tool off, a reminder's deep link works wherever a reminder is named, and `reminders_show` is native.
final class RemindersEngineRetirementTests: XCTestCase {
    private func catalog(covered: [EngineCoverage], retired: [EngineRetirement] = []) throws -> EngineCatalog {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "RetirementTests-\(UUID().uuidString)"))
        var surface = EngineSurface()
        surface.covered = covered
        surface.retired = retired
        defaults.set(try JSONEncoder().encode(surface), forKey: "engineSurface.reminders")
        return EngineCatalog(bundled: ["reminders"], defaults: defaults)
    }

    private let covered = [
        EngineCoverage(tool: "reminders_geocode_address", by: ["reminders_resolve_location"]),
        EngineCoverage(tool: "reminders_update_list", by: ["reminders_lists_update", "reminders_list_appearance"]),
    ]

    // MARK: - A replacement that the person switched off

    func testSwitchingOffTheReplacementHidesAndRefusesTheEngineTool() throws {
        let catalog = try catalog(covered: covered)
        let off: Set<String> = ["reminders_resolve_location"]
        XCTAssertEqual(
            catalog.switchedOffCoverage(disabled: off),
            ["reminders_geocode_address": ["reminders_resolve_location"]]
        )
        XCTAssertEqual(
            catalog.withheldTools(listsHidden: false, switchedOff: off),
            ["reminders_geocode_address"]
        )
        let refusal = try XCTUnwrap(catalog.switchedOffRefusal(for: "reminders_geocode_address", disabled: off))
        XCTAssertTrue(refusal.contains("reminders_resolve_location"), refusal)
        XCTAssertTrue(refusal.contains("switched off"), refusal)
        // Nothing else is touched, and nothing is refused while the replacement is on.
        XCTAssertNil(catalog.switchedOffRefusal(for: "reminders_update_list", disabled: off))
        XCTAssertNil(catalog.switchedOffRefusal(for: "reminders_geocode_address", disabled: []))
        XCTAssertEqual(catalog.withheldTools(listsHidden: false), [])
    }

    func testAnyOneOfSeveralReplacementsBeingOffKeepsTheEngineToolOff() throws {
        let catalog = try catalog(covered: covered)
        XCTAssertEqual(
            catalog.switchedOffCoverage(disabled: ["reminders_list_appearance", "reminders_lists"]),
            ["reminders_update_list": ["reminders_list_appearance"]]
        )
    }

    func testEnginePromptsAndResourcesFollowTheSwitchedOffReplacement() throws {
        let catalog = try catalog(covered: covered)
        let offered: [(engine: String?, name: String)] = [
            (engine: "reminders", name: "reminders_geocode_address"),
            (engine: "reminders", name: "reminders_update_list"),
        ]
        let access = catalog.access(
            offered: offered,
            listsHidden: false,
            switchedOff: ["reminders_resolve_location"]
        )
        XCTAssertEqual(access["reminders"], ["reminders_update_list"])
    }

    func testAPrivateReplacementThatIsOffWhileThePrivateSettingIsOffRefusesNothing() throws {
        let catalog = try catalog(covered: covered)
        let settings = try XCTUnwrap(TestDefaults.suite(named: "RetirementTests-\(UUID().uuidString)"))
        let disabled: Set<String> = ["reminders_list_appearance"]
        // The private tool replaces nothing while the setting is off, so switching it off changes nothing.
        settings.set(false, forKey: RemindersPrivate.settingKey)
        let whileOff = RemindersPrivate.coveringTools(among: disabled, defaults: settings)
        XCTAssertEqual(catalog.switchedOffCoverage(disabled: whileOff), [:])
        settings.set(true, forKey: RemindersPrivate.settingKey)
        let whileOn = RemindersPrivate.coveringTools(among: disabled, defaults: settings)
        XCTAssertEqual(catalog.switchedOffCoverage(disabled: whileOn).keys.sorted(), ["reminders_update_list"])
    }

    func testARelayedChangeToAToolWhoseReplacementIsOffIsRefused() throws {
        let manifest = EngineSpec(
            id: "reminders",
            prefix: "fake_",
            executable: "/usr/bin/python3",
            arguments: [],
            environment: [:],
            relays: [
                EngineRelay(
                    tool: "fake_relay",
                    selector: "tool",
                    payload: "arguments",
                    changes: ["create": ["fake_create"], "update": ["fake_update"]]
                )
            ]
        )
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "RetirementTests-\(UUID().uuidString)"))
        var surface = EngineSurface()
        surface.covered = [EngineCoverage(tool: "fake_create", by: ["reminders_create"])]
        defaults.set(try JSONEncoder().encode(surface), forKey: "engineSurface.reminders")
        let catalog = EngineCatalog(bundled: ["reminders"], specs: [manifest], defaults: defaults)
        let everything: Set<String> = ["fake_relay", "fake_create", "fake_update"]
        func refusal(_ change: String, off: Set<String>) -> String? {
            catalog.relayRefusal(
                of: ["tool": .string(change), "arguments": [:]],
                tool: "fake_relay",
                offered: everything,
                isRemote: false,
                switchedOff: off
            )
        }
        XCTAssertNil(refusal("create", off: []))
        let refused = try XCTUnwrap(refusal("create", off: ["reminders_create"]))
        XCTAssertTrue(refused.contains("reminders_create"), refused)
        XCTAssertTrue(refused.hasSuffix("Nothing was changed."), refused)
        XCTAssertNil(refusal("update", off: ["reminders_create"]))
    }

    // MARK: - Native prompts, skill, and resources (M8)

    func testTheNativePromptsReadBackWithTheirNativeTools() {
        let daily = RemindersOffers.promptResult(name: "daily_review", arguments: [:])
        XCTAssertEqual(daily?.description, RemindersOffers.prompts[0].prompt.description)
        XCTAssertEqual(RemindersOffers.promptNeeds("daily_review"), ["reminders_today"])
        XCTAssertEqual(RemindersOffers.promptNeeds("plan_week"), ["reminders_upcoming"])
        XCTAssertNil(RemindersOffers.promptNeeds("nope"))
        XCTAssertNil(RemindersOffers.promptResult(name: "nope", arguments: [:]))

        let week = RemindersOffers.promptResult(name: "plan_week", arguments: ["days": "3"])
        let text = week?.messages.first?.content
        guard case .text(let body) = text else { return XCTFail("plan_week message is not text") }
        XCTAssertTrue(body.contains("reminders_upcoming with days=3"), body)
        // Out-of-range and unparseable days fall back to 7, as the engine coerced them.
        for raw in ["0", "999", "abc", ""] {
            let fallback = RemindersOffers.promptResult(name: "plan_week", arguments: ["days": raw])
            guard case .text(let fallbackBody) = fallback?.messages.first?.content else {
                return XCTFail("plan_week fallback is not text")
            }
            XCTAssertTrue(fallbackBody.contains("days=7"), "\(raw): \(fallbackBody)")
        }
    }

    func testTheSkillSpeaksNativeToolsOnly() {
        XCTAssertEqual(RemindersOffers.skillURI, "skill://reminders/SKILL.md")
        XCTAssertTrue(RemindersOffers.skillText.hasPrefix("---\nname: reminders\n"))
        XCTAssertTrue(RemindersOffers.skillText.contains("reminders_create"))
        XCTAssertFalse(RemindersOffers.skillText.contains("create_reminder"))
        XCTAssertFalse(RemindersOffers.skillText.contains("private: true"))
        XCTAssertFalse(RemindersOffers.skillText.contains("`run`"))
    }

    func testNativeResourceKindsParse() {
        let id = "9BBB98FB-F474-42DA-AAF4-B218529853CB"
        XCTAssertEqual(
            RemindersOffers.resourceKind(for: "reminders://reminder/\(id)"),
            .reminder(identifier: id)
        )
        XCTAssertEqual(
            RemindersOffers.resourceKind(for: "reminders://reminder/\(id)/attachment/2"),
            .reminderAttachment(identifier: id, index: 2)
        )
        XCTAssertEqual(
            RemindersOffers.resourceKind(for: "reminders://reminder/\(id)/link/0"),
            .reminderLink(identifier: id, index: 0)
        )
        XCTAssertEqual(
            RemindersOffers.resourceKind(for: "reminders://list/\(id)"),
            .list(identifier: id)
        )
        XCTAssertNil(RemindersOffers.resourceKind(for: "reminders://reminder/"))
        XCTAssertNil(RemindersOffers.resourceKind(for: "reminders://reminder/\(id)/other/1"))
        XCTAssertNil(RemindersOffers.resourceKind(for: "remctl://reminder/\(id)"))
        XCTAssertNil(RemindersOffers.resourceKind(for: "skill://reminders/SKILL.md"))
    }

    func testTheManifestCoversTheAddressLookupAndTheDoctor() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/reminders-engine.json")
        let spec = try JSONDecoder().decode(EngineSpec.self, from: Data(contentsOf: url))
        let covered = Dictionary(uniqueKeysWithValues: (spec.covered ?? []).map { ($0.tool, $0.by) })
        XCTAssertEqual(covered["reminders_geocode_address"], ["reminders_resolve_location"])
        XCTAssertEqual(covered["reminders_doctor"], ["reminders_status"])
        // The old RemCTL names migrate to the names the engine offered for those tools.
        XCTAssertEqual(ToolNameMigration.renames["remctl_doctor"], "reminders_doctor")
        XCTAssertEqual(ToolNameMigration.renames["remctl_resolve_location"], "reminders_geocode_address")
        let native = Set(RemindersService().tools.map(\.name))
        XCTAssertTrue(native.isSuperset(of: ["reminders_status", "reminders_resolve_location", "reminders_show"]))
    }

    // MARK: - Notes and Mail retirement maps (both activated)

    func testTheNotesMapNamesAReplacementForEveryCoveredToolItLists() {
        let map = EngineCatalog.retiredNotesTools
        XCTAssertEqual(map.count, 55)
        XCTAssertEqual(map["notes_doctor"], ["notes_status"])
        XCTAssertEqual(map["notes_folder_identifiers"], ["notes_folders", "notes_smart_folders"])
        XCTAssertEqual(
            map["notes_apply_change"],
            ["notes_edit", "notes_table", "notes_link", "notes_checklist", "notes_native_tags", "notes_pin"]
        )
        XCTAssertEqual(map["notes_workspace_mutate"], ["notes_mutate_workspace"])
        // The escape hatches retired last, naming the native tools their commands map to
        // (sync-push --verify-folder, templated export, sync-status, tombstoned trash
        // rows, and the paragraph-link health check included).
        XCTAssertEqual(map["notes_read_command"]?.first, "notes_accounts")
        XCTAssertEqual(map["notes_read_command"]?.last, "notes_export_to_downloads")
        XCTAssertEqual(map["notes_run"]?.first, "notes_accounts")
        XCTAssertEqual(map["notes_run"]?.last, "notes_batch_move")
        XCTAssertTrue(map["notes_run"]?.contains("notes_sync_push") == true)
        XCTAssertTrue(map["notes_run"]?.contains("notes_paragraph_link_status") == true)
        XCTAssertTrue(map["notes_read_command"]?.contains("notes_stats") == true)
        XCTAssertTrue(map["notes_read_command"]?.contains("notes_fetch") == true)
        // Every listed tool names at least one replacement.
        XCTAssertTrue(map.values.allSatisfy { !$0.isEmpty })
        XCTAssertNil(map["notes_show"])
    }

    func testTheMailMapNamesAReplacementForEveryCoveredToolItLists() {
        let map = EngineCatalog.retiredMailTools
        // 41 covered names minus the 13 whose native replacement kept the
        // engine's own name: those are offered natively and must not retire.
        XCTAssertEqual(map.count, 28)
        XCTAssertEqual(map["mail_doctor"], ["mail_status"])
        XCTAssertEqual(map["mail_recent"], ["mail_messages_search"])
        XCTAssertEqual(map["mail_accounts"], ["mail_accounts_list"])
        XCTAssertEqual(map["mail_cli"], ["mail_template_delete", "mail_messages_open", "mail_status"])
        XCTAssertEqual(map["mail_run"]?.count, 34)
        XCTAssertEqual(map["mail_run"]?.first, "mail_accounts_list")
        XCTAssertEqual(map["mail_run"]?.last, "mail_vips_list")
        XCTAssertEqual(map["mail_mailboxes"], ["mail_mailboxes_list"])
        XCTAssertTrue(map.values.allSatisfy { !$0.isEmpty })
        // No entry retires a name into itself: those names are the native tools.
        XCTAssertTrue(map.allSatisfy { $0.value != [$0.key] })
        for (name, other) in [
            ("notes", EngineCatalog.retiredNotesTools),
            ("reminders", EngineCatalog.retiredRemindersTools),
        ] {
            XCTAssertTrue(other.allSatisfy { $0.value != [$0.key] }, name)
        }
    }

    func testTheNotesAndMailMapsRefuseWithTheirReplacements() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "RetirementTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(bundled: [], defaults: defaults)
        // A covered Notes tool refuses from the built-in map even with
        // no engine bundled, naming its replacements.
        XCTAssertEqual(
            catalog.retirementRefusal(for: "notes_doctor"),
            "notes_doctor was retired. Use notes_status instead."
        )
        XCTAssertEqual(
            catalog.retirementRefusal(for: "notes_folder_identifiers"),
            "notes_folder_identifiers was retired. Use notes_folders and notes_smart_folders instead."
        )
        XCTAssertEqual(
            catalog.retirementRefusal(for: "reminders_today_numbered"),
            "reminders_today_numbered was retired. Use reminders_today instead."
        )
        // Both engine maps are active: covered tools refuse with their replacements
        // even with no engine bundled (Notes at 55, Mail at 28).
        XCTAssertEqual(
            catalog.retirementRefusal(for: "mail_doctor"),
            "mail_doctor was retired. Use mail_status instead."
        )
        // The thirteen covered tools whose native replacement kept the
        // engine's name are live native tools: no entry, and no refusal.
        for tool in [
            "mail_draft_create", "mail_reply_draft", "mail_forward_draft", "mail_template_save",
            "mail_thread", "mail_categories", "mail_summaries", "mail_attachment_fetch",
            "mail_rule_set_enabled", "mail_drafts", "mail_inbox", "mail_info", "mail_show",
        ] {
            XCTAssertNil(EngineCatalog.retiredMailTools[tool], tool)
            XCTAssertNil(catalog.retirementRefusal(for: tool), tool)
        }
        XCTAssertEqual(
            catalog.retirementRefusal(for: "mail_cli"),
            "mail_cli was retired. Use mail_template_delete and mail_messages_open and mail_status instead."
        )
        XCTAssertEqual(
            catalog.retirementRefusal(for: "mail_mailboxes"),
            "mail_mailboxes was retired. Use mail_mailboxes_list instead."
        )
        let runRefusal = try XCTUnwrap(catalog.retirementRefusal(for: "mail_run"))
        XCTAssertTrue(runRefusal.hasPrefix("mail_run was retired. Use mail_accounts_list and mail_attachment_fetch"))
        XCTAssertTrue(runRefusal.hasSuffix("and mail_vips_list instead."))
        // The Notes escape hatches retired with the rest of the engine: each refuses with
        // the by-list the engines manifest declares for it.
        for tool in ["notes_read_command", "notes_run"] {
            let refusal = try XCTUnwrap(catalog.retirementRefusal(for: tool))
            XCTAssertTrue(refusal.contains(tool), refusal)
            XCTAssertTrue(refusal.contains("notes_accounts"), refusal)
            XCTAssertTrue(refusal.contains("was retired"), refusal)
        }
        XCTAssertTrue(
            (catalog.retirementRefusal(for: "notes_run") ?? "").contains("notes_sync_push")
        )
        XCTAssertTrue(
            (catalog.retirementRefusal(for: "notes_run") ?? "").contains("notes_paragraph_link_status")
        )
        XCTAssertTrue(
            (catalog.retirementRefusal(for: "notes_read_command") ?? "").contains("notes_export_to_downloads")
        )
    }

    func testACatalogWithNoBundledEnginesOffersNothingFromAnyEngine() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "RetirementTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(bundled: [], specs: [], defaults: defaults)
        XCTAssertFalse(catalog.isBundled(EngineCatalog.notesEngine))
        XCTAssertFalse(catalog.isBundled(EngineCatalog.mailEngine))
        XCTAssertEqual(catalog.tools(for: EngineCatalog.notesEngine).map(\.name), [])
        XCTAssertEqual(catalog.tools(for: EngineCatalog.mailEngine).map(\.name), [])
        XCTAssertEqual(catalog.coveredTools(by: ["notes_status", "mail_status"]), [])
        XCTAssertEqual(catalog.withheldTools(listsHidden: false), [])
        XCTAssertEqual(catalog.access(offered: [], listsHidden: false), [:])
        XCTAssertEqual(EngineCatalog.bundledSpecs(in: URL(fileURLWithPath: "/nonexistent-iMCP-retire-test")), [])
    }

    // MARK: - reminders_show is local only

    func testRemindersShowIsLocalOnlyAndTheRefusalIsNotAboutTheClipboard() throws {
        let catalog = try catalog(covered: [])
        let refusal = try XCTUnwrap(catalog.remoteRefusal(of: ["link": "x"], tool: "reminders_show"))
        XCTAssertTrue(refusal.contains("reminders_show"), refusal)
        XCTAssertTrue(refusal.contains("Reminders app"), refusal)
        XCTAssertFalse(refusal.contains("clipboard"), refusal)
        let clipboard = try XCTUnwrap(catalog.remoteRefusal(of: [:], tool: "notes_attach_clipboard"))
        XCTAssertTrue(clipboard.contains("clipboard"), clipboard)
        XCTAssertNil(catalog.remoteRefusal(of: [:], tool: "reminders_today"))
    }

    func testRemindersShowAcceptsADeepLinkOrAnIdentifierAndRefusesAnythingElse() async throws {
        let suite = "RetirementTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let opened = OpenedURLs()
        let tool = RemindersShow.make(defaults: defaults) { url in
            await opened.add(url)
            return true
        }
        let id = "11111111-1111-4111-8111-111111111111"
        _ = try await tool(["link": .string("x-apple-reminderkit://REMCDReminder/\(id)")])
        _ = try await tool(["link": .string(id)])
        let urls = await opened.urls
        let expected = "x-apple-reminderkit://REMCDReminder/" + id.uppercased()
        XCTAssertEqual(urls.map(\.absoluteString), [expected, expected])
        for bad in ["", "https://example.com", "x-apple-reminderkit://REMCDList/\(id)", "not-a-uuid"] {
            do {
                _ = try await tool(["link": .string(bad)])
                XCTFail("expected a refusal for \(bad)")
            } catch {
                XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_link", bad)
            }
        }
        let afterBad = await opened.urls.count
        XCTAssertEqual(afterBad, 2)
    }

    // MARK: - Deep links

    func testDeepLinkParsing() {
        let id = "0a1b2c3d-1111-4111-8111-aabbccddeeff"
        let expected = id.uppercased()
        XCTAssertEqual(RemindersDeepLink.identifier(from: "x-apple-reminderkit://REMCDReminder/\(id)"), expected)
        XCTAssertEqual(
            RemindersDeepLink.identifier(from: " X-APPLE-REMINDERKIT://remcdreminder/\(expected) "),
            expected
        )
        XCTAssertNil(RemindersDeepLink.identifier(from: id))
        XCTAssertNil(RemindersDeepLink.identifier(from: "x-apple-reminderkit://REMCDList/\(id)"))
        XCTAssertNil(RemindersDeepLink.identifier(from: "x-apple-reminderkit://REMCDReminder/\(id)/extra"))
        XCTAssertNil(RemindersDeepLink.identifier(from: "x-apple-reminderkit://REMCDReminder/"))
        XCTAssertEqual(RemindersDeepLink.link(for: expected), "x-apple-reminderkit://REMCDReminder/\(expected)")
        XCTAssertEqual(RemindersDeepLink.url(from: id)?.lastPathComponent, expected)
        XCTAssertNil(RemindersDeepLink.url(from: "https://example.com/\(id)"))
    }

    func testNormalizingReplacesLinksInStringsAndArraysOnly() {
        let id = "0A1B2C3D-1111-4111-8111-AABBCCDDEEFF"
        let link = RemindersDeepLink.link(for: id)
        let arguments: [String: Value] = [
            "identifier": .string(link),
            "identifiers": .array([.string(link), .string(id), .int(3)]),
            "title": .string(link),
            "other": .string("keep"),
        ]
        let out = RemindersDeepLink.normalizing(arguments, keys: ["identifier", "identifiers", "missing"])
        XCTAssertEqual(out["identifier"], .string(id))
        XCTAssertEqual(out["identifiers"], Value.array([.string(id), .string(id), .int(3)]))
        // A title that happens to be a link is text, not a reminder.
        XCTAssertEqual(out["title"], .string(link))
        XCTAssertEqual(out["other"], .string("keep"))
        XCTAssertNil(out["missing"])
    }

    func testAToolTakesTheDeepLinkWhereItTakesTheIdentifier() async throws {
        let id = "0A1B2C3D-1111-4111-8111-AABBCCDDEEFF"
        let echo = Tool(
            name: "reminders_get",
            description: "Echo",
            inputSchema: .object(properties: ["identifier": .string()], additionalProperties: false),
            annotations: .init(title: "Echo", readOnlyHint: true, openWorldHint: false)
        ) { (arguments: [String: Value]) in
            Value.object(arguments)
        }
        let wrapped = echo.acceptingReminderLinks()
        XCTAssertEqual(wrapped.name, "reminders_get")
        let reply = try await wrapped(["identifier": .string(RemindersDeepLink.link(for: id))])
        XCTAssertEqual(reply.objectValue?["identifier"], .string(id))
        let plain = try await wrapped(["identifier": .string(id)])
        XCTAssertEqual(plain.objectValue?["identifier"], .string(id))
    }

    func testEveryNativeToolThatNamesAReminderTakesTheDeepLink() {
        let tools = Dictionary(uniqueKeysWithValues: RemindersService().tools.map { ($0.name, $0) })
        for (name, keys) in RemindersDeepLink.reminderArguments {
            guard let tool = tools[name] else { return XCTFail("\(name) is not a Reminders tool") }
            let schema = (try? Value(tool.inputSchema))?.objectValue?["properties"]?.objectValue ?? [:]
            for key in keys {
                XCTAssertNotNil(schema[key], "\(name) has no argument \(key)")
                XCTAssertTrue(
                    (schema[key]?.objectValue?["description"]?.stringValue ?? "").contains("deepLink"),
                    "\(name).\(key) doesn't say it takes a deepLink"
                )
            }
        }
        // A tool that names a reminder by a key that the table lacks would take no link.
        let reminderKeys: Set<String> = ["identifier", "identifiers", "id", "parent_id", "target_id"]
        for (name, tool) in tools where name.hasPrefix("reminders_") {
            let schema = (try? Value(tool.inputSchema))?.objectValue?["properties"]?.objectValue ?? [:]
            let named = Set(schema.keys).intersection(reminderKeys)
            let listOnly: Set<String> = [
                "reminders_lists_get", "reminders_lists_rename", "reminders_lists_delete", "reminders_lists_update",
                "reminders_lists_create", "reminders_groups", "reminders_smart_lists", "reminders_templates",
                "reminders_list_appearance", "reminders_list_pin", "reminders_sharees", "reminders_list_sharing",
            ]
            if named.isEmpty || listOnly.contains(name) { continue }
            XCTAssertEqual(
                RemindersDeepLink.reminderArguments[name] ?? [],
                named,
                "\(name) names a reminder in \(named.sorted()) but the deep link table says otherwise"
            )
        }
    }

    // MARK: - Status counts lists

    func testStatusCountsTheLists() throws {
        func report(_ lists: RemindersStatus.ListCounts?) throws -> [String: Value] {
            let inputs = RemindersStatus.Inputs(
                access: "fullAccess",
                os: "Version 27.3",
                changesAllowed: true,
                privateEnabled: false,
                lists: lists,
                probe: .skipped("off"),
                switchedOff: [],
                engineBundled: false,
                engineTools: 0,
                covered: [],
                retired: []
            )
            return try XCTUnwrap(RemindersStatus.report(inputs).objectValue)
        }
        let counted = try report(.init(total: 7, shared: 5))
        XCTAssertEqual(counted["lists"], ["total": 7, "shared": 5, "hidden": 2])
        let unknown = try XCTUnwrap(try report(nil)["lists"]?.objectValue)
        XCTAssertEqual(unknown["total"], .null)
        XCTAssertNotNil(unknown["note"])
    }
}

private actor OpenedURLs {
    private(set) var urls: [URL] = []
    func add(_ url: URL) { urls.append(url) }
}
