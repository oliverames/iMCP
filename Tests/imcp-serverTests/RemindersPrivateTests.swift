import Foundation
import MCP
import XCTest

final class RemindersPrivateTests: XCTestCase {
    private let id1 = "9BBB98FB-F474-42DA-AAF4-B218529853CB"
    private let id2 = "26B00663-4A16-4CCC-BE92-7FA940B5F67C"
    /// An address for a host name in tests, so that none of them looks anything up.
    private static let publicAddress: [String]? = ["93.184.216.34"]

    private func request(_ tool: String, _ args: [String: Any]) throws -> RemindersPrivate.Request {
        try RemindersPrivate.request(tool: tool, arguments: args)
    }

    private func assertFails(
        _ tool: String,
        _ args: [String: Any],
        code: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try request(tool, args), file: file, line: line) { error in
            XCTAssertEqual((error as? RemindersInputError)?.code, code, "\(error)", file: file, line: line)
        }
    }

    // MARK: - Setting and gate

    func testSettingIsOnUntilTurnedOff() {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        XCTAssertTrue(RemindersPrivate.isEnabled(defaults: defaults))
        defaults.set(false, forKey: RemindersPrivate.settingKey)
        XCTAssertFalse(RemindersPrivate.isEnabled(defaults: defaults))
        defaults.set(true, forKey: RemindersPrivate.settingKey)
        XCTAssertTrue(RemindersPrivate.isEnabled(defaults: defaults))
    }

    func testRunRefusesWhileSettingIsOff() async {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        defaults.set(false, forKey: RemindersPrivate.settingKey)
        do {
            _ = try await RemindersPrivate.run(
                tool: "reminders_flag",
                arguments: ["id": id1, "flagged": true],
                defaults: defaults
            )
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, "private_disabled")
        }
    }

    func testRunValidatesBeforeCallingTheBridge() async {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        defaults.set(true, forKey: RemindersPrivate.settingKey)
        do {
            _ = try await RemindersPrivate.run(tool: "reminders_flag", arguments: ["id": "nope"], defaults: defaults)
            XCTFail("expected a validation error")
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_id")
        }
    }

    // MARK: - Per-tool switches

    /// Every private write with the switch that must stop it.
    private var gatedCalls: [(tool: String, args: [String: Any], gate: String)] {
        [
            ("reminders_flag", ["id": id1, "flagged": true], "reminders_update"),
            ("reminders_tags", ["action": "add", "id": id1, "tags": ["work"]], "reminders_update"),
            ("reminders_add_link", ["id": id1, "url": "https://example.com"], "reminders_update"),
            ("reminders_subtasks", ["action": "move", "id": id1, "top_level": true], "reminders_update"),
            ("reminders_sections", ["action": "assign", "id": id1, "section": "Plan"], "reminders_update"),
            ("reminders_subtasks", ["action": "create", "parent_id": id1, "title": "Sub"], "reminders_create"),
            ("reminders_restore", ["id": id1, "list": "Inbox"], "reminders_create"),
            ("reminders_groups", ["action": "rename", "group": "G", "name": "H"], "reminders_lists_rename"),
            ("reminders_list_appearance", ["list": "Inbox", "emoji": "🎯"], "reminders_lists_update"),
            ("reminders_groups", ["action": "create", "name": "G"], "reminders_lists_create"),
            ("reminders_groups", ["action": "delete", "group": "G"], "reminders_lists_delete"),
            ("reminders_templates", ["action": "apply", "template": "T"], "reminders_lists_create"),
            ("reminders_templates", ["action": "create", "name": "T", "list": "Inbox"], "reminders_lists_create"),
            ("reminders_templates", ["action": "delete", "template": "T"], "reminders_lists_delete"),
            ("reminders_smart_lists", ["action": "create", "name": "S", "tags": ["a"]], "reminders_lists_create"),
            ("reminders_smart_lists", ["action": "delete", "smart_list": "S"], "reminders_lists_delete"),
            ("reminders_list_pin", ["list": "Inbox"], "reminders_lists_update"),
            (
                "reminders_list_sharing", ["action": "invite", "list": "Inbox", "address": "a@example.com"],
                "reminders_lists_update"
            ),
            (
                "reminders_list_sharing", ["action": "remove", "list_id": id2, "sharee_id": id1],
                "reminders_lists_update"
            ),
            (
                "reminders_groups", ["action": "move_list", "group": "G", "list": "Inbox", "position": "first"],
                "reminders_lists_update"
            ),
            ("reminders_assign", ["action": "set", "id": id1, "sharee_id": id2], "reminders_update"),
            ("reminders_early_reminder", ["id": id1, "early_reminder": "1h"], "reminders_update"),
            (
                "reminders_messaging_contact", ["action": "set", "id": id1, "phones": ["+1 555 0100"]],
                "reminders_update"
            ),
            (
                "reminders_attachment_add",
                ["id": id1, "mimeType": "image/png", "data": "aGVsbG8="], "reminders_update"
            ),
            ("reminders_move", ["action": "first", "id": id1], "reminders_update"),
        ]
    }

    private func defaults(disabling gates: Set<String>) throws -> UserDefaults {
        let suite = "RemindersPrivateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defaults.set(true, forKey: RemindersPrivate.settingKey)
        if !gates.isEmpty {
            defaults.set(try JSONEncoder().encode(gates), forKey: "disabledTools")
        }
        return defaults
    }

    func testPrivateWritesStopWhenTheirSwitchIsDisabled() async throws {
        for call in gatedCalls {
            let defaults = try defaults(disabling: [call.gate])
            var reachedBridge = false
            do {
                _ = try await RemindersPrivate.run(
                    tool: call.tool,
                    arguments: call.args,
                    defaults: defaults,
                    confirmer: Confirmations(.approved)
                ) { _ in
                    reachedBridge = true
                    return ["verified": true]
                } resolver: { _ in
                    Self.publicAddress
                }
                XCTFail("\(call.tool) \(call.args) should be refused while \(call.gate) is disabled")
            } catch {
                XCTAssertEqual((error as? RemindersInputError)?.code, "tool_disabled", "\(call.tool)")
                XCTAssertEqual((error as? RemindersInputError)?.message.contains(call.gate), true, "\(error)")
            }
            XCTAssertFalse(reachedBridge, "\(call.tool) reached ReminderKit with \(call.gate) disabled")
        }
    }

    func testPaddedOrCapitalizedActionsAreStillGated() async throws {
        for call in gatedCalls {
            guard let action = call.args["action"] as? String else { continue }
            var args = call.args
            args["action"] = "  \(action.uppercased())\n"
            let defaults = try defaults(disabling: [call.gate])
            var reachedBridge = false
            _ = try? await RemindersPrivate.run(
                tool: call.tool,
                arguments: args,
                defaults: defaults,
                confirmer: Confirmations(.approved)
            ) { _ in
                reachedBridge = true
                return ["verified": true]
            } resolver: { _ in
                Self.publicAddress
            }
            XCTAssertFalse(reachedBridge, "\(call.tool) \(args) reached ReminderKit with \(call.gate) disabled")
        }
    }

    func testPrivateWritesRunWhenTheirSwitchIsOn() async throws {
        for call in gatedCalls {
            // Disabling an unrelated switch must not block the call.
            let defaults = try defaults(disabling: ["reminders_fetch"])
            var reachedBridge = false
            _ = try await RemindersPrivate.run(
                tool: call.tool,
                arguments: call.args,
                defaults: defaults,
                confirmer: Confirmations(.approved)
            ) { _ in
                reachedBridge = true
                return ["verified": true]
            } resolver: { _ in
                Self.publicAddress
            }
            XCTAssertTrue(reachedBridge, "\(call.tool) \(call.args)")
        }
    }

    func testPrivateReadsIgnoreWriteSwitches() async throws {
        let all: Set<String> = [
            "reminders_update", "reminders_create", "reminders_lists_create", "reminders_lists_update",
            "reminders_lists_rename", "reminders_lists_delete",
        ]
        let defaults = try defaults(disabling: all)
        let reads: [(String, [String: Any])] = [
            ("reminders_tags", ["action": "list", "list": "Inbox"]),
            ("reminders_get_private", ["id": id1]),
            ("reminders_groups", ["action": "list"]),
            ("reminders_templates", ["action": "list"]),
            ("reminders_smart_lists", ["action": "list"]),
            ("reminders_subtasks", ["action": "list", "parent_id": id1]),
            ("reminders_sections", ["action": "list", "list": "Inbox"]),
            ("reminders_groups", ["action": "get", "group": "G"]),
            ("reminders_sharees", ["list": "Inbox"]),
        ]
        for (tool, args) in reads {
            var reachedBridge = false
            _ = try await RemindersPrivate.run(tool: tool, arguments: args, defaults: defaults) { _ in
                reachedBridge = true
                return [:]
            }
            XCTAssertTrue(reachedBridge, tool)
        }
    }

    // MARK: - Tags

    func testTagCleaning() throws {
        XCTAssertEqual(try RemindersPrivate.cleanTag("  #work "), "work")
        XCTAssertEqual(try RemindersPrivate.cleanTag("##x"), "x")
        XCTAssertThrowsError(try RemindersPrivate.cleanTag("two words"))
        XCTAssertThrowsError(try RemindersPrivate.cleanTag("#"))
        XCTAssertThrowsError(try RemindersPrivate.cleanTag(5))
        XCTAssertThrowsError(try RemindersPrivate.cleanTag(String(repeating: "a", count: 65)))
    }

    func testTagsAddDedupesCaseInsensitively() throws {
        let r = try request("reminders_tags", ["action": "add", "id": id1, "tags": ["Work", "#work", "home"]])
        XCTAssertEqual(r.action, "tags")
        XCTAssertEqual(r.args["mode"] as? String, "add")
        XCTAssertEqual(r.args["tags"] as? [String], ["Work", "home"])
    }

    func testTagsSetMayBeEmptyButAddMayNot() throws {
        XCTAssertEqual(
            try request("reminders_tags", ["action": "set", "id": id1, "tags": []]).args["tags"] as? [String],
            []
        )
        assertFails("reminders_tags", ["action": "add", "id": id1, "tags": []], code: "invalid_tags")
        assertFails("reminders_tags", ["action": "remove", "id": id1], code: "missing_tags")
    }

    func testTagsClearTakesNoTags() throws {
        XCTAssertEqual(try request("reminders_tags", ["action": "clear", "id": id1]).args["mode"] as? String, "clear")
        assertFails("reminders_tags", ["action": "clear", "id": id1, "tags": ["a"]], code: "invalid_arguments")
    }

    func testTagsListUsesTheAccountWhenNoListIsGiven() throws {
        XCTAssertEqual(try request("reminders_tags", ["action": "list", "list": "Work"]).action, "tags.list")
        XCTAssertEqual(try request("reminders_tags", ["action": "list"]).action, "tags.all")
        assertFails("reminders_tags", ["action": "list", "list": "Work", "list_id": id1], code: "conflicting_list")
        assertFails(
            "reminders_tags",
            ["action": "add", "id": id1, "tags": ["a"], "list": "Work"],
            code: "invalid_arguments"
        )
    }

    func testIdentifiersMustBeUUIDs() {
        assertFails(
            "reminders_tags",
            ["action": "clear", "id": "x-apple-reminderkit://REMCDReminder/1"],
            code: "invalid_id"
        )
        assertFails("reminders_tags", ["action": "clear"], code: "missing_id")
        assertFails("reminders_tags", ["action": "bogus", "id": id1], code: "invalid_action")
        assertFails("reminders_tags", ["action": "clear", "id": id1, "extra": 1], code: "unknown_property")
    }

    // MARK: - Links

    func testLinkValidation() throws {
        XCTAssertEqual(try RemindersPrivate.validatedLink("https://example.com/a?b=1"), "https://example.com/a?b=1")
        XCTAssertEqual(
            try RemindersPrivate.validatedLink("obsidian://open?vault=Notes&file=Plan"),
            "obsidian://open?vault=Notes&file=Plan"
        )
        for bad in [
            "file:///etc/passwd", "javascript:alert(1)", "data:text/html,x", "about:blank", "smb://host/share",
            "ftp://example.com/x",
            "ssh://example.com", "https://localhost/", "http://127.0.0.1/", "http://10.1.2.3/", "http://192.168.1.1/",
            "http://172.20.0.1/", "http://169.254.1.1/", "https://printer.local/", "http://[::1]/",
            "http://2130706433/",
            "not a url", "example.com",
        ] {
            XCTAssertThrowsError(try RemindersPrivate.validatedLink(bad), bad)
        }
        XCTAssertNoThrow(try RemindersPrivate.validatedLink("http://8.8.8.8/"))
        XCTAssertNoThrow(try RemindersPrivate.validatedLink("http://172.32.0.1/"))
    }

    func testMoreLinkSchemesAndSpellingsAreRefused() throws {
        for bad in [
            "ftps://example.com/x", "telnet://example.com", "vbscript:msgbox(1)", "ws://example.com/socket",
            "wss://example.com/socket", "JAVASCRIPT:alert(1)", "https://user:secret@example.com/",
            "https://localhost./", "https://example.com/a b", "https://example.com/\u{7}",
        ] {
            XCTAssertThrowsError(try RemindersPrivate.validatedLink(bad), bad)
        }
        XCTAssertNoThrow(try RemindersPrivate.validatedLink("things:///add?title=x"))
        XCTAssertNoThrow(try RemindersPrivate.validatedLink("x-apple-reminderkit://REMCDReminder/\(id1)"))
    }

    func testAHostNameThatResolvesToAPrivateAddressIsRefused() async throws {
        func verify(_ link: String, _ addresses: [String]?) async -> String? {
            do {
                try await RemindersPrivate.verifyResolution(of: link) { _ in addresses }
                return nil
            } catch {
                return (error as? RemindersInputError)?.code
            }
        }
        let accepted = await verify(
            "https://example.com/",
            ["93.184.216.34", "2606:2800:21f:cb07:6820:80da:af6b:8b2c"]
        )
        let loopback = await verify("https://example.com/", ["93.184.216.34", "127.0.0.1"])
        let mapped = await verify("https://example.com/", ["::ffff:10.0.0.1"])
        let linkLocal = await verify("https://example.com/", ["fe80::1"])
        let unresolved = await verify("https://example.com/", nil)
        let empty = await verify("https://example.com/", [])
        XCTAssertNil(accepted)
        XCTAssertEqual(loopback, "invalid_url")
        XCTAssertEqual(mapped, "invalid_url")
        XCTAssertEqual(linkLocal, "invalid_url")
        XCTAssertEqual(unresolved, "invalid_url")
        XCTAssertEqual(empty, "invalid_url")
        // Address literals and app links are judged by the text alone, so nothing is looked up for them.
        for link in ["http://8.8.8.8/", "http://[2606:4700::1111]/", "obsidian://open?vault=Notes"] {
            let looked = await verify(link, nil)
            XCTAssertNil(looked, link)
        }
    }

    func testAddLinkLooksTheHostUpBeforeTheBridge() async throws {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        defaults.set(true, forKey: RemindersPrivate.settingKey)
        var reachedBridge = false
        do {
            _ = try await RemindersPrivate.run(
                tool: "reminders_add_link",
                arguments: ["id": id1, "url": "https://sneaky.example/"],
                defaults: defaults,
                performer: { _ in
                    reachedBridge = true
                    return ["verified": true]
                },
                resolver: { _ in ["192.168.1.20"] }
            )
            XCTFail("a private address must be refused")
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_url")
        }
        XCTAssertFalse(reachedBridge)
    }

    func testAddLinkRequest() throws {
        let r = try request("reminders_add_link", ["id": id1, "url": "https://example.com"])
        XCTAssertEqual(r.action, "link.add")
        XCTAssertEqual(r.args["url"] as? String, "https://example.com")
        assertFails("reminders_add_link", ["id": id1, "url": "http://10.0.0.1"], code: "invalid_url")
        assertFails("reminders_add_link", ["id": id1], code: "missing_url")
    }

    // MARK: - Flags

    func testFlagNeedsAChangeAndRealBooleans() throws {
        let r = try request("reminders_flag", ["id": id1, "flagged": true, "urgent": false])
        XCTAssertEqual(r.args["flagged"] as? Bool, true)
        XCTAssertEqual(r.args["urgent"] as? Bool, false)
        assertFails("reminders_flag", ["id": id1], code: "missing_change")
        assertFails("reminders_flag", ["id": id1, "flagged": "yes"], code: "invalid_flagged")
        assertFails("reminders_flag", ["id": id1, "flagged": 1], code: "invalid_flagged")
    }

    // MARK: - Sections

    func testSectionRequests() throws {
        XCTAssertEqual(
            try request("reminders_sections", ["action": "list", "list": "Work"]).args["mode"] as? String,
            "list"
        )
        let create = try request("reminders_sections", ["action": "create", "list_id": id1, "name": "Next"])
        XCTAssertEqual(create.args["name"] as? String, "Next")
        let rename = try request(
            "reminders_sections",
            ["action": "rename", "list": "Work", "section": "Next", "name": "Later"]
        )
        XCTAssertEqual(rename.args["section"] as? String, "Next")
        let assign = try request("reminders_sections", ["action": "assign", "id": id1, "section_id": id2])
        XCTAssertEqual(assign.args["section_id"] as? String, id2)
        assertFails("reminders_sections", ["action": "create", "list": "Work"], code: "missing_name")
        assertFails("reminders_sections", ["action": "delete", "list": "Work"], code: "missing_section")
        assertFails(
            "reminders_sections",
            ["action": "delete", "list": "Work", "section": "A", "section_id": id2],
            code: "conflicting_section"
        )
        assertFails("reminders_sections", ["action": "assign", "id": id1], code: "missing_section")
    }

    func testTakingAReminderOutOfItsSection() throws {
        let unassign = try request("reminders_sections", ["action": "unassign", "id": id1])
        XCTAssertEqual(unassign.args["mode"] as? String, "unassign")
        XCTAssertEqual(unassign.args["id"] as? String, id1)
        XCTAssertNil(unassign.args["section"])
        assertFails("reminders_sections", ["action": "unassign"], code: "missing_id")
        assertFails("reminders_sections", ["action": "unassign", "id": "nope"], code: "invalid_id")
        // The reminder leaves the section it is in, so naming one would be a different request.
        assertFails("reminders_sections", ["action": "unassign", "id": id1, "section": "A"], code: "invalid_arguments")
        assertFails("reminders_sections", ["action": "unassign", "id": id1, "list": "Work"], code: "invalid_arguments")
        // It changes a reminder, so it follows the switch for updating one, and it counts as a write.
        XCTAssertEqual(
            RemindersPrivate.governingSwitch(
                tool: "reminders_sections",
                arguments: ["action": "unassign", "id": id1]
            ),
            "reminders_update"
        )
        XCTAssertTrue(RemindersPrivate.isWrite(tool: "reminders_sections", arguments: ["action": "unassign"]))
    }

    // MARK: - Subtasks

    func testSubtaskRequests() throws {
        XCTAssertEqual(
            try request("reminders_subtasks", ["action": "create", "parent_id": id1, "title": " Draft "]).args["title"]
                as? String,
            "Draft"
        )
        let nest = try request("reminders_subtasks", ["action": "move", "id": id1, "parent_id": id2])
        XCTAssertEqual(nest.args["top_level"] as? Bool, false)
        let top = try request("reminders_subtasks", ["action": "move", "id": id1, "top_level": true])
        XCTAssertEqual(top.args["top_level"] as? Bool, true)
        XCTAssertNil(top.args["parent_id"])
        assertFails("reminders_subtasks", ["action": "move", "id": id1], code: "invalid_arguments")
        assertFails(
            "reminders_subtasks",
            ["action": "move", "id": id1, "parent_id": id2, "top_level": true],
            code: "invalid_arguments"
        )
        assertFails("reminders_subtasks", ["action": "create", "parent_id": id1], code: "missing_title")
    }

    // MARK: - List appearance

    func testAppearance() throws {
        XCTAssertEqual(
            try request("reminders_list_appearance", ["list": "Work", "icon": "education3"]).args["icon"] as? String,
            "education3"
        )
        XCTAssertEqual(
            try request("reminders_list_appearance", ["list_id": id1, "emoji": "🎯"]).args["emoji"] as? String,
            "🎯"
        )
        assertFails("reminders_list_appearance", ["list": "Work"], code: "invalid_arguments")
        assertFails(
            "reminders_list_appearance",
            ["list": "Work", "icon": "education3", "emoji": "🎯"],
            code: "invalid_arguments"
        )
        assertFails("reminders_list_appearance", ["list": "Work", "icon": "star.fill"], code: "invalid_icon")
        assertFails("reminders_list_appearance", ["list": "Work", "icon": "Education3"], code: "invalid_icon")
        assertFails("reminders_list_appearance", ["list": "Work", "emoji": "ab"], code: "invalid_emoji")
        assertFails("reminders_list_appearance", ["icon": "education3"], code: "missing_list")
    }

    func testEmojiAndEmblemChecks() {
        XCTAssertTrue(RemindersPrivate.isSingleEmoji("🎯"))
        XCTAssertTrue(RemindersPrivate.isSingleEmoji("👨‍👩‍👧"))
        XCTAssertFalse(RemindersPrivate.isSingleEmoji("a"))
        XCTAssertFalse(RemindersPrivate.isSingleEmoji("5"))
        XCTAssertFalse(RemindersPrivate.isSingleEmoji("🎯🎯"))
        XCTAssertTrue(RemindersPrivate.isEmblemName("education3"))
        XCTAssertFalse(RemindersPrivate.isEmblemName(""))
        XCTAssertFalse(RemindersPrivate.isEmblemName("3abc"))
    }

    // MARK: - Groups

    func testGroupRequests() throws {
        XCTAssertEqual(try request("reminders_groups", ["action": "list"]).args["mode"] as? String, "list")
        let create = try request("reminders_groups", ["action": "create", "name": "Writing", "add_lists": ["A", "B"]])
        XCTAssertEqual(create.args["add_lists"] as? [String], ["A", "B"])
        XCTAssertEqual(
            try request("reminders_groups", ["action": "rename", "group": "Writing", "name": "Drafts"]).args["name"]
                as? String,
            "Drafts"
        )
        let add = try request("reminders_groups", ["action": "add_list", "group_id": id1, "list": "Ideas"])
        XCTAssertEqual(add.args["list"] as? String, "Ideas")
        assertFails("reminders_groups", ["action": "create"], code: "missing_name")
        assertFails("reminders_groups", ["action": "create", "name": "G", "add_lists": []], code: "invalid_add_lists")
        assertFails("reminders_groups", ["action": "delete"], code: "missing_group")
        assertFails("reminders_groups", ["action": "add_list", "group": "G"], code: "missing_list")
    }

    // MARK: - Smart lists and templates

    func testSmartListRequests() throws {
        let tags = try request(
            "reminders_smart_lists",
            ["action": "create", "name": "Focus", "tags": ["#work", "deep"]]
        )
        let filter = tags.args["filter"] as? [String: Any]
        let inner = (filter?["hashtags"] as? [String: Any])?["hashtags"] as? [String: Any]
        XCTAssertEqual(inner?["operation"] as? String, "or")
        XCTAssertEqual(inner?["include"] as? [String], ["work", "deep"])
        XCTAssertEqual((inner?["exclude"] as? [String])?.count, 0)
        let raw = try request(
            "reminders_smart_lists",
            ["action": "create", "name": "Raw", "filter": ["flagged": true]]
        )
        XCTAssertNotNil(raw.args["filter"] as? [String: Any])
        assertFails("reminders_smart_lists", ["action": "create", "name": "x"], code: "invalid_arguments")
        assertFails(
            "reminders_smart_lists",
            ["action": "create", "name": "x", "tags": ["a"], "filter": ["a": 1]],
            code: "invalid_arguments"
        )
        assertFails(
            "reminders_smart_lists",
            ["action": "create", "name": "x", "filter": [String: Any]()],
            code: "invalid_filter"
        )
        XCTAssertEqual(
            try request("reminders_smart_lists", ["action": "delete", "smart_list": "Focus"]).args["smart_list"]
                as? String,
            "Focus"
        )
        assertFails("reminders_smart_lists", ["action": "delete"], code: "missing_smart_list")
    }

    func testTemplateRequests() throws {
        let create = try request("reminders_templates", ["action": "create", "name": "Packing", "list": "Trip"])
        XCTAssertEqual(create.args["include_completed"] as? Bool, false)
        XCTAssertEqual(
            try request(
                "reminders_templates",
                ["action": "create", "name": "P", "list_id": id1, "include_completed": true]
            ).args["include_completed"] as? Bool,
            true
        )
        XCTAssertEqual(
            try request("reminders_templates", ["action": "apply", "template_id": id1]).args["template_id"] as? String,
            id1
        )
        assertFails("reminders_templates", ["action": "create", "name": "P"], code: "missing_list")
        assertFails("reminders_templates", ["action": "apply"], code: "missing_template")
        assertFails(
            "reminders_templates",
            ["action": "delete", "template": "A", "template_id": id1],
            code: "conflicting_template"
        )
    }

    func testRestoreAndGetRequests() throws {
        XCTAssertEqual(try request("reminders_restore", ["id": id1, "list": "Work"]).args["list"] as? String, "Work")
        XCTAssertNil(try request("reminders_restore", ["id": id1]).args["list"])
        XCTAssertEqual(try request("reminders_get_private", ["id": id1]).action, "reminder.info")
        assertFails("reminders_nope", [:], code: "unknown_tool")
    }

    // MARK: - Responses

    func testParseSuccessAndError() throws {
        let ok = try RemindersPrivate.parse(response: #"{"ok":true,"result":{"verified":true,"tags":["a"]}}"#)
        XCTAssertEqual(ok["tags"] as? [String], ["a"])
        XCTAssertThrowsError(
            try RemindersPrivate.parse(
                response: #"{"ok":false,"error":{"code":"reminderkit_changed","message":"gone"}}"#
            )
        ) { error in
            XCTAssertEqual((error as? RemindersInputError)?.code, "reminderkit_changed")
            XCTAssertEqual((error as? RemindersInputError)?.message, "gone")
        }
        XCTAssertThrowsError(try RemindersPrivate.parse(response: "")) { error in
            XCTAssertEqual((error as? RemindersInputError)?.code, "bridge_failed")
        }
        XCTAssertThrowsError(try RemindersPrivate.parse(response: "[1]"))
    }

    func testShapeAddsVerifiedAndWarnsOnWrites() {
        let good = RemindersPrivate.shape(["verified": true], isWrite: true)
        XCTAssertEqual(good["verified"] as? Bool, true)
        XCTAssertNil(good["warning"])
        let bad = RemindersPrivate.shape(["verified": false], isWrite: true)
        XCTAssertEqual(bad["verified"] as? Bool, false)
        XCTAssertNotNil(bad["warning"])
        let missing = RemindersPrivate.shape([:], isWrite: true)
        XCTAssertEqual(missing["verified"] as? Bool, false)
        let read = RemindersPrivate.shape(["tags": []], isWrite: false)
        XCTAssertNil(read["verified"])
    }

    func testWhichCallsWrite() {
        XCTAssertFalse(RemindersPrivate.isWrite(tool: "reminders_get_private", arguments: [:]))
        XCTAssertFalse(RemindersPrivate.isWrite(tool: "reminders_tags", arguments: ["action": "list"]))
        XCTAssertTrue(RemindersPrivate.isWrite(tool: "reminders_tags", arguments: ["action": "add"]))
        XCTAssertFalse(RemindersPrivate.isWrite(tool: "reminders_groups", arguments: ["action": "list"]))
        XCTAssertTrue(RemindersPrivate.isWrite(tool: "reminders_flag", arguments: [:]))
        XCTAssertTrue(RemindersPrivate.isWrite(tool: "reminders_restore", arguments: [:]))
        for tool in RemindersPrivate.readActions.keys {
            XCTAssertTrue(RemindersPrivate.isWrite(tool: tool, arguments: [:]), tool)
            XCTAssertTrue(RemindersPrivate.isWrite(tool: tool, arguments: ["action": "purge"]), tool)
            XCTAssertTrue(RemindersPrivate.isWrite(tool: tool, arguments: ["action": 1]), tool)
        }
    }

    // MARK: - "Allow tools that make changes" off

    private struct PrivateReminders: Service, @unchecked Sendable {
        let defaults: UserDefaults
        var tools: [Tool] {
            return [
                RemindersPrivateTools.tagsTool(defaults: defaults),
                RemindersPrivateTools.sectionsTool(defaults: defaults),
                RemindersPrivateTools.subtasksTool(defaults: defaults),
                RemindersPrivateTools.groupsTool(defaults: defaults),
                RemindersPrivateTools.smartListsTool(defaults: defaults),
                RemindersPrivateTools.templatesTool(defaults: defaults),
                RemindersPrivateTools.flag,
            ]
        }
    }

    /// Private features are turned off, so a call that passes the write gate stops at that setting,
    /// before any ReminderKit call.
    private func privateReminders(writes: Bool) -> PrivateReminders {
        let service = PrivateReminders(
            defaults: TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        )
        service.defaults.set(false, forKey: RemindersPrivate.settingKey)
        // The service's gate reads its own name; the private tools read `RemindersService`.
        ServiceWrites.setEnabled(writes, serviceID: service.serviceID, defaults: service.defaults)
        ServiceWrites.setEnabled(writes, serviceID: "RemindersService", defaults: service.defaults)
        return service
    }

    private func outcome(
        _ tool: Tool,
        _ action: String?,
        in service: PrivateReminders,
        isToolAllowed: (@Sendable (Tool) async -> Bool)? = nil
    ) async -> String {
        var arguments: [String: Value] = [:]
        if let action { arguments["action"] = .string(action) }
        do {
            _ = try await ToolCallApproval.execute(
                tool: tool,
                in: service,
                arguments: arguments,
                clientName: nil,
                defaults: service.defaults,
                isToolAllowed: isToolAllowed
            )
            return "ran"
        } catch is WritesDisabledError {
            return "refused"
        } catch let error as RemindersInputError {
            return error.code
        } catch {
            return "\(error)"
        }
    }

    func testWritesOffKeepsOnlyTheListActions() async throws {
        let service = privateReminders(writes: false)
        let listed = service.listedTools(defaults: service.defaults)
        XCTAssertEqual(Set(listed.map(\.name)), Set(RemindersPrivate.readActions.keys))
        for tool in listed {
            XCTAssertEqual(tool.annotations.readOnlyHint, true, tool.name)
            XCTAssertEqual(tool.annotations.destructiveHint, false, tool.name)
            let read = await outcome(tool, "list", in: service)
            XCTAssertEqual(read, "private_disabled", tool.name)
        }
        let writes = [
            "reminders_tags": ["add", "set", "remove", "clear"],
            "reminders_sections": ["create", "rename", "delete", "assign", "unassign"],
            "reminders_subtasks": ["create", "move"],
            "reminders_groups": ["create", "rename", "delete", "add_list", "remove_list", "move_list"],
            "reminders_smart_lists": ["create", "delete"],
            "reminders_templates": ["create", "apply", "delete"],
        ]
        for tool in service.tools {
            let known: [String?] = writes[tool.name] ?? []
            for action in known + [" DELETE ", "purge", nil] {
                let result = await outcome(tool, action, in: service)
                XCTAssertEqual(result, "refused", "\(tool.name) \(action ?? "no action")")
            }
        }
    }

    func testWritesOnOffersTheWholeTool() async {
        let service = privateReminders(writes: true)
        XCTAssertEqual(service.listedTools(defaults: service.defaults).count, service.tools.count)
        for tool in service.tools {
            XCTAssertEqual(tool.annotations.readOnlyHint, false, tool.name)
            let result = await outcome(tool, "delete", in: service)
            XCTAssertNotEqual(result, "refused", tool.name)
        }
    }

    func testAReadOnlyTokenCannotWriteWhenWritesAreTurnedOnMidCall() async throws {
        let service = privateReminders(writes: false)
        let tool = try XCTUnwrap(service.tools.first { $0.name == "reminders_tags" })
        let result = await outcome(tool, "add", in: service) { tool in
            let isAllowed = ToolPermissions.readOnly.allows(tool)
            ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: service.defaults)
            ServiceWrites.setEnabled(true, serviceID: "RemindersService", defaults: service.defaults)
            return isAllowed
        }
        XCTAssertEqual(result, "refused")
    }

    func testPrivateToolsReadTheRemindersWriteSetting() {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        let service = RemindersService()
        XCTAssertEqual(
            RemindersPrivate.writesEnabled(in: defaults),
            service.areWritesEnabled(defaults: defaults)
        )
        for isEnabled in [false, true] {
            ServiceWrites.setEnabled(isEnabled, serviceID: service.serviceID, defaults: defaults)
            XCTAssertEqual(RemindersPrivate.writesEnabled(in: defaults), isEnabled)
        }
    }

    func testRequestJSONIsSortedAndValid() throws {
        let r = RemindersPrivate.Request(action: "flags", args: ["id": id1, "flagged": true])
        XCTAssertEqual(r.json, #"{"action":"flags","args":{"flagged":true,"id":"\#(id1)"}}"#)
    }

    // MARK: - Coverage and status

    func testPrivateToolsCoverEngineToolsOnlyWhileTheSettingIsOn() {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        let offered: Set<String> = ["reminders_flag", "reminders_create", "reminders_tags"]
        defaults.set(false, forKey: RemindersPrivate.settingKey)
        XCTAssertEqual(RemindersPrivate.coveringTools(among: offered, defaults: defaults), ["reminders_create"])
        defaults.set(true, forKey: RemindersPrivate.settingKey)
        XCTAssertEqual(RemindersPrivate.coveringTools(among: offered, defaults: defaults), offered)
    }

    func testTheListOfPrivateToolNamesMatchesTheTools() {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        let tools = [
            RemindersPrivateTools.tagsTool(defaults: defaults),
            RemindersPrivateTools.addLink,
            RemindersPrivateTools.flag,
            RemindersPrivateTools.getPrivate,
            RemindersPrivateTools.sectionsTool(defaults: defaults),
            RemindersPrivateTools.subtasksTool(defaults: defaults),
            RemindersPrivateTools.listAppearance,
            RemindersPrivateTools.groupsTool(defaults: defaults),
            RemindersPrivateTools.smartListsTool(defaults: defaults),
            RemindersPrivateTools.templatesTool(defaults: defaults),
            RemindersPrivateTools.restore,
            RemindersPrivateTools.listPin,
            RemindersPrivateTools.sharees,
            RemindersPrivateTools.listSharing,
            RemindersPrivateTools.recentlyDeleted,
            RemindersPrivateTools.flagged { .null },
            RemindersPrivateTools.urgent { .null },
            RemindersPrivateTools.move,
            RemindersPrivateTools.assign,
            RemindersPrivateTools.earlyReminder,
            RemindersPrivateTools.messagingContact,
            RemindersPrivateTools.attachments,
            RemindersPrivateTools.attachmentAdd,
            RemindersPrivateTools.smartListItems { _ in .null },
            RemindersPrivateTools.smartFilterPreview { _ in .null },
            RemindersPrivateTools.exportReminders { _ in .null },
            RemindersPrivateTools.importReminders { _ in .null },
            RemindersPrivateTools.stats { _ in .null },
        ]
        XCTAssertEqual(Set(tools.map(\.name)), RemindersPrivate.toolNames)
    }

    // MARK: - Assignment, early reminders, messaging contacts, attachments

    func testAssignRequests() throws {
        let byID = try request("reminders_assign", ["action": "set", "id": id1, "sharee_id": id2])
        XCTAssertEqual(byID.action, "assignment")
        XCTAssertEqual(byID.args["mode"] as? String, "set")
        XCTAssertEqual(byID.args["sharee_id"] as? String, id2)
        let byAddress = try request("reminders_assign", ["action": "set", "id": id1, "address": "ada@example.com"])
        XCTAssertEqual(byAddress.args["address"] as? String, "ada@example.com")
        let byName = try request("reminders_assign", ["action": "set", "id": id1, "name": "Ada Lovelace"])
        XCTAssertEqual(byName.args["name"] as? String, "Ada Lovelace")
        let clear = try request("reminders_assign", ["action": "clear", "id": id1])
        XCTAssertEqual(clear.args["mode"] as? String, "clear")
        XCTAssertNil(clear.args["sharee_id"])
        assertFails("reminders_assign", ["action": "set", "id": id1], code: "invalid_arguments")
        assertFails(
            "reminders_assign",
            ["action": "set", "id": id1, "sharee_id": id2, "name": "Ada"],
            code: "invalid_arguments"
        )
        assertFails("reminders_assign", ["action": "clear", "id": id1, "sharee_id": id2], code: "invalid_arguments")
        assertFails("reminders_assign", ["action": "set", "id": id1, "sharee_id": "x"], code: "invalid_sharee_id")
        assertFails("reminders_assign", ["action": "bogus", "id": id1], code: "invalid_action")
    }

    func testEarlyReminderRequests() throws {
        let minutes = try request("reminders_early_reminder", ["id": id1, "early_reminder": "15m"])
        XCTAssertEqual(minutes.action, "early")
        XCTAssertEqual(minutes.args["unit"] as? Int, 0)
        XCTAssertEqual(minutes.args["count"] as? Int, -15)
        let days = try request("reminders_early_reminder", ["id": id1, "early_reminder": "2d"])
        XCTAssertEqual(days.args["unit"] as? Int, 2)
        XCTAssertEqual(days.args["count"] as? Int, -2)
        let clear = try request("reminders_early_reminder", ["id": id1, "early_reminder": "clear"])
        XCTAssertEqual(clear.args["mode"] as? String, "clear")
        XCTAssertNil(clear.args["unit"])
        assertFails("reminders_early_reminder", ["id": id1, "early_reminder": "15"], code: "invalid_early_reminder")
        assertFails("reminders_early_reminder", ["id": id1], code: "missing_early_reminder")
        assertFails("reminders_early_reminder", ["id": id1, "early_reminder": "5x"], code: "invalid_early_reminder")
    }

    func testAttachmentsRequests() throws {
        let list = try request("reminders_attachments", ["action": "list", "id": id1])
        XCTAssertEqual(list.action, "attachments.list")
        let get = try request("reminders_attachments", ["action": "get", "id": id1, "index": 2])
        XCTAssertEqual(get.action, "attachments.data")
        XCTAssertEqual(get.args["index"] as? Int, 2)
        assertFails("reminders_attachments", ["action": "get", "id": id1], code: "missing_index")
        assertFails(
            "reminders_attachments",
            ["action": "list", "id": id1, "index": 0],
            code: "invalid_arguments"
        )
        assertFails("reminders_attachments", ["action": "get", "id": id1, "index": 501], code: "invalid_index")
        XCTAssertFalse(
            RemindersPrivate.isWrite(
                tool: "reminders_attachments",
                arguments: ["action": "get", "id": id1, "index": 0]
            )
        )
    }

    func testAttachmentAddRequests() throws {
        let png = try request("reminders_attachment_add", ["id": id1, "mimeType": "image/png", "data": "aGVsbG8="])
        XCTAssertEqual(png.action, "attachments.add")
        XCTAssertEqual(png.args["filename"] as? String, "image.png")
        XCTAssertEqual(png.args["dataBase64"] as? String, "aGVsbG8=")
        let jpeg = try request("reminders_attachment_add", ["id": id1, "mimeType": "image/jpeg", "data": "aGVsbG8="])
        XCTAssertEqual(jpeg.args["filename"] as? String, "image.jpg")
        assertFails(
            "reminders_attachment_add",
            ["id": id1, "mimeType": "image/gif", "data": "aGVsbG8="],
            code: "invalid_mimeType"
        )
        assertFails(
            "reminders_attachment_add",
            ["id": id1, "mimeType": "image/png", "data": "not base64!!"],
            code: "invalid_image_data"
        )
        assertFails(
            "reminders_attachment_add",
            ["id": id1, "mimeType": "image/png", "data": ""],
            code: "missing_data"
        )
        let tooLong = String(repeating: "A", count: 12 * 1024 * 1024 + 1)
        assertFails(
            "reminders_attachment_add",
            ["id": id1, "mimeType": "image/png", "data": tooLong],
            code: "image_too_large"
        )
        let tooBig = Data(repeating: 0, count: RemindersPrivate.maxImageBytes + 1).base64EncodedString()
        assertFails(
            "reminders_attachment_add",
            ["id": id1, "mimeType": "image/png", "data": tooBig],
            code: "image_too_large"
        )
    }

    func testMessagingClassification() throws {
        let mixed = try RemindersPrivate.classifyMessaging(["Ada Lovelace", "ada@example.com", "+1 555 0100"])
        XCTAssertEqual(mixed.names, ["Ada Lovelace"])
        XCTAssertEqual(mixed.emails, ["ada@example.com"])
        XCTAssertEqual(mixed.phones, ["+1 555 0100"])
        let commas = try RemindersPrivate.classifyMessaging(["ada@example.com, +1 555 0100"])
        XCTAssertEqual(commas.emails, ["ada@example.com"])
        XCTAssertEqual(commas.phones, ["+1 555 0100"])
        XCTAssertTrue(commas.names.isEmpty)
        let person = try RemindersPrivate.classifyMessaging(["Voorhees, John"])
        XCTAssertEqual(person.names, ["Voorhees, John"])
        let deduped = try RemindersPrivate.classifyMessaging(
            ["ADA@example.com", "ada@example.com", "+1 555 0100", "+1 555 0100"]
        )
        XCTAssertEqual(deduped.emails, ["ADA@example.com"])
        XCTAssertEqual(deduped.phones, ["+1 555 0100"])
        XCTAssertThrowsError(try RemindersPrivate.classifyMessaging([String(repeating: "x", count: 513)])) { error in
            XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_messaging_contact")
        }
    }

    private func candidate(
        _ name: String,
        _ phones: [String] = [],
        _ emails: [String] = []
    ) -> RemindersPrivate.MessagingCandidate {
        .init(identifier: name, name: name, phones: phones, emails: emails)
    }

    func testMessagingResolution() throws {
        let lookup: RemindersPrivate.MessagingLookup = { name in
            switch name {
            case "Ada Lovelace":
                return [
                    self.candidate("Ada L.", ["+1 555 0101"]),
                    self.candidate("Ada Lovelace", [], ["ada@example.com"]),
                ]
            case "Bob":
                return [self.candidate("Bob Smith", ["+1 555 0102"])]
            case "Sam":
                return [self.candidate("Sam A", ["+1 555 0103"]), self.candidate("Sam B", ["+1 555 0104"])]
            case "No Handles":
                return [self.candidate("No Handles")]
            default:
                return []
            }
        }
        let ada = try RemindersPrivate.resolveMessaging(names: ["Ada Lovelace"], lookup: lookup)
        XCTAssertEqual(ada.emails, ["ada@example.com"])
        XCTAssertTrue(ada.phones.isEmpty)
        let bob = try RemindersPrivate.resolveMessaging(names: ["Bob"], lookup: lookup)
        XCTAssertEqual(bob.phones, ["+1 555 0102"])
        for name in ["Sam", "Nobody", "No Handles"] {
            XCTAssertThrowsError(try RemindersPrivate.resolveMessaging(names: [name], lookup: lookup)) { error in
                let code = (error as? RemindersInputError)?.code
                XCTAssertEqual(code, name == "Sam" ? "contact_ambiguous" : "contact_not_found", "\(name)")
            }
        }
    }

    func testMessagingRequests() throws {
        let set = try request("reminders_messaging_contact", ["action": "set", "id": id1, "phones": ["+1 555 0100"]])
        XCTAssertEqual(set.action, "messaging")
        XCTAssertEqual(set.args["phones"] as? [String], ["+1 555 0100"])
        let clear = try request("reminders_messaging_contact", ["action": "clear", "id": id1])
        XCTAssertEqual(clear.args["mode"] as? String, "clear")
        assertFails("reminders_messaging_contact", ["action": "set", "id": id1], code: "invalid_messaging_contact")
        assertFails(
            "reminders_messaging_contact",
            ["action": "clear", "id": id1, "phones": ["+1 555 0100"]],
            code: "invalid_arguments"
        )
        // Names alone do not build a request: run() resolves them to handles first.
        assertFails(
            "reminders_messaging_contact",
            ["action": "set", "id": id1, "messaging_contact": ["Ada"]],
            code: "invalid_messaging_contact"
        )
    }

    func testRunResolvesMessagingContactNames() async throws {
        let defaults = try defaults(disabling: [])
        final class Box: @unchecked Sendable { var request: RemindersPrivate.Request? }
        let box = Box()
        let lookup: RemindersPrivate.MessagingLookup = { _ in
            [self.candidate("Ada Lovelace", ["+1 555 0100"], ["ada@example.com"])]
        }
        let reply = try await RemindersPrivate.run(
            tool: "reminders_messaging_contact",
            arguments: ["action": "set", "id": id1, "messaging_contact": ["Ada Lovelace"]],
            defaults: defaults,
            confirmer: Confirmations(.approved),
            performer: { request in
                box.request = request
                return ["verified": true]
            },
            messagingLookup: lookup
        )
        XCTAssertEqual(reply["verified"] as? Bool, true)
        XCTAssertEqual(box.request?.action, "messaging")
        XCTAssertEqual(box.request?.args["phones"] as? [String], ["+1 555 0100"])
        XCTAssertEqual(box.request?.args["emails"] as? [String], ["ada@example.com"])
        XCTAssertNil(box.request?.args["messaging_contact"])
    }

    func testMoveRequests() throws {
        let first = try request("reminders_move", ["action": "first", "id": id1])
        XCTAssertEqual(first.action, "reminder.move_order")
        XCTAssertEqual(first.args["mode"] as? String, "first")
        let before = try request("reminders_move", ["action": "before", "id": id1, "target_id": id2])
        XCTAssertEqual(before.args["target_id"] as? String, id2)
        let smart = try request(
            "reminders_move",
            ["action": "last", "id": id1, "smart_list_id": id2]
        )
        XCTAssertEqual(smart.args["smart_list_id"] as? String, id2)
        assertFails("reminders_move", ["action": "before", "id": id1], code: "missing_target_id")
        assertFails(
            "reminders_move",
            ["action": "first", "id": id1, "target_id": id2],
            code: "invalid_arguments"
        )
        assertFails(
            "reminders_move",
            ["action": "first", "id": id1, "smart_list": "Later", "smart_list_id": id2],
            code: "invalid_arguments"
        )
        assertFails(
            "reminders_move",
            ["action": "first", "id": id1, "smart_list": "Later"],
            code: "unresolved_smart_list"
        )
    }

    func testRunResolvesMoveSmartListName() async throws {
        let defaults = try defaults(disabling: [])
        final class Box: @unchecked Sendable { var actions: [String] = [] }
        let box = Box()
        let reply = try await RemindersPrivate.run(
            tool: "reminders_move",
            arguments: ["action": "first", "id": id1, "smart_list": "Later"],
            defaults: defaults,
            confirmer: Confirmations(.approved),
            performer: { request in
                box.actions.append(request.action)
                if request.action == "smart_lists" {
                    return ["smartLists": [["id": id2, "name": "Later"]]]
                }
                return ["id": id1, "verified": true]
            }
        )
        XCTAssertEqual(reply["verified"] as? Bool, true)
        XCTAssertEqual(box.actions, ["smart_lists", "reminder.move_order"])
    }

    private func inputs(probe: RemindersStatus.Probe, privateEnabled: Bool = true) -> RemindersStatus.Inputs {
        RemindersStatus.Inputs(
            access: "fullAccess",
            os: "Version 27.3",
            changesAllowed: true,
            privateEnabled: privateEnabled,
            probe: probe,
            switchedOff: ["reminders_update", "reminders_delete"],
            engineBundled: true,
            engineTools: 29,
            covered: [EngineCoverage(tool: "reminders_doctor", by: ["reminders_status"])],
            retired: []
        )
    }

    func testStatusReportsAPassingCheck() throws {
        let report = RemindersStatus.report(
            inputs(
                probe: .answered([
                    "loaded": true, "checked": 60, "missingClasses": [] as [String], "missingSelectors": [] as [String],
                ])
            )
        )
        let object = try XCTUnwrap(report.objectValue)
        XCTAssertEqual(object["access"], "fullAccess")
        XCTAssertEqual(object["switchedOffTools"], ["reminders_delete", "reminders_update"])
        let check = try XCTUnwrap(object["privateFeatures"]?.objectValue?["reminderKit"]?.objectValue)
        XCTAssertEqual(check["ran"], true)
        XCTAssertEqual(check["ok"], true)
        XCTAssertEqual(check["checked"], 60)
        let engine = try XCTUnwrap(object["engine"]?.objectValue)
        XCTAssertEqual(engine["tools"], 29)
        XCTAssertEqual(engine["covered"], [["tool": "reminders_doctor", "by": ["reminders_status"]]])
    }

    func testStatusNamesWhatAppleTookAway() throws {
        let report = RemindersStatus.report(
            inputs(
                probe: .answered([
                    "loaded": true, "checked": 60, "missingClasses": ["REMGone"],
                    "missingSelectors": ["-[REMStore fetchGone]"],
                ])
            )
        )
        let check = try XCTUnwrap(report.objectValue?["privateFeatures"]?.objectValue?["reminderKit"]?.objectValue)
        XCTAssertEqual(check["ok"], false)
        XCTAssertEqual(check["missingClasses"], ["REMGone"])
        XCTAssertEqual(check["missingSelectors"], ["-[REMStore fetchGone]"])
        // A framework that didn't load is never a pass, even with nothing listed as missing.
        let unloaded = RemindersStatus.report(
            inputs(
                probe: .answered(["loaded": false, "checked": 0, "missingClasses": [] as [String]])
            )
        )
        XCTAssertEqual(unloaded.objectValue?["privateFeatures"]?.objectValue?["reminderKit"]?.objectValue?["ok"], false)
    }

    func testStatusRunsTheCheckOnlyWhileTheSettingIsOn() async throws {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        var requests: [String] = []
        let performer: (RemindersPrivate.Request) async throws -> [String: Any] = { request in
            requests.append(request.action)
            return ["loaded": true]
        }
        defaults.set(false, forKey: RemindersPrivate.settingKey)
        let off = await RemindersStatus.probe(defaults: defaults, performer: performer)
        guard case .skipped = off else { return XCTFail("the check must not run while the setting is off") }
        XCTAssertTrue(requests.isEmpty)

        defaults.set(true, forKey: RemindersPrivate.settingKey)
        let on = await RemindersStatus.probe(defaults: defaults, performer: performer)
        guard case .answered = on else { return XCTFail("the check should have run") }
        XCTAssertEqual(requests, ["probe"])

        let failed = await RemindersStatus.probe(defaults: defaults) { _ in
            throw RemindersInputError(code: "bridge_missing", message: "No bridge.")
        }
        guard case .failed(let code, _) = failed else { return XCTFail("the failure should be reported") }
        XCTAssertEqual(code, "bridge_missing")
        let report = RemindersStatus.report(inputs(probe: failed))
        XCTAssertEqual(
            report.objectValue?["privateFeatures"]?.objectValue?["reminderKit"]?.objectValue?["error"],
            "bridge_missing"
        )
    }

    func testStatusNamesEachAccessState() {
        XCTAssertEqual(
            (0 ... 5).map(RemindersStatus.accessName),
            ["notDetermined", "restricted", "denied", "fullAccess", "writeOnly", "unknown"]
        )
    }

    // MARK: - Shared lists

    private let shared = ReminderListGate.List(identifier: lShared, title: "Shared")
    private let hidden = ReminderListGate.List(identifier: lHidden, title: "Secret")

    /// A gate with "Secret" hidden. Reminder `rShared` is in "Shared" and `rHidden` is in "Secret".
    private func gate(hides: Bool = true, canCheck: Bool = true) -> ReminderListGate {
        var selection = CalendarSelection()
        if hides { selection.setSelected(false, for: hidden.identifier) }
        return ReminderListGate(
            selection: selection,
            canCheck: canCheck,
            lists: { [self.shared, self.hidden] },
            listOfReminder: { [rShared: self.shared, rHidden: self.hidden][$0] }
        )
    }

    private func runGated(
        _ tool: String,
        _ args: [String: Any],
        gate: ReminderListGate,
        reply: [String: Any] = [:],
        replies: [String: [String: Any]] = [:],
        confirmer: Confirmations = Confirmations(.declined)
    ) async throws -> (result: [String: Any], bridgeCalls: [String]) {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        defaults.set(true, forKey: RemindersPrivate.settingKey)
        var calls: [String] = []
        let result = try await RemindersPrivate.run(
            tool: tool,
            arguments: args,
            defaults: defaults,
            confirmer: confirmer,
            performer: { request in
                calls.append(request.action)
                return replies[request.action] ?? reply
            },
            listGate: gate
        )
        return (result, calls)
    }

    private func assertRefused(
        _ tool: String,
        _ args: [String: Any],
        gate: ReminderListGate,
        reply: [String: Any] = [:],
        replies: [String: [String: Any]] = [:],
        code: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            let outcome = try await runGated(tool, args, gate: gate, reply: reply, replies: replies)
            XCTFail("expected a refusal, bridge calls: \(outcome.bridgeCalls)", file: file, line: line)
        } catch {
            if let code {
                XCTAssertEqual((error as? RemindersInputError)?.code, code, "\(error)", file: file, line: line)
            } else {
                XCTAssertEqual(
                    error as? CalendarSelectionError,
                    .notShared("Secret", kind: .reminderList),
                    "\(error)",
                    file: file,
                    line: line
                )
            }
        }
    }

    func testPrivateToolsRefuseAReminderInAListThatIsNotShared() async {
        await assertRefused("reminders_flag", ["id": rHidden, "flagged": true], gate: gate())
        await assertRefused("reminders_get_private", ["id": rHidden], gate: gate())
        await assertRefused("reminders_tags", ["action": "add", "id": rHidden, "tags": ["a"]], gate: gate())
        await assertRefused("reminders_add_link", ["id": rHidden, "url": "https://example.com"], gate: gate())
        await assertRefused("reminders_sections", ["action": "unassign", "id": rHidden], gate: gate())
        await assertRefused(
            "reminders_subtasks",
            ["action": "create", "parent_id": rHidden, "title": "t"],
            gate: gate()
        )
        // Nesting a shared reminder under a hidden one is a change to the hidden list's contents.
        await assertRefused(
            "reminders_subtasks",
            ["action": "move", "id": rShared, "parent_id": rHidden],
            gate: gate()
        )
    }

    func testPrivateToolsRefuseAListThatIsNotShared() async {
        await assertRefused("reminders_tags", ["action": "list", "list_id": lHidden], gate: gate())
        await assertRefused("reminders_sections", ["action": "list", "list": "secret"], gate: gate())
        await assertRefused("reminders_list_appearance", ["list": "Secret", "emoji": "🎯"], gate: gate())
        await assertRefused(
            "reminders_templates",
            ["action": "create", "name": "T", "list_id": lHidden],
            gate: gate()
        )
        await assertRefused(
            "reminders_restore",
            ["id": id1, "list": "Secret"],
            gate: gate(),
            replies: [ReminderListGate.reminderListAction: ["found": true, "listId": lShared]]
        )
        await assertRefused(
            "reminders_groups",
            ["action": "create", "name": "G", "add_lists": ["Secret"]],
            gate: gate()
        )
        await assertRefused(
            "reminders_groups",
            ["action": "add_list", "group": "G", "list_id": lHidden],
            gate: gate()
        )
    }

    func testPrivateToolsRefuseANameThatAHiddenListShares() async {
        let twin = ReminderListGate.List(identifier: lTwin, title: "secret")
        var twinGate = gate()
        twinGate.lists = { [self.shared, self.hidden, twin] }
        await assertRefused("reminders_sections", ["action": "list", "list": "Secret"], gate: twinGate)
    }

    func testPrivateToolsStillWorkOnSharedListsAndAReminderThatEventKitCannotFind() async throws {
        let ok = try await runGated("reminders_flag", ["id": rShared, "flagged": true], gate: gate())
        XCTAssertEqual(ok.bridgeCalls, ["flags"])
        let listed = try await runGated("reminders_tags", ["action": "list", "list": "Shared"], gate: gate())
        XCTAssertEqual(listed.bridgeCalls, ["tags.list"])
        // EventKit doesn't know this reminder, so ReminderKit says which list it is in first.
        let unknown = try await runGated(
            "reminders_get_private",
            ["id": id1],
            gate: gate(),
            replies: [ReminderListGate.reminderListAction: ["found": true, "listId": lShared]]
        )
        XCTAssertEqual(unknown.bridgeCalls, [ReminderListGate.reminderListAction, "reminder.info"])
    }

    // MARK: - Deleted reminders, smart lists, and templates

    func testRestoringADeletedReminderFromAHiddenListIsRefused() async {
        await assertRefused(
            "reminders_restore",
            ["id": id1],
            gate: gate(),
            replies: [ReminderListGate.reminderListAction: ["found": true, "listId": lHidden]]
        )
        // Naming a shared list to restore into doesn't let a hidden list's reminder out either.
        await assertRefused(
            "reminders_restore",
            ["id": id1, "list": "Shared"],
            gate: gate(),
            replies: [ReminderListGate.reminderListAction: ["found": true, "listId": lHidden]]
        )
        // A list that EventKit doesn't know but that was turned off counts as hidden.
        var gone = gate()
        gone.selection.setSelected(false, for: lTwin)
        await assertRefused(
            "reminders_restore",
            ["id": id1],
            gate: gone,
            replies: [ReminderListGate.reminderListAction: ["found": true, "listId": lTwin]],
            code: "list_not_shared"
        )
    }

    func testARestoreIsRefusedWhenReminderKitCannotNameTheList() async {
        await assertRefused(
            "reminders_restore",
            ["id": id1, "list": "Shared"],
            gate: gate(),
            replies: [ReminderListGate.reminderListAction: ["found": true, "listId": NSNull()]],
            code: "list_unknown"
        )
        await assertRefused(
            "reminders_restore",
            ["id": id1],
            gate: gate(),
            replies: [ReminderListGate.reminderListAction: ["found": false, "listId": NSNull()]],
            code: "list_unknown"
        )
    }

    func testRestoringADeletedReminderFromASharedListWorks() async throws {
        let outcome = try await runGated(
            "reminders_restore",
            ["id": id1],
            gate: gate(),
            replies: [
                ReminderListGate.reminderListAction: ["found": true, "listId": lShared],
                "restore": [
                    "id": id1, "restored": true, "verified": true,
                    "reminder": ["id": id1, "title": "Milk", "listId": lShared],
                ],
            ]
        )
        XCTAssertEqual(outcome.bridgeCalls, [ReminderListGate.reminderListAction, "restore"])
        XCTAssertEqual((outcome.result["reminder"] as? [String: Any])?["title"] as? String, "Milk")
    }

    func testAReminderInAReplyIsLeftOutUnlessItsListIsShared() {
        let hiddenReply = gate().filter([
            "restored": true, "reminder": ["id": id1, "title": "Secret thing", "listId": lHidden],
        ])
        XCTAssertTrue(hiddenReply["reminder"] is NSNull)
        let unnamed = gate().filter(["reminder": ["id": id1, "title": "Secret thing", "listId": NSNull()]])
        XCTAssertTrue(unnamed["reminder"] is NSNull)
        let shared = gate().filter(["reminder": ["id": id1, "title": "Milk", "listId": lShared]])
        XCTAssertNotNil(shared["reminder"] as? [String: Any])
        // Nothing is filtered while every list is shared.
        let open = gate(hides: false).filter(["reminder": ["id": id1, "listId": lHidden]])
        XCTAssertNotNil(open["reminder"] as? [String: Any])
    }

    private var smartListsReply: [String: Any] {
        [
            "smartLists": [
                ["id": g1, "name": "Hidden work", "filter": ["lists": ["include": [lHidden]]]],
                ["id": g2, "name": "Tagged", "filter": ["hashtags": ["hashtags": ["include": ["errand"]]]]],
            ]
        ]
    }

    func testSmartListsThatNameAHiddenListAreLeftOutAndRefused() async throws {
        let listed = try await runGated(
            "reminders_smart_lists",
            ["action": "list"],
            gate: gate(),
            reply: smartListsReply
        )
        let names = (listed.result["smartLists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["Tagged"])
        // A filter that names a hidden list, by identifier or by title, is refused before anything is made.
        for filter: [String: Any] in [["lists": ["include": [lHidden]]], ["lists": ["include": ["secret"]]]] {
            await assertRefused(
                "reminders_smart_lists",
                ["action": "create", "name": "S", "filter": filter],
                gate: gate(),
                code: "list_not_shared"
            )
        }
        let made = try await runGated(
            "reminders_smart_lists",
            ["action": "create", "name": "S", "filter": ["lists": ["include": [lShared]]]],
            gate: gate()
        )
        XCTAssertEqual(made.bridgeCalls, ["smart_lists"])
        // Pinning or deleting a smart list that names a hidden list is refused too.
        await assertRefused(
            "reminders_list_pin",
            ["smart_list": "hidden work"],
            gate: gate(),
            reply: smartListsReply,
            code: "list_not_shared"
        )
        await assertRefused(
            "reminders_smart_lists",
            ["action": "delete", "smart_list_id": g1],
            gate: gate(),
            reply: smartListsReply,
            code: "list_not_shared"
        )
        let deleted = try await runGated(
            "reminders_smart_lists",
            ["action": "delete", "smart_list": "Tagged"],
            gate: gate(),
            reply: smartListsReply
        )
        XCTAssertEqual(deleted.bridgeCalls, ["smart_lists", "smart_lists"])
    }

    private var templatesReply: [String: Any] {
        [
            "templates": [
                ["id": g1, "name": "Secret plan", "sourceListId": lHidden],
                ["id": g2, "name": "Packing", "sourceListId": lShared],
                ["id": rShared, "name": "Unknown", "sourceListId": NSNull()],
            ]
        ]
    }

    func testTemplatesFromAHiddenOrUnnamedListAreLeftOutAndRefused() async throws {
        let listed = try await runGated("reminders_templates", ["action": "list"], gate: gate(), reply: templatesReply)
        let names = (listed.result["templates"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["Packing"])
        for template in ["secret plan", "Unknown"] {
            await assertRefused(
                "reminders_templates",
                ["action": "apply", "template": template],
                gate: gate(),
                reply: templatesReply,
                code: "list_not_shared"
            )
        }
        await assertRefused(
            "reminders_templates",
            ["action": "delete", "template_id": g1],
            gate: gate(),
            reply: templatesReply,
            code: "list_not_shared"
        )
        let applied = try await runGated(
            "reminders_templates",
            ["action": "apply", "template": "Packing"],
            gate: gate(),
            reply: templatesReply
        )
        XCTAssertEqual(applied.bridgeCalls, ["templates", "templates"])
        // While every list is shared, templates are listed whatever ReminderKit records.
        let open = try await runGated(
            "reminders_templates",
            ["action": "list"],
            gate: gate(hides: false),
            reply: templatesReply
        )
        XCTAssertEqual((open.result["templates"] as? [[String: Any]])?.count, 3)
    }

    func testStatusCountsTheEnginesSwitchesToo() {
        let off: Set<String> = ["reminders_update", "reminders_today_numbered", "notes_search"]
        let names = [
            "reminders_update", "reminders_create", "reminders_today_numbered", "reminders_read", "notes_search",
        ]
        XCTAssertEqual(
            RemindersStatus.switchedOff(among: names, isDisabled: { off.contains($0) }),
            ["reminders_update", "reminders_today_numbered"]
        )
    }

    func testNothingIsCheckedWhileEveryListIsShared() async throws {
        var calls = 0
        var everything = gate(hides: false)
        everything.canCheck = false
        everything.listOfReminder = { _ in
            calls += 1
            return nil
        }
        let outcome = try await runGated("reminders_flag", ["id": rHidden, "flagged": true], gate: everything)
        XCTAssertEqual(outcome.bridgeCalls, ["flags"])
        XCTAssertEqual(calls, 0)
    }

    func testEveryCallIsRefusedWhenListsCannotBeChecked() async {
        await assertRefused(
            "reminders_flag",
            ["id": rShared, "flagged": true],
            gate: gate(canCheck: false),
            code: "lists_unchecked"
        )
    }

    private let groupsReply: [String: Any] = [
        "groups": [
            [
                "id": g1, "name": "Mixed",
                "lists": [["id": lShared, "name": "Shared"], ["id": lHidden, "name": "Secret"]],
            ],
            ["id": g2, "name": "Open", "lists": [["id": lShared, "name": "Shared"]]],
        ]
    ]

    func testGroupListsLeaveOutListsThatAreNotShared() async throws {
        let outcome = try await runGated("reminders_groups", ["action": "list"], gate: gate(), reply: groupsReply)
        let groups = try XCTUnwrap(outcome.result["groups"] as? [[String: Any]])
        let mixed = try XCTUnwrap(groups.first { $0["id"] as? String == g1 })
        let names = (mixed["lists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["Shared"])
        XCTAssertFalse(String(describing: outcome.result).contains("Secret"))
    }

    func testGroupResultsLeaveOutListsThatAreNotShared() {
        let filtered = gate().filter([
            "group": ["id": g1, "name": "Mixed", "lists": [["id": lHidden, "name": "Secret"]]],
            "verified": true,
        ])
        XCTAssertFalse(String(describing: filtered).contains("Secret"))
        XCTAssertEqual(filtered["verified"] as? Bool, true)
    }

    func testDeletingAGroupThatHoldsAListThatIsNotSharedIsRefused() async throws {
        await assertRefused(
            "reminders_groups",
            ["action": "delete", "group": "mixed"],
            gate: gate(),
            reply: groupsReply,
            code: "group_holds_unshared_lists"
        )
        await assertRefused(
            "reminders_groups",
            ["action": "delete", "group_id": g1],
            gate: gate(),
            reply: groupsReply,
            code: "group_holds_unshared_lists"
        )
        let open = try await runGated(
            "reminders_groups",
            ["action": "delete", "group": "Open"],
            gate: gate(),
            reply: groupsReply
        )
        XCTAssertEqual(open.bridgeCalls, ["groups", "groups"])
    }

    // MARK: - Sharing a list

    func testSharingRequests() throws {
        let invite = try request(
            "reminders_list_sharing",
            ["action": "invite", "list": "Trip", "address": "  Pat@Example.com "]
        )
        XCTAssertEqual(invite.action, RemindersPrivate.sharingAction)
        XCTAssertEqual(invite.args["mode"] as? String, "invite")
        XCTAssertEqual(invite.args["address"] as? String, "Pat@Example.com")
        XCTAssertEqual(invite.args["list"] as? String, "Trip")
        let phone = try request(
            "reminders_list_sharing",
            ["action": "invite", "list_id": id1, "address": "+1 (802) 555-0100"]
        )
        XCTAssertEqual(phone.args["address"] as? String, "+1 (802) 555-0100")
        let mailto = try request(
            "reminders_list_sharing",
            ["action": "invite", "list": "Trip", "address": "mailto:pat@example.com"]
        )
        XCTAssertEqual(mailto.args["address"] as? String, "pat@example.com")
        let remove = try request("reminders_list_sharing", ["action": "remove", "list": "Trip", "sharee_id": id2])
        XCTAssertEqual(remove.args["sharee_id"] as? String, id2)
        XCTAssertNil(remove.args["address"])

        assertFails("reminders_list_sharing", ["action": "invite", "list": "Trip"], code: "missing_address")
        assertFails("reminders_list_sharing", ["action": "invite", "address": "a@b.co"], code: "missing_list")
        for bad in ["pat", "pat@", "@example.com", "pat@example", "pat @example.com", "123", "555-0100x"] {
            assertFails(
                "reminders_list_sharing",
                ["action": "invite", "list": "Trip", "address": bad],
                code: "invalid_address"
            )
        }
        assertFails(
            "reminders_list_sharing",
            ["action": "invite", "list": "Trip", "address": "a@b.co", "sharee_id": id2],
            code: "invalid_arguments"
        )
        assertFails("reminders_list_sharing", ["action": "remove", "list": "Trip"], code: "invalid_arguments")
        assertFails(
            "reminders_list_sharing",
            ["action": "remove", "list": "Trip", "sharee_id": id2, "address": "a@b.co"],
            code: "invalid_arguments"
        )
        assertFails("reminders_list_sharing", ["action": "share", "list": "Trip"], code: "invalid_action")
        XCTAssertTrue(RemindersPrivate.isWrite(tool: "reminders_list_sharing", arguments: ["action": "invite"]))
        XCTAssertEqual(
            RemindersPrivate.governingSwitch(tool: "reminders_list_sharing", arguments: ["action": "remove"]),
            "reminders_lists_update"
        )
    }

    private var invitePreview: [String: Any] {
        [
            "action": "invite", "list": ["id": lShared, "name": "Shared"], "address": "pat@example.com",
            "listWasShared": false, "name": NSNull(),
        ]
    }

    func testAnInviteIsShownOnTheMacBeforeAnythingChanges() async throws {
        let confirmer = Confirmations(.approved)
        let outcome = try await runGated(
            "reminders_list_sharing",
            ["action": "invite", "list_id": lShared, "address": "pat@example.com"],
            gate: gate(hides: false),
            replies: [
                RemindersPrivate.sharingPreviewAction: invitePreview,
                RemindersPrivate.sharingAction: [
                    "changed": true, "verified": true, "shareURL": "https://www.icloud.com/share/x",
                ],
            ],
            confirmer: confirmer
        )
        XCTAssertEqual(outcome.bridgeCalls, [RemindersPrivate.sharingPreviewAction, RemindersPrivate.sharingAction])
        XCTAssertEqual(outcome.result["verified"] as? Bool, true)
        XCTAssertEqual(confirmer.requests.count, 1)
        let asked = try XCTUnwrap(confirmer.requests.first)
        XCTAssertEqual(asked.action, "Invite to List")
        let shown = Dictionary(uniqueKeysWithValues: asked.details.map { ($0.label, $0.value) })
        XCTAssertEqual(shown["List"], "Shared")
        XCTAssertEqual(shown["List ID"], lShared)
        XCTAssertEqual(shown["Invite"], "pat@example.com")
        XCTAssertNotNil(shown["What happens"])
    }

    func testADeclinedOrUnansweredInviteChangesNothing() async throws {
        for answer in [OutboundConfirmationAnswer.declined, .timedOut, .busy] {
            var calls: [String] = []
            let defaults = try XCTUnwrap(TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)"))
            do {
                _ = try await RemindersPrivate.run(
                    tool: "reminders_list_sharing",
                    arguments: ["action": "invite", "list": "Shared", "address": "pat@example.com"],
                    defaults: defaults,
                    confirmer: Confirmations(answer),
                    performer: { request in
                        calls.append(request.action)
                        return self.invitePreview
                    },
                    listGate: gate(hides: false)
                )
                XCTFail("\(answer) should stop the invite")
            } catch {
                XCTAssertTrue(error is OutboundConfirmationError, "\(error)")
            }
            XCTAssertEqual(calls, [RemindersPrivate.sharingPreviewAction], "\(answer)")
        }
    }

    func testRemovingSomeoneShowsWhoIsRemoved() async throws {
        let confirmer = Confirmations(.approved)
        let outcome = try await runGated(
            "reminders_list_sharing",
            ["action": "remove", "list": "Shared", "sharee_id": id2],
            gate: gate(),
            replies: [
                RemindersPrivate.sharingPreviewAction: [
                    "action": "remove", "list": ["id": lShared, "name": "Shared"], "address": "pat@example.com",
                    "name": "Pat Doe", "listWasShared": true,
                ],
                RemindersPrivate.sharingAction: ["changed": true, "verified": true],
            ],
            confirmer: confirmer
        )
        XCTAssertEqual(outcome.bridgeCalls, [RemindersPrivate.sharingPreviewAction, RemindersPrivate.sharingAction])
        let asked = try XCTUnwrap(confirmer.requests.first)
        XCTAssertEqual(asked.action, "Remove from List")
        let shown = Dictionary(uniqueKeysWithValues: asked.details.map { ($0.label, $0.value) })
        XCTAssertEqual(shown["Person"], "Pat Doe")
        XCTAssertEqual(shown["Remove"], "pat@example.com")
    }

    func testInvitingSomeoneAlreadyInTheShareAsksNothing() async throws {
        let confirmer = Confirmations(.declined)
        var preview = invitePreview
        preview["alreadyDone"] = true
        preview["changed"] = false
        preview["verified"] = true
        let outcome = try await runGated(
            "reminders_list_sharing",
            ["action": "invite", "list": "Shared", "address": "pat@example.com"],
            gate: gate(),
            replies: [RemindersPrivate.sharingPreviewAction: preview],
            confirmer: confirmer
        )
        XCTAssertEqual(outcome.bridgeCalls, [RemindersPrivate.sharingPreviewAction])
        XCTAssertTrue(confirmer.requests.isEmpty)
        XCTAssertEqual(outcome.result["changed"] as? Bool, false)
        XCTAssertEqual(outcome.result["verified"] as? Bool, true)
    }

    func testSharingAHiddenListIsRefusedBeforeAsking() async {
        await assertRefused(
            "reminders_list_sharing",
            ["action": "invite", "list": "Secret", "address": "pat@example.com"],
            gate: gate()
        )
        await assertRefused(
            "reminders_list_sharing",
            ["action": "remove", "list_id": lHidden, "address": "pat@example.com"],
            gate: gate()
        )
    }

    func testSharingStopsWhileListChangesAreSwitchedOff() async throws {
        let defaults = try defaults(disabling: ["reminders_lists_update"])
        let confirmer = Confirmations(.approved)
        var reachedBridge = false
        do {
            _ = try await RemindersPrivate.run(
                tool: "reminders_list_sharing",
                arguments: ["action": "invite", "list": "Shared", "address": "pat@example.com"],
                defaults: defaults,
                confirmer: confirmer
            ) { _ in
                reachedBridge = true
                return [:]
            }
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, "tool_disabled")
        }
        XCTAssertFalse(reachedBridge)
        XCTAssertTrue(confirmer.requests.isEmpty)
    }

    // MARK: - Recently Deleted

    func testRecentlyDeletedRequests() throws {
        let plain = try request("reminders_recently_deleted", [:])
        XCTAssertEqual(plain.action, RemindersPrivate.deletedAction)
        XCTAssertEqual(plain.args["limit"] as? Int, RemindersPrivate.defaultDeletedPage)
        XCTAssertEqual(plain.args["offset"] as? Int, 0)
        let paged = try request("reminders_recently_deleted", ["limit": 500, "offset": 20])
        XCTAssertEqual(paged.args["limit"] as? Int, 500)
        XCTAssertEqual(paged.args["offset"] as? Int, 20)
        assertFails("reminders_recently_deleted", ["limit": 0], code: "invalid_limit")
        assertFails("reminders_recently_deleted", ["limit": 501], code: "invalid_limit")
        assertFails("reminders_recently_deleted", ["limit": 2.5], code: "invalid_limit")
        assertFails("reminders_recently_deleted", ["limit": true], code: "invalid_limit")
        assertFails("reminders_recently_deleted", ["offset": -1], code: "invalid_offset")
        assertFails("reminders_recently_deleted", ["list": "Inbox"], code: "unknown_property")
        XCTAssertFalse(RemindersPrivate.isWrite(tool: "reminders_recently_deleted", arguments: [:]))
        XCTAssertNil(RemindersPrivate.governingSwitch(tool: "reminders_recently_deleted", arguments: [:]))
    }

    private func deletedRow(_ n: Int, list: Any) -> [String: Any] {
        ["id": "00000000-0000-4000-8000-00000000000\(n)", "title": "Deleted \(n)", "listId": list]
    }

    func testRecentlyDeletedComesInPages() async throws {
        let rows = (1 ... 5).map { deletedRow($0, list: lShared) }
        let outcome = try await runGated(
            "reminders_recently_deleted",
            ["limit": 2, "offset": 2],
            gate: gate(hides: false),
            reply: ["deleted": rows, "accountsRead": 1, "truncated": false]
        )
        XCTAssertEqual(outcome.bridgeCalls, [RemindersPrivate.deletedAction])
        let page = try XCTUnwrap(outcome.result["deleted"] as? [[String: Any]])
        XCTAssertEqual(page.compactMap { $0["title"] as? String }, ["Deleted 3", "Deleted 4"])
        XCTAssertEqual(outcome.result["total"] as? Int, 5)
        XCTAssertEqual(outcome.result["count"] as? Int, 2)
        XCTAssertEqual(outcome.result["hasMore"] as? Bool, true)
        XCTAssertEqual(outcome.result["nextOffset"] as? Int, 4)
        XCTAssertEqual(outcome.result["leftOut"] as? Int, 0)
        XCTAssertNil(outcome.result["verified"], "a read gets no verified flag")

        let last = RemindersPrivate.pageOfDeleted(["deleted": rows], limit: 2, offset: 4)
        XCTAssertEqual((last["deleted"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(last["hasMore"] as? Bool, false)
        XCTAssertTrue(last["nextOffset"] is NSNull)
        let past = RemindersPrivate.pageOfDeleted(["deleted": rows], limit: 2, offset: 9)
        XCTAssertEqual((past["deleted"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(past["total"] as? Int, 5)
    }

    func testRecentlyDeletedLeavesOutHiddenAndUnknownListsAndSaysHowMany() async throws {
        let rows = [
            deletedRow(1, list: lShared),
            deletedRow(2, list: lHidden),
            deletedRow(3, list: NSNull()),
            // A list EventKit doesn't know, such as one deleted too, follows the selection: it wasn't turned off.
            deletedRow(4, list: lTwin),
        ]
        let outcome = try await runGated(
            "reminders_recently_deleted",
            [:],
            gate: gate(),
            reply: ["deleted": rows, "accountsRead": 1, "truncated": false]
        )
        let kept = try XCTUnwrap(outcome.result["deleted"] as? [[String: Any]])
        XCTAssertEqual(kept.compactMap { $0["title"] as? String }, ["Deleted 1", "Deleted 4"])
        XCTAssertEqual(outcome.result["total"] as? Int, 2)
        XCTAssertEqual(outcome.result["leftOut"] as? Int, 2)
        XCTAssertNotNil(outcome.result["leftOutNote"] as? String)
        XCTAssertFalse(String(describing: outcome.result).contains("Deleted 2"))

        // With every list shared, nothing is left out, a reminder without a list included.
        let open = try await runGated(
            "reminders_recently_deleted",
            [:],
            gate: gate(hides: false),
            reply: ["deleted": rows, "accountsRead": 1, "truncated": false]
        )
        XCTAssertEqual(open.result["total"] as? Int, 4)
        XCTAssertEqual(open.result["leftOut"] as? Int, 0)
    }

    func testRecentlyDeletedIsRefusedWhenListsCannotBeChecked() async {
        await assertRefused(
            "reminders_recently_deleted",
            [:],
            gate: gate(canCheck: false),
            code: "lists_unchecked"
        )
    }

    // MARK: - Review regressions

    func testFieldsToolAcceptsExistingSectionIDs() throws {
        let req = try request(
            RemindersPrivate.fieldsTool,
            [
                "id": id1,
                "sectionMode": "create",
                "newSectionName": "Later",
                "smartListID": id2,
                "existingSectionIDs": [id1],
            ]
        )
        XCTAssertEqual(req.action, "reminder.fields")
        XCTAssertEqual(req.args["existingSectionIDs"] as? [String], [id1])
    }

    func testGoverningSwitchAllowsReadOnlyGetOnSmartListsAndTemplates() {
        XCTAssertNil(RemindersPrivate.governingSwitch(tool: "reminders_smart_lists", arguments: ["action": "get"]))
        XCTAssertNil(RemindersPrivate.governingSwitch(tool: "reminders_templates", arguments: ["action": "get"]))
        XCTAssertEqual(
            RemindersPrivate.governingSwitch(tool: "reminders_smart_lists", arguments: ["action": "create"]),
            "reminders_lists_create"
        )
        XCTAssertEqual(
            RemindersPrivate.governingSwitch(tool: "reminders_templates", arguments: ["action": "delete"]),
            "reminders_lists_delete"
        )
    }

    func testSSRFHardeningCatchesNonCanonicalIPv4AndIPv6Literals() async {
        for privateHost in [
            "127.1",
            "0177.0.0.1",
            "0x7f000001",
            "0x7f.0.0.1",
            "2130706433",
            "0:0:0:0:0:0:0:1",
            "fe80::1",
            "febf::1",
            "fe80::1%en0",
            "ff02::1",
            "fc00::1",
            "fd12::1",
            "::ffff:127.0.0.1",
            "0:0:0:0:0:ffff:127.0.0.1",
            "::ffff:7f00:1",
        ] {
            XCTAssertTrue(RemindersPrivate.isPrivateHost(privateHost), privateHost)
        }
        for publicHost in ["8.8.8.8", "172.32.0.1", "2606:4700::1111", "example.com"] {
            XCTAssertFalse(RemindersPrivate.isPrivateHost(publicHost), publicHost)
        }

        // verifyResolution must not skip non-canonical numeric literals and must refuse private canonical literals.
        for link in ["http://127.1/", "http://0177.0.0.1/", "http://[0:0:0:0:0:0:0:1]/", "http://[::ffff:127.0.0.1]/"] {
            do {
                try await RemindersPrivate.verifyResolution(of: link) { _ in nil }
                XCTFail("Expected \(link) to be rejected")
            } catch {
                XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_url", link)
            }
        }
    }

    func testDisabledPrivateOrSwitchStopsBeforeMessagingAndMoveLookups() async {
        let disabledPrivate = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        disabledPrivate.set(false, forKey: RemindersPrivate.settingKey)
        var contactedContacts = false
        var calledBridge = false
        do {
            _ = try await RemindersPrivate.run(
                tool: "reminders_messaging_contact",
                arguments: ["action": "set", "id": id1, "messaging_contact": ["Alex"]],
                defaults: disabledPrivate,
                performer: { _ in
                    calledBridge = true
                    return [:]
                },
                messagingLookup: { _ in
                    contactedContacts = true
                    return []
                }
            )
            XCTFail("Expected private_disabled")
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, "private_disabled")
        }
        XCTAssertFalse(contactedContacts)
        XCTAssertFalse(calledBridge)

        let disabledUpdate = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        disabledUpdate.set(true, forKey: RemindersPrivate.settingKey)
        disabledUpdate.set(try? JSONEncoder().encode(Set(["reminders_update"])), forKey: "disabledTools")
        do {
            _ = try await RemindersPrivate.run(
                tool: "reminders_move",
                arguments: ["action": "before", "id": id1, "target_id": id2, "smart_list": "Focus"],
                defaults: disabledUpdate,
                performer: { _ in
                    calledBridge = true
                    return [:]
                }
            )
            XCTFail("Expected tool_disabled")
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, "tool_disabled")
        }
        XCTAssertFalse(calledBridge)
    }

    func testReminderListGateChecksTargetIDOnMove() async {
        // Like every other gate refusal, this is a CalendarSelectionError, not a coded input error.
        await assertRefused(
            "reminders_move",
            ["action": "before", "id": rShared, "target_id": rHidden],
            gate: gate()
        )
    }

    func testPrivateWriteToolSchemasAdvertiseOperationID() throws {
        let defaults = TestDefaults.suite(named: "RemindersPrivateTests.\(UUID().uuidString)")!
        ServiceWrites.setEnabled(true, serviceID: "RemindersService", defaults: defaults)

        func properties(of tool: Tool) throws -> [String: Any] {
            let data = try JSONEncoder().encode(tool.inputSchema)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return json?["properties"] as? [String: Any] ?? [:]
        }

        for writeTool in [
            RemindersPrivateTools.flag,
            RemindersPrivateTools.addLink,
            RemindersPrivateTools.move,
            RemindersPrivateTools.assign,
            RemindersPrivateTools.earlyReminder,
            RemindersPrivateTools.messagingContact,
            RemindersPrivateTools.attachmentAdd,
            RemindersPrivateTools.restore,
            RemindersPrivateTools.listAppearance,
            RemindersPrivateTools.listPin,
            RemindersPrivateTools.listSharing,
            RemindersPrivateTools.tagsTool(defaults: defaults),
            RemindersPrivateTools.sectionsTool(defaults: defaults),
            RemindersPrivateTools.subtasksTool(defaults: defaults),
            RemindersPrivateTools.groupsTool(defaults: defaults),
            RemindersPrivateTools.smartListsTool(defaults: defaults),
            RemindersPrivateTools.templatesTool(defaults: defaults),
        ] {
            XCTAssertNotNil(try properties(of: writeTool)["operation_id"], writeTool.name)
        }

        for readTool in [
            RemindersPrivateTools.getPrivate,
            RemindersPrivateTools.sharees,
            RemindersPrivateTools.recentlyDeleted,
            RemindersPrivateTools.attachments,
        ] {
            XCTAssertNil(try properties(of: readTool)["operation_id"], readTool.name)
        }

        // Dual-mode tools omit operation_id when writes are disabled.
        ServiceWrites.setEnabled(false, serviceID: "RemindersService", defaults: defaults)
        XCTAssertNil(try properties(of: RemindersPrivateTools.tagsTool(defaults: defaults))["operation_id"])
    }

    func testSmartListGateBlocksGetAndEditAndStripsSectionsAndManualOrder() async throws {
        var selection = CalendarSelection()
        selection.setSelected(false, for: lHidden)
        let gate = ReminderListGate(
            selection: selection,
            canCheck: true,
            lists: {
                [
                    .init(identifier: lShared, title: "Shared"),
                    .init(identifier: lHidden, title: "Hidden"),
                ]
            },
            listOfReminder: { _ in nil }
        )
        let hiddenFilter: [String: Any] = ["listId": lHidden]
        let listReply: [String: Any] = [
            "smartLists": [
                ["id": "sl-hidden", "name": "Secret", "filter": hiddenFilter]
            ]
        ]
        for mode in ["get", "edit"] {
            do {
                try await gate.check(
                    RemindersPrivate.Request(
                        action: "smart_lists",
                        args: ["mode": mode, "smart_list_id": "sl-hidden"]
                    ),
                    performer: { _ in listReply }
                )
                XCTFail("expected list_not_shared for smart_lists \(mode)")
            } catch {
                XCTAssertEqual((error as? RemindersInputError)?.code, "list_not_shared", mode)
            }
        }
        do {
            try await gate.check(
                RemindersPrivate.Request(
                    action: "smart_lists",
                    args: ["mode": "edit", "smart_list_id": "sl-shared", "filter": hiddenFilter]
                ),
                performer: { _ in ["smartLists": []] }
            )
            XCTFail("expected list_not_shared for smart_lists edit with hidden filter")
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, "list_not_shared")
        }
        let filtered = gate.filter([
            "smartList": ["id": "sl-hidden", "name": "Secret", "filter": hiddenFilter],
            "sections": [["id": "sec-1", "name": "Private Section"]],
            "manualOrder": [rHidden],
        ])
        XCTAssertTrue(filtered["smartList"] is NSNull)
        XCTAssertNil(filtered["sections"])
        XCTAssertNil(filtered["manualOrder"])
    }
}

/// Answers every confirmation the same way and keeps what it was asked.
private final class Confirmations: OutboundConfirming, @unchecked Sendable {
    let answer: OutboundConfirmationAnswer
    private(set) var requests: [OutboundConfirmationRequest] = []

    init(_ answer: OutboundConfirmationAnswer) {
        self.answer = answer
    }

    func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
        requests.append(request)
        return answer
    }
}

private let rShared = "11111111-1111-4111-8111-111111111111"
private let rHidden = "22222222-2222-4222-8222-222222222222"
private let lShared = "33333333-3333-4333-8333-333333333333"
private let lHidden = "44444444-4444-4444-8444-444444444444"
private let lTwin = "55555555-5555-4555-8555-555555555555"
private let g1 = "66666666-6666-4666-8666-666666666666"
private let g2 = "77777777-7777-4777-8777-777777777777"
