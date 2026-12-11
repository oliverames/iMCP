import MCP
import XCTest

final class EngineTests: XCTestCase {
    func testOnlyTheNotesEngineHoldsItsAppForCallsThatRead() {
        XCTAssertTrue(EngineCatalog.holdsAppForReads(EngineCatalog.notesEngine))
        XCTAssertFalse(EngineCatalog.holdsAppForReads(EngineCatalog.mailEngine))
        XCTAssertFalse(EngineCatalog.holdsAppForReads(EngineCatalog.remindersEngine))
    }

    private var directory: URL!
    private var host: EngineHost!

    /// A small MCP server that stands in for an engine, with one tool that reads, one that fails,
    /// and one that exits without answering.
    private static let server = """
        import json, os, sys

        TOOLS = [
            {"name": "echo", "description": "Echo", "inputSchema": {"properties": {"text": {"type": "string"}}},
             "annotations": {"readOnlyHint": True}},
            {"name": "fake_fail", "description": "Fail", "inputSchema": {"type": "object"}},
            {"name": "quit", "description": "Quit", "inputSchema": {"type": "object"}},
        ]

        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            method, params = message["method"], message.get("params", {})
            if method == "initialize":
                result = {"protocolVersion": "2025-06-18", "capabilities": {}, "serverInfo": {"name": "fake", "version": "1"}}
            elif method == "tools/list":
                if "cursor" in params:
                    result = {"tools": TOOLS[1:]}
                else:
                    result = {"tools": TOOLS[:1], "nextCursor": "more"}
            elif params["name"] == "quit":
                sys.exit(7)
            elif params["name"] == "fake_fail":
                result = {"content": [{"type": "text", "text": "refused"}], "isError": True}
            else:
                result = {
                    "content": [{"type": "text", "text": params["arguments"]["text"]}],
                    "structuredContent": {"text": params["arguments"]["text"], "pid": os.getpid(),
                                          "setting": os.environ.get("FAKE_SETTING"), "path": os.environ["PATH"]},
                }
            print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}), flush=True)
        """

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EngineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.server.write(
            to: directory.appendingPathComponent("server.py"),
            atomically: true,
            encoding: .utf8
        )
        let manifest = EngineManifest(engines: [
            EngineSpec(
                id: "fake",
                prefix: "fake_",
                executable: "/usr/bin/python3",
                arguments: ["-B", "${ENGINES}/server.py"],
                environment: ["FAKE_SETTING": "${ENGINES}/value"],
                files: [EngineFile(path: "${HOME}/support/preferences.json", contents: "{\"version\":1}")],
                commandLine: EngineCommandLine(
                    name: "fake_cli",
                    description: "Command line",
                    arguments: ["-B", "-c", "import sys; print(' '.join(sys.argv[1:]))"],
                    allowedCommands: ["purge"]
                )
            )
        ])
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent(EngineHost.manifestName))
        host = EngineHost(directory: directory, home: directory.path)
    }

    override func tearDown() async throws {
        await host.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    func testListsEveryPageWithPrefixedNamesAndObjectSchemas() async throws {
        let tools = try await host.tools(engine: "fake")
        XCTAssertEqual(tools.map(\.name), ["fake_echo", "fake_fail", "fake_quit", "fake_cli"])
        XCTAssertEqual(tools[0].inputSchema.objectValue?["type"], "object")
        XCTAssertTrue(tools[0].readOnly)
        // A tool that doesn't say it only reads changes things.
        XCTAssertFalse(tools[1].readOnly)
        XCTAssertFalse(tools[3].readOnly)
        XCTAssertTrue(tools[3].destructive)
    }

    func testCallsAToolByItsPublicNameWithAFixedEnvironment() async throws {
        let result = try await host.call(engine: "fake", tool: "fake_echo", arguments: ["text": "héllo"])
        let structured = try XCTUnwrap(result.structuredContent?.objectValue)
        XCTAssertEqual(structured["text"], "héllo")
        XCTAssertEqual(structured["setting"], .string(directory.path + "/value"))
        XCTAssertEqual(structured["path"], "/usr/bin:/bin:/usr/sbin:/sbin")
        XCTAssertFalse(result.isError)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("support/preferences.json").path)
        )
    }

    func testPreparedFilesAreRewrittenWhenTheirContentsDifferFromTheDescription() async throws {
        // A same-user process planted different contents at the prepared path (outside the seal):
        // starting the engine restores what the description names instead of trusting the file.
        let prepared = directory.appendingPathComponent("support/preferences.json")
        try FileManager.default.createDirectory(
            at: prepared.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "{\"version\":99,\"mcp.run-writes\":false}".write(to: prepared, atomically: true, encoding: .utf8)
        _ = try await host.tools(engine: "fake")
        let restored = try String(contentsOf: prepared, encoding: .utf8)
        XCTAssertEqual(restored, "{\"version\":1}")
        let permissions =
            (try FileManager.default.attributesOfItem(atPath: prepared.path)[.posixPermissions] as? NSNumber)?
            .intValue ?? -1
        XCTAssertEqual(permissions & 0o077, 0)
    }

    func testAnEngineThatExitsFailsTheCallAndStartsAgain() async throws {
        let first = try await host.call(engine: "fake", tool: "fake_echo", arguments: ["text": "a"])
        let response = await host.perform(EngineRequest(operation: .call, engine: "fake", tool: "fake_quit"))
        XCTAssertEqual(response.error?.contains("status 7"), true, response.error ?? "no error")
        let second = try await host.call(engine: "fake", tool: "fake_echo", arguments: ["text": "b"])
        XCTAssertNotEqual(
            first.structuredContent?.objectValue?["pid"],
            second.structuredContent?.objectValue?["pid"]
        )
    }

    func testCommandLineRunsOnlyTheListedCommands() async throws {
        let result = try await host.call(
            engine: "fake",
            tool: "fake_cli",
            arguments: ["args": ["purge", "a b"]]
        )
        XCTAssertEqual(result.content.first?.objectValue?["text"], "purge a b\n")
        for refused in [["attach"], ["--json", "purge"], ["purg"], []] as [[Value]] {
            let response = await host.perform(
                EngineRequest(operation: .call, engine: "fake", tool: "fake_cli", arguments: ["args": .array(refused)])
            )
            XCTAssertNotNil(response.error, "\(refused)")
        }
    }

    func testARelayedChangeKeepsToItsToolsLimits() async throws {
        let manifest = EngineManifest(engines: [
            EngineSpec(
                id: "fake",
                prefix: "fake_",
                executable: "/usr/bin/python3",
                arguments: ["-B", "${ENGINES}/server.py"],
                environment: [:],
                guards: [EngineToolGuard(tool: "create", itemKeys: ["subtasks": ["title"]])],
                relays: [
                    EngineRelay(
                        tool: "fake_echo",
                        selector: "tool",
                        payload: "arguments",
                        changes: ["create": ["fake_create"]]
                    )
                ]
            )
        ])
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent(EngineHost.manifestName))
        let host = EngineHost(directory: directory, home: directory.path)
        func error(_ change: String, _ subtasks: Value) async -> String? {
            await host.perform(
                EngineRequest(
                    operation: .call,
                    engine: "fake",
                    tool: "fake_echo",
                    arguments: ["text": "ran", "tool": .string(change), "arguments": ["subtasks": subtasks]]
                )
            ).error
        }
        let allowed = await error("create", ["Call", .string(#"{"title":"a"}"#)])
        let refusedKey = await error("create", [.string(#"{"title":"a","image":"/etc/hosts"}"#)])
        let unmapped = await error("delete", [])
        await host.stop()
        XCTAssertNil(allowed)
        XCTAssertNotNil(refusedKey)
        XCTAssertNotNil(unmapped)
    }

    func testARetiredEngineToolIsNotListedAndACallIsRefused() async throws {
        let manifest = EngineManifest(engines: [
            EngineSpec(
                id: "fake",
                prefix: "fake_",
                executable: "/usr/bin/python3",
                arguments: ["-B", "${ENGINES}/server.py"],
                environment: [:],
                retired: [EngineRetirement(tool: "fake_fail", replacement: ["fake_echo"])]
            )
        ])
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent(EngineHost.manifestName))
        let host = EngineHost(directory: directory, home: directory.path)
        let tools = try await host.tools(engine: "fake")
        XCTAssertEqual(tools.map(\.name), ["fake_echo", "fake_quit"])
        let response = await host.perform(EngineRequest(operation: .call, engine: "fake", tool: "fake_fail"))
        XCTAssertEqual(response.error, "fake_fail was retired. Use fake_echo instead.")
        await host.stop()
    }

    func testAMissingEngineIsReported() async {
        let response = await host.perform(EngineRequest(operation: .list, engine: "absent"))
        XCTAssertEqual(response.error, "This build of iMCP+ Helper doesn't include the absent engine.")
    }

    func testAnInterceptorAnswersACallInTheAppOrLetsTheEngineRunIt() async throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let host = try XCTUnwrap(self.host)
        let catalog = EngineCatalog(bundled: ["fake"], defaults: defaults) { await host.perform($0) }
        _ = try await catalog.refresh("fake")
        let echo = try XCTUnwrap(catalog.tools(for: "fake").first { $0.name == "fake_echo" })
        catalog.setInterceptor(
            { tool, arguments in
                guard arguments["text"]?.stringValue == "app" else { return nil }
                return EngineResult(
                    content: [],
                    structuredContent: ["answeredBy": .string(tool)],
                    isError: false,
                    meta: nil
                )
            },
            for: "fake"
        )
        let intercepted = try await echo.callAsFunction(["text": "app"])
        XCTAssertEqual(intercepted.objectValue?["answeredBy"], "fake_echo")
        let passed = try await echo.callAsFunction(["text": "engine"])
        XCTAssertEqual(passed.objectValue?["text"], "engine")
        catalog.setInterceptor(nil, for: "fake")
        let removed = try await echo.callAsFunction(["text": "app"])
        XCTAssertEqual(removed.objectValue?["text"], "app")
    }

    func testCallToolGoesToTheEngineWithoutInterceptors() async throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let host = try XCTUnwrap(self.host)
        let catalog = EngineCatalog(bundled: ["fake"], defaults: defaults) { await host.perform($0) }
        XCTAssertNotNil(catalog.callUnavailableReason("fake_echo", engine: "fake"))
        XCTAssertNotNil(catalog.callUnavailableReason("fake_echo", engine: "absent"))
        _ = try await catalog.refresh("fake")
        XCTAssertNil(catalog.callUnavailableReason("fake_echo", engine: "fake"))
        catalog.setInterceptor(
            { _, _ in
                XCTFail("intercepted"); return nil
            },
            for: "fake"
        )
        let result = try await catalog.callTool("fake_echo", engine: "fake", arguments: ["text": "direct"])
        XCTAssertEqual(result.structuredContent?.objectValue?["text"], "direct")
        let unconnected = EngineCatalog(bundled: ["fake"], defaults: defaults)
        XCTAssertEqual(
            unconnected.callUnavailableReason("fake_echo", engine: "fake"),
            "iMCP+ isn't connected to iMCP+ Helper"
        )
    }

    func testCatalogOffersRefreshedToolsAndKeepsThem() async throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let host = try XCTUnwrap(self.host)
        let catalog = EngineCatalog(bundled: ["fake"], defaults: defaults) { await host.perform($0) }
        XCTAssertTrue(catalog.tools(for: "fake").isEmpty)
        let changed = try await catalog.refresh("fake")
        let unchanged = try await catalog.refresh("fake")
        XCTAssertTrue(changed)
        XCTAssertFalse(unchanged)

        let echo = try XCTUnwrap(catalog.tools(for: "fake").first { $0.name == "fake_echo" })
        XCTAssertFalse(echo.isWrite)
        XCTAssertNotNil(echo.rawInputSchema)
        let value = try await echo.callAsFunction(["text": "kept"])
        XCTAssertEqual(value.objectValue?["text"], "kept")

        let failing = try XCTUnwrap(catalog.tools(for: "fake").first { $0.name == "fake_fail" })
        XCTAssertTrue(failing.isWrite)
        do {
            _ = try await failing.callAsFunction([:])
            XCTFail("A failed engine result must throw.")
        } catch {
            XCTAssertEqual("\(error)", "refused")
        }

        // A later launch lists the tools before the helper answers; a build without the engine lists none.
        XCTAssertEqual(EngineCatalog(bundled: ["fake"], defaults: defaults).tools(for: "fake").count, 4)
        XCTAssertTrue(EngineCatalog(bundled: [], defaults: defaults).tools(for: "fake").isEmpty)
    }

    func testAnEarlierAddressOfAnOfferedWidgetReachesTheEngine() {
        var surface = EngineSurface()
        let current = "ui://notesctl/widget-b3a70ff25440.html"
        surface.resources = [EngineOffer(key: current, entry: ["uri": .string(current)], tools: [])]
        XCTAssertEqual(surface.requirement(forResource: "ui://notesctl/widget-64d946f001a5.html"), [])
        XCTAssertNil(surface.requirement(forResource: "ui://notesctl/workspace-64d946f001a5.html"))
        XCTAssertNil(surface.requirement(forResource: "ui://other/widget-64d946f001a5.html"))
        XCTAssertNil(surface.requirement(forResource: "ui://notesctl/widget-../secret.html"))
    }

    func testAWidgetAtAnAddressTheSavedSurfaceDoesNotKnowIsFoundByAskingTheHelperAgain() async throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        @Sendable func surface(_ uri: String) -> EngineSurface {
            var surface = EngineSurface()
            surface.resources = [EngineOffer(key: uri, entry: ["uri": .string(uri)], tools: [])]
            return surface
        }
        // Saved by a launch that met the engine before its update.
        defaults.set(try JSONEncoder().encode(surface("ui://fake/widget-old.html")), forKey: "engineSurface.fake")
        let newURI = "ui://fake/widget-new.html"
        let catalog = EngineCatalog(bundled: ["fake"], defaults: defaults) { request in
            switch request.operation {
            case .list: return EngineResponse(tools: [])
            case .surface: return EngineResponse(surface: surface(newURI))
            case .readResource:
                return EngineResponse(reply: [
                    "contents": [["uri": request.params?["uri"] ?? .null, "mimeType": "text/html", "text": "<p>"]]
                ])
            default: return EngineResponse(error: "unexpected")
            }
        }
        let result = try await catalog.resource(uri: newURI, access: ["fake": ["fake_echo"]])
        XCTAssertEqual(result.contents.count, 1)
        do {
            _ = try await catalog.resource(uri: "ui://fake/unknown.html", access: ["fake": ["fake_echo"]])
            XCTFail("An address the helper doesn't offer either must be refused.")
        } catch {}
    }
}

/// What the arguments of an engine's commands may say, with the repository's own Reminders description.
final class EngineGuardTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EngineGuardTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("root/.hidden"),
            withIntermediateDirectories: true
        )
        try Data("inside".utf8).write(to: directory.appendingPathComponent("root/a.svg"))
        try Data("hidden".utf8).write(to: directory.appendingPathComponent("root/.hidden/a.svg"))
        try Data("outside".utf8).write(to: directory.appendingPathComponent("outside.svg"))
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("root/link.svg"),
            withDestinationURL: directory.appendingPathComponent("outside.svg")
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func reminders() throws -> EngineSpec {
        // The retired engine's description, kept as a test fixture since M8 removed the engine.
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/reminders-engine.json")
        return try JSONDecoder().decode(EngineSpec.self, from: Data(contentsOf: url))
    }

    private func assertRefused(
        _ check: EngineArgumentCheck,
        _ arguments: [String],
        input: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try check.check(arguments, standardInput: input),
            arguments.joined(separator: " "),
            file: file,
            line: line
        )
    }

    // MARK: - JSON values

    func testAValueThatCarriesARefusedKeyInAnyShapeIsRefused() {
        let keys = ["title", "notes"]
        let object = #"{"title":"a","image":"/etc/hosts"}"#
        let refused: [Value] = [
            .string(object),
            .string(" \n\u{1C}\u{A0}" + object),
            .string("\u{FEFF}" + object),
            .string(" \u{FEFF} " + object),
            .string("[" + object + "]"),
            .string(#"[["a"]]"#),
            .string(#"{"title":"a","notes":{"image":"/etc/hosts"}}"#),
            .string(#"{"title":"a","notes":[{"image":"/etc/hosts"}]}"#),
            .string(#"{"title":"a","image":"/etc/hosts"}"#),
            // Starts like an object, and can't be read here, so a more lenient parser mustn't get it.
            .string(#"{"title":"a","notes":NaN}"#),
            .string(#"{"title":"a""#),
            ["title": "a", "image": "/etc/hosts"],
            [[["title": "a"]]],
            7,
            true,
        ]
        for value in refused {
            XCTAssertThrowsError(
                try EngineArgumentCheck.checkedItems(value, allowedKeys: keys, from: "subtasks"),
                "\(value)"
            )
            XCTAssertThrowsError(
                try EngineArgumentCheck.checkedItems([value], allowedKeys: keys, from: "subtasks"),
                "[\(value)]"
            )
        }
    }

    func testPlainTextAndAllowedObjectsPassAndObjectsAreWrittenAgain() throws {
        let keys = ["title", "notes"]
        for text in ["Buy milk", "[Draft] call", "2026", "true", #""quoted""#, "see {this}"] {
            XCTAssertEqual(
                try EngineArgumentCheck.checkedItem(.string(text), allowedKeys: keys, from: "subtasks"),
                .string(text)
            )
        }
        // A key that appears twice reaches the engine once, as it was read here.
        let doubled = try EngineArgumentCheck.checkedItem(
            .string("\u{FEFF}" + #"{"title":"a","title":"b"}"#),
            allowedKeys: keys,
            from: "subtasks"
        )
        let written = try XCTUnwrap(doubled.stringValue)
        XCTAssertEqual(written.components(separatedBy: "\"title\"").count, 2, written)
        XCTAssertTrue(written.hasPrefix("{"))
    }

    func testRefusedKeysAreFoundAtAnyDepthInOptionsAndStandardInput() throws {
        let check = EngineArgumentCheck(rules: [
            EngineCommandRule(
                names: ["write"],
                options: ["--items"],
                jsonOptions: ["--items"],
                refusedKeys: ["file"],
                standardInput: true
            )
        ])
        for json in [
            #"[{"type":"upload","file":"/etc/hosts"}]"#,
            #"{"items":[{"parts":[{"file":"/etc/hosts"}]}]}"#,
            #"[[[{"file":"/etc/hosts"}]]]"#,
            "\u{FEFF}" + #"[{"file":"/etc/hosts"}]"#,
            #""[{\"file\":\"/etc/hosts\"}]""#,
            "[NaN]",
            "plain",
        ] {
            assertRefused(check, ["write", "--items", json])
            assertRefused(check, ["write", "--items=" + json])
            assertRefused(check, ["write"], input: json)
        }
        let allowed = try check.check(["write", "--items", #"[{"type":"text","text":"file"}]"#], standardInput: "[]")
        XCTAssertEqual(allowed.arguments.count, 3)
        XCTAssertEqual(allowed.standardInput, "[]")
    }

    // MARK: - Files

    func testOnlyARegularFileInsideAReadRootAndOutsideItsHiddenFilesIsRead() throws {
        let root = directory.appendingPathComponent("root").path
        let check = EngineArgumentCheck(
            rules: [EngineCommandRule(names: ["draw"], inputFiles: ["--from"], standardInput: true)],
            readRoots: [root]
        )
        let good = try check.check(["draw", "--from", root + "/a.svg"])
        XCTAssertTrue(good.arguments[2].hasSuffix("/root/a.svg"))
        XCTAssertEqual(try check.check(["draw", "--from", "-"]).arguments, ["draw", "--from", "-"])
        for path in [
            root + "/../outside.svg", root + "/.hidden/a.svg", root + "/link.svg", root, "a.svg", "/etc/hosts",
        ] {
            assertRefused(check, ["draw", "--from", path])
            assertRefused(check, ["draw", "--from=" + path])
        }
    }

    // MARK: - The Reminders description

    func testACommandLineToolShowsItsTitleOrElseItsName() throws {
        let spec = try Self.reminders()
        let line = try XCTUnwrap(spec.readOnlyCommandLine)
        XCTAssertEqual(EngineHost.tool(for: line, readOnly: true).title, "Read with a Reminders Command")
        var untitled = line
        untitled.title = nil
        XCTAssertEqual(EngineHost.tool(for: untitled, readOnly: true).title, line.name)
    }

    func testTheReadOnlyRemindersCommandsCannotWriteOrRunARequest() throws {
        let spec = try Self.reminders()
        let line = try XCTUnwrap(spec.readOnlyCommandLine)
        let check = EngineArgumentCheck(rules: try XCTUnwrap(line.commands))
        XCTAssertNoThrow(try check.check(["today", "--no-overdue", "--json"]))
        XCTAssertNoThrow(try check.check(["export", "--format", "csv"]))
        XCTAssertNoThrow(try check.check(["list-symbols", "--json"]))
        for arguments in [
            ["workspace", "--request", "{}"], ["add", "x"], ["edit", "1"], ["done", "1"], ["delete", "1"],
            ["import", "-"], ["open", "1"], ["mcp", "install"], ["setup"], ["onboard"], ["permissions", "contacts"],
            ["completion"], ["list-symbols", "--html", "/tmp/a.html"], ["list-symbols", "--htm=/tmp/a.html"],
            ["list-symbols", "--preview"], ["list-symbols", "--prev"], ["export", "--output", "/tmp/a"],
            ["today", "--images"], ["info", "1", "--image-mode", "kitty"], ["--format", "json", "lists"],
            ["lists", "--format"], ["search", "-lx"],
        ] {
            assertRefused(check, arguments)
        }
        assertRefused(check, ["export"], input: "x")
    }

    func testTheRemindersCreateAndUpdateToolsReadNoFiles() throws {
        let spec = try Self.reminders()
        // The engine's own create and update tools take the same subtask objects.
        for tool in ["create_reminder", "update_reminder"] {
            let limits = try XCTUnwrap(spec.guards?.first { $0.tool == tool })
            XCTAssertThrowsError(
                try limits.check(
                    ["subtasks": [#"{"title":"a","image":"/etc/hosts"}"#]],
                    readRoots: [],
                    home: "/"
                )
            )
            XCTAssertNoThrow(try limits.check(["title": "x", "subtasks": ["Call"]], readRoots: [], home: "/"))
        }
    }

    func testEveryRemindersToolThatTheAppNamesExistsInTheDescription() throws {
        let spec = try Self.reminders()
        XCTAssertEqual(spec.id, "reminders")
        // Stage A of the plan to replace the engine (oliverames/iMCP#18): the list tools, the four views, the
        // two attachment tools, the reminder write tools, the address lookup, and the doctor are left out of
        // the list. They still answer a call unless the person switches off the tool that replaces them.
        // reminders_get_list stays uncovered until the section and sharee identifiers have been compared
        // with ReminderKit's on a throwaway list. Only the free-form command tool is retired.
        XCTAssertEqual(
            spec.covered,
            [
                EngineCoverage(tool: "reminders_lists_numbered", by: ["reminders_lists", "reminders_groups"]),
                EngineCoverage(
                    tool: "reminders_create_list",
                    by: ["reminders_lists_create", "reminders_list_appearance"]
                ),
                EngineCoverage(
                    tool: "reminders_update_list",
                    by: ["reminders_lists_update", "reminders_list_appearance"]
                ),
                EngineCoverage(
                    tool: "reminders_today_numbered",
                    by: ["reminders_today", "reminders_get_private"]
                ),
                EngineCoverage(
                    tool: "reminders_upcoming_numbered",
                    by: ["reminders_upcoming", "reminders_get_private"]
                ),
                EngineCoverage(
                    tool: "reminders_overdue_numbered",
                    by: ["reminders_overdue", "reminders_get_private"]
                ),
                EngineCoverage(tool: "reminders_flagged_numbered", by: ["reminders_flagged"]),
                EngineCoverage(tool: "reminders_geocode_address", by: ["reminders_resolve_location"]),
                EngineCoverage(tool: "reminders_doctor", by: ["reminders_status"]),
                EngineCoverage(tool: "reminders_export_attachment", by: ["reminders_attachments"]),
                EngineCoverage(tool: "reminders_workspace_attach_image", by: ["reminders_attachment_add"]),
                EngineCoverage(tool: "reminders_create_reminder", by: ["reminders_create"]),
                EngineCoverage(tool: "reminders_update_reminder", by: ["reminders_update"]),
                EngineCoverage(tool: "reminders_set_completion", by: ["reminders_complete"]),
                EngineCoverage(tool: "reminders_set_flagged", by: ["reminders_flag"]),
                EngineCoverage(
                    tool: "reminders_delete_reminder",
                    by: ["reminders_delete", "reminders_delete_batch"]
                ),
                EngineCoverage(tool: "reminders_search_numbered", by: ["reminders_search"]),
                EngineCoverage(tool: "reminders_show_list", by: ["reminders_fetch"]),
                EngineCoverage(
                    tool: "reminders_recently_deleted_numbered",
                    by: ["reminders_recently_deleted"]
                ),
                EngineCoverage(tool: "reminders_restore_reminder", by: ["reminders_restore"]),
                EngineCoverage(
                    tool: "reminders_get_reminder",
                    by: ["reminders_get", "reminders_get_private"]
                ),
                EngineCoverage(
                    tool: "reminders_workspace_detail",
                    by: ["reminders_get", "reminders_get_private"]
                ),
                EngineCoverage(tool: "reminders_workspace_query", by: ["reminders_smart_list_items"]),
                EngineCoverage(
                    tool: "reminders_preview_smart_filter",
                    by: ["reminders_smart_filter_preview"]
                ),
                EngineCoverage(tool: "reminders_export_file", by: ["reminders_export"]),
            ]
        )
        XCTAssertFalse(spec.covered?.contains { $0.tool == "reminders_get_list" } ?? true)
        XCTAssertEqual(spec.retired?.map(\.tool), ["reminders_run", "reminders_workspace_mutate"])
        let plugin = try XCTUnwrap(spec.variants?.first { $0.id == "plugin" })
        let offered = Set(plugin.tools.map { $0.publicName ?? spec.publicName($0.name) })
        for rule in spec.offers?.resources ?? [] {
            XCTAssertEqual(rule.variant, "plugin")
            XCTAssertTrue(offered.contains(rule.tool), rule.tool)
        }
    }

    // MARK: - Names

    func testEngineToolsTakeTheServicePrefixAndNoNameOfANativeTool() throws {
        let spec = try Self.reminders()
        XCTAssertEqual(spec.prefix, "reminders_")
        // The names iMCP offered the Reminders engine's tools under after the rename.
        let offered = Set(
            ToolNameMigration.renames
                .filter { $0.key.hasPrefix("remctl_") }
                .values
        )
        XCTAssertTrue(offered.allSatisfy { $0.hasPrefix("reminders_") })
        let native = Set(RemindersService().tools.map(\.name))
        XCTAssertEqual(offered.intersection(native), [])
        // Every name that the description uses for a tool is one that iMCP offers.
        var named = Set((spec.needsApp ?? [:]).keys)
        named.formUnion((spec.covered ?? []).map(\.tool))
        named.formUnion((spec.retired ?? []).map(\.tool))
        named.formUnion((spec.relays ?? []).flatMap { [$0.tool] + $0.changes.values.flatMap { $0 } })
        named.formUnion((spec.offers?.resources ?? []).map(\.tool))
        named.formUnion((spec.offers?.prompts ?? [:]).values.flatMap { $0 })
        named.formUnion([spec.readOnlyCommandLine?.name].compactMap { $0 })
        XCTAssertEqual(named.subtracting(offered), [])
        XCTAssertEqual(spec.publicName("today"), "reminders_today_numbered")
        XCTAssertEqual(spec.publicName("get_list"), "reminders_get_list")
    }

    func testANamedToolKeepsItsNameAndThePromptNoteSaysSo() throws {
        var spec = try Self.reminders()
        spec.names = ["today": "reminders_today_numbered"]
        let entry: Value = ["name": "today", "description": "Today", "inputSchema": ["type": "object"]]
        XCTAssertEqual(EngineHost.tool(from: entry, spec: spec)?.name, "reminders_today_numbered")
        let note = EngineHost.namingNote(
            for: spec,
            offered: ["reminders_today_numbered": "today", "reminders_get_list": "get_list"]
        )
        XCTAssertEqual(
            note,
            "In iMCP+, the names of these tools start with reminders_, except that today is reminders_today_numbered."
        )
        XCTAssertNil(EngineHost.namingNote(for: spec, offered: ["notes_show": "notes_show"]))
    }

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
        // Nothing is switched on, and a tool that kept its name keeps its switch.
        XCTAssertEqual(
            disabled,
            ["reminders_today_numbered", "notes_search", "mail_draft_create", "reminders_update"]
        )
        // Applying the move again changes nothing: no value in the map is also a key.
        XCTAssertEqual(ToolNameMigration.migrateDisabledTools(defaults: defaults), [:])
        let again = try XCTUnwrap(defaults.data(forKey: ToolNameMigration.disabledToolsKey))
        XCTAssertEqual(try JSONDecoder().decode(Set<String>.self, from: again), disabled)
        XCTAssertEqual(
            ToolNameMigration.renaming(ToolNameMigration.renaming(stored)),
            ToolNameMigration.renaming(stored)
        )
        XCTAssertTrue(Set(ToolNameMigration.renames.keys).isDisjoint(with: ToolNameMigration.renames.values))
        XCTAssertEqual(ToolNameMigration.currentName(for: "reminders_today"), "reminders_today")
        // A fresh install holds no switches, so the move is a no-op that writes nothing.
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
        // The values are the names iMCP offered after the rename: for Reminders and Notes the
        // retired engine tools exactly, for Mail those plus the names native tools kept.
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
        // Reads are direct: an unmigrated former name allows nothing.
        XCTAssertFalse(ToolPermissions.custom(["remctl_today"]).allows(tool))
    }

    func testAToolListSavedUnderOldNamesWaitsForTheHelper() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        func tool(named name: String) -> EngineTool {
            EngineTool(
                name: name,
                description: "",
                inputSchema: Self.plainSchema,
                readOnly: true,
                destructive: false,
                idempotent: true,
                openWorld: false
            )
        }
        defaults.set(try JSONEncoder().encode([tool(named: "remctl_today")]), forKey: "engineTools.reminders")
        let stale = EngineCatalog(bundled: ["reminders"], defaults: defaults)
        XCTAssertEqual(stale.toolNames(for: "reminders"), [])
        XCTAssertEqual(ToolNameMigration.currentName(for: "remctl_today"), "reminders_today_numbered")
        // A list saved under the name offered after the rename loads as it was saved.
        defaults.set(
            try JSONEncoder().encode([tool(named: "reminders_today_numbered")]),
            forKey: "engineTools.reminders"
        )
        let current = EngineCatalog(bundled: ["reminders"], defaults: defaults)
        XCTAssertEqual(current.toolNames(for: "reminders"), ["reminders_today_numbered"])
    }

    // MARK: - What the native tools cover and what is retired

    /// A catalog for the `reminders` engine that knows this surface, as if the helper had reported it.
    private func catalog(covered: [EngineCoverage] = [], retired: [EngineRetirement] = []) throws -> EngineCatalog {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        var surface = EngineSurface()
        surface.covered = covered
        surface.retired = retired
        defaults.set(try JSONEncoder().encode(surface), forKey: "engineSurface.reminders")
        return EngineCatalog(bundled: ["reminders"], defaults: defaults)
    }

    func testAPrivateToolCoversAnEngineToolOnlyWhileThePrivateSettingIsOn() throws {
        let catalog = try catalog(covered: [EngineCoverage(tool: "reminders_set_flagged", by: ["reminders_flag"])])
        let offered: Set<String> = ["reminders_flag", "reminders_create"]
        let settings = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        // The private tools are always listed, so a client is offered this one with the setting off.
        settings.set(false, forKey: RemindersPrivate.settingKey)
        let off = RemindersPrivate.coveringTools(among: offered, defaults: settings)
        XCTAssertEqual(catalog.coveredTools(by: off), [])
        settings.set(true, forKey: RemindersPrivate.settingKey)
        let on = RemindersPrivate.coveringTools(among: offered, defaults: settings)
        XCTAssertEqual(catalog.coveredTools(by: on), ["reminders_set_flagged"])
    }

    func testTheManifestCoverageNamesRealNativeToolsAndNeedsThePrivateSetting() throws {
        let spec = try Self.reminders()
        let covered = try XCTUnwrap(spec.covered)
        let native = Set(RemindersService().tools.map(\.name))
        for entry in covered {
            XCTAssertTrue(entry.tool.hasPrefix(spec.prefix), entry.tool)
            XCTAssertFalse(entry.by.isEmpty, entry.tool)
            for tool in entry.by {
                XCTAssertTrue(native.contains(tool), "\(entry.tool) is covered by \(tool), which is not offered")
            }
            // Each list option that only ReminderKit can set is covered by a private tool, so the engine tool
            // comes back while Private Reminders features is off. The address lookup, the status, and the
            // write tools covered by public EventKit tools need none (create and update refuse their private
            // fields while it is off, which is the accepted change).
            let needsPrivate = ![
                "reminders_geocode_address", "reminders_doctor", "reminders_create_reminder",
                "reminders_update_reminder", "reminders_set_completion", "reminders_delete_reminder",
                "reminders_search_numbered", "reminders_show_list",
            ].contains(entry.tool)
            XCTAssertEqual(!Set(entry.by).isDisjoint(with: RemindersPrivate.toolNames), needsPrivate, entry.tool)
        }
        let catalog = try catalog(covered: covered)
        let settings = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let offered = Set(covered.flatMap(\.by))
        settings.set(false, forKey: RemindersPrivate.settingKey)
        let hiddenOff = catalog.coveredTools(by: RemindersPrivate.coveringTools(among: offered, defaults: settings))
        XCTAssertEqual(
            hiddenOff,
            [
                "reminders_geocode_address", "reminders_doctor", "reminders_create_reminder",
                "reminders_update_reminder", "reminders_set_completion", "reminders_delete_reminder",
                "reminders_search_numbered", "reminders_show_list",
            ]
        )
        settings.set(true, forKey: RemindersPrivate.settingKey)
        let hiddenOn = catalog.coveredTools(by: RemindersPrivate.coveringTools(among: offered, defaults: settings))
        XCTAssertEqual(
            hiddenOn,
            [
                "reminders_lists_numbered", "reminders_create_list", "reminders_update_list",
                "reminders_today_numbered", "reminders_upcoming_numbered", "reminders_overdue_numbered",
                "reminders_flagged_numbered", "reminders_geocode_address", "reminders_doctor",
                "reminders_export_attachment", "reminders_workspace_attach_image",
                "reminders_create_reminder", "reminders_update_reminder", "reminders_set_completion",
                "reminders_set_flagged", "reminders_delete_reminder", "reminders_search_numbered",
                "reminders_show_list", "reminders_recently_deleted_numbered", "reminders_restore_reminder",
                "reminders_get_reminder", "reminders_workspace_detail", "reminders_workspace_query",
                "reminders_preview_smart_filter", "reminders_export_file",
            ]
        )
        // A covered tool is hidden, not removed: the call handler still answers it.
        XCTAssertTrue(catalog.retiredTools().isDisjoint(with: hiddenOn))
    }

    func testANativeToolThatIsNotOfferedCoversNothing() throws {
        // A native tool that the access token or the changes switch takes away isn't offered, so it covers nothing.
        // A tool that the person switched off in Settings is another case (`testSwitchingOffTheReplacement...`).
        let catalog = try catalog(covered: [
            EngineCoverage(tool: "reminders_sample_a", by: ["reminders_x"]),
            EngineCoverage(tool: "reminders_sample_b", by: ["reminders_x", "reminders_y"]),
        ])
        XCTAssertEqual(
            catalog.coveredTools(by: ["reminders_x", "reminders_y"]),
            ["reminders_sample_a", "reminders_sample_b"]
        )
        XCTAssertEqual(catalog.coveredTools(by: ["reminders_y"]), [])
        XCTAssertEqual(catalog.coveredTools(by: ["reminders_x"]), ["reminders_sample_a"])
        XCTAssertEqual(catalog.coveredTools(by: []), [])
    }

    func testEngineWritesFollowTheirOwnSwitchesAndNotTheNativeOnes() throws {
        // The native gates, "Private Reminders features" and the switch that governs a private write,
        // are named for the native tools. An engine tool has none of them, whatever it changes.
        let spec = try Self.reminders()
        var names = Set(spec.guards?.compactMap { $0.tool.map { spec.prefix + $0 } } ?? [])
        for variant in spec.variants ?? [] { names.formUnion(variant.tools.map { spec.prefix + $0.name }) }
        names.formUnion(
            [
                "create_reminder", "update_reminder", "set_completion", "set_flagged", "delete_reminder",
                "restore_reminder", "create_list", "update_list", "workspace_mutate",
            ].map { spec.prefix + $0 }
        )
        XCTAssertGreaterThan(names.count, 10)
        XCTAssertTrue(names.isDisjoint(with: RemindersPrivate.toolNames))
        for name in names {
            for action in ["create", "delete", "assign", nil] {
                XCTAssertNil(
                    RemindersPrivate.governingSwitch(tool: name, arguments: action.map { ["action": $0] } ?? [:]),
                    name
                )
            }
        }
    }

    func testRemindersShowIsPartOfTheServiceWithoutTheEngine() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(bundled: [], defaults: defaults)
        XCTAssertFalse(catalog.isBundled(EngineCatalog.remindersEngine))
        // The catalog offers no companion for it any more; the service itself does.
        XCTAssertTrue(catalog.tools(for: EngineCatalog.remindersEngine).isEmpty)
        XCTAssertTrue(RemindersService().tools.contains { $0.name == "reminders_show" })
        XCTAssertTrue(catalog.toolNames(for: EngineCatalog.remindersEngine).isEmpty)
    }

    func testARetiredToolIsHiddenAndRefusedWithItsReplacement() throws {
        let catalog = try catalog(retired: [
            EngineRetirement(tool: "reminders_doctor", replacement: ["reminders_status"]),
            EngineRetirement(tool: "reminders_sample_gone", replacement: []),
        ])
        XCTAssertEqual(catalog.retiredTools(), ["reminders_doctor", "reminders_sample_gone"])
        XCTAssertEqual(
            catalog.retirementRefusal(for: "reminders_doctor"),
            "reminders_doctor was retired. Use reminders_status instead."
        )
        XCTAssertEqual(
            catalog.retirementRefusal(for: "reminders_sample_gone"),
            "reminders_sample_gone was retired and has no replacement."
        )
        // Since M8 the engine is gone, so its covered tools refuse from the built-in map too.
        XCTAssertEqual(
            catalog.retirementRefusal(for: "reminders_today_numbered"),
            "reminders_today_numbered was retired. Use reminders_today instead."
        )
        XCTAssertEqual(catalog.declaredRetirements().count, 2)
    }

    func testTheRemindersCommandToolIsRetiredAndNeverListedOrCalled() throws {
        let spec = try Self.reminders()
        XCTAssertNil(spec.guards?.first { $0.tool == "run" })
        // The catalog knows it from the bundled description alone, without a saved surface.
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(bundled: ["reminders"], specs: [spec], defaults: defaults)
        XCTAssertEqual(catalog.retiredTools(), ["reminders_run", "reminders_workspace_mutate"])
        let refusal = try XCTUnwrap(catalog.retirementRefusal(for: "reminders_run"))
        XCTAssertTrue(refusal.hasPrefix("reminders_run was retired. Use reminders_read"), refusal)
        let mutated = try XCTUnwrap(catalog.retirementRefusal(for: "reminders_workspace_mutate"))
        XCTAssertTrue(mutated.hasPrefix("reminders_workspace_mutate was retired. Use reminders_create"), mutated)
        // The read-only command tool retired with the engine (M8) and refuses from the built-in map.
        let read = try XCTUnwrap(catalog.retirementRefusal(for: "reminders_read"))
        XCTAssertTrue(read.hasPrefix("reminders_read was retired. Use reminders_fetch"), read)
    }

    func testARelayedChangeToARetiredToolIsRefused() throws {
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
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        var surface = EngineSurface()
        surface.retired = [EngineRetirement(tool: "fake_create", replacement: ["reminders_create"])]
        defaults.set(try JSONEncoder().encode(surface), forKey: "engineSurface.reminders")
        let catalog = EngineCatalog(bundled: ["reminders"], specs: [manifest], defaults: defaults)
        let everything: Set<String> = ["fake_relay", "fake_create", "fake_update"]
        func refusal(_ change: String) -> String? {
            catalog.relayRefusal(
                of: ["tool": .string(change), "arguments": [:]],
                tool: "fake_relay",
                offered: everything,
                isRemote: false
            )
        }
        XCTAssertEqual(
            refusal("create"),
            "fake_create was retired. Use reminders_create instead. Nothing was changed."
        )
        XCTAssertNil(refusal("update"))
    }

    func testASurfaceSavedBeforeRetirementsStillLoads() throws {
        let old = Data(
            #"{"prompts":[],"resources":[],"templates":[],"readRules":[],"completions":{},"covered":[{"tool":"reminders_sample_a","by":["reminders_x"]}]}"#
                .utf8
        )
        let surface = try JSONDecoder().decode(EngineSurface.self, from: old)
        XCTAssertEqual(surface.covered, [EngineCoverage(tool: "reminders_sample_a", by: ["reminders_x"])])
        XCTAssertEqual(surface.retired, [])
        let again = try JSONDecoder().decode(EngineSurface.self, from: try JSONEncoder().encode(surface))
        XCTAssertEqual(again, surface)
    }

    // MARK: - Clients on other devices

    private static let plainSchema: Value = ["type": "object", "properties": ["title": ["type": "string"]]]
    private static let commandSchema: Value = ["type": "object", "properties": ["args": ["type": "array"]]]

    private func limitedEngine() -> EngineSpec {
        EngineSpec(
            id: "fake",
            prefix: "fake_",
            executable: "/usr/bin/false",
            arguments: [],
            environment: [:],
            commandLine: EngineCommandLine(
                name: "fake_cli",
                description: "",
                arguments: [],
                allowedCommands: ["list"]
            ),
            guards: [
                EngineToolGuard(
                    tool: "run",
                    arguments: "args",
                    standardInput: "stdin",
                    commands: [
                        EngineCommandRule(names: ["draw"], inputFiles: ["--from"], standardInput: true),
                        EngineCommandRule(
                            names: ["write"],
                            options: ["--items"],
                            jsonOptions: ["--items"],
                            refusedKeys: ["file"]
                        ),
                        EngineCommandRule(names: ["paste"], localOnly: true),
                        EngineCommandRule(names: ["list"]),
                    ]
                )
            ],
            readRoots: [directory.appendingPathComponent("root").path],
            remoteTools: [
                EngineRemoteRule(tool: "fake_attach", arguments: ["id", "payload", "filename"]),
                EngineRemoteRule(
                    tool: "fake_draft",
                    objectArrays: ["attachments": ["name", "payload"]]
                ),
            ]
        )
    }

    func testARemoteClientSendsOnlyTheFormsThatARuleLists() {
        let spec = limitedEngine()
        func refusal(_ tool: String, _ arguments: [String: Value]) -> String? {
            spec.remoteRefusal(of: arguments, tool: tool, schema: Self.plainSchema)
        }
        XCTAssertNil(refusal("fake_attach", ["id": "a", "payload": "YQ==", "filename": "a.txt"]))
        XCTAssertNotNil(refusal("fake_attach", ["id": "a", "file_path": "/etc/hosts"]))
        XCTAssertNotNil(refusal("fake_attach", ["id": "a", "file_path": .null]))
        XCTAssertNil(refusal("fake_draft", ["to": "a"]))
        XCTAssertNil(refusal("fake_draft", ["attachments": .null]))
        XCTAssertNil(refusal("fake_draft", ["attachments": [["name": "a", "payload": "YQ=="]]]))
        let refused: [Value] = [
            "/etc/hosts",
            ["path": "/etc/hosts"],
            ["/etc/hosts"],
            [["name": "a"], ["name": "b", "path": "/etc/hosts"]],
            [[["name": "a"]]],
            [["name": "a", "Path": "/etc/hosts"]],
            true,
        ]
        for attachments in refused {
            XCTAssertNotNil(refusal("fake_draft", ["attachments": attachments]), "\(attachments)")
        }
        XCTAssertNil(refusal("fake_other", ["title": "a"]))
        // A tool without a rule whose arguments include a list of objects with a path is refused.
        let listsPaths: Value = [
            "type": "object",
            "properties": [
                "files": ["type": "array", "items": ["type": "object", "properties": ["path": ["type": "string"]]]]
            ],
        ]
        XCTAssertNotNil(spec.remoteRefusal(of: [:], tool: "fake_send", schema: listsPaths))
        // The same arguments are refused even when the schema doesn't advertise them.
        XCTAssertNotNil(refusal("fake_other", ["files": [["path": "/etc/hosts"]]]))
        XCTAssertNotNil(refusal("fake_other", ["file": ["Path": "/etc/hosts"]]))
        XCTAssertNil(spec.remoteRefusal(of: ["attachments": .null], tool: "fake_draft", schema: listsPaths))
        // A description that says nothing about other devices lets none of them in.
        var silent = spec
        silent.remoteTools = nil
        XCTAssertNotNil(silent.remoteRefusal(of: [:], tool: "fake_other", schema: Self.plainSchema))
    }

    func testARemoteClientCannotNameAFileInACommand() throws {
        let spec = limitedEngine()
        let file = directory.appendingPathComponent("root/a.svg").path
        func refusal(_ arguments: [Value], input: Value? = nil) -> String? {
            var values: [String: Value] = ["args": .array(arguments)]
            if let input { values["stdin"] = input }
            return spec.remoteRefusal(of: values, tool: "fake_run", schema: Self.commandSchema)
        }
        // A client on this Mac may name a file inside a read root.
        let local = try XCTUnwrap(spec.guards?.first)
        XCTAssertNoThrow(
            try local.check(
                ["args": ["draw", "--from", .string(file)]],
                readRoots: spec.readRoots ?? [],
                home: directory.path
            )
        )
        XCTAssertNotNil(refusal(["draw", "--from", .string(file)]))
        XCTAssertNotNil(refusal(["draw", .string("--from=" + file)]))
        XCTAssertNil(refusal(["draw", "--from", "-"], input: "<svg/>"))
        XCTAssertNil(refusal(["list"]))
        XCTAssertNotNil(refusal(["write", "--items", "[]"]))
        XCTAssertNotNil(refusal(["paste"]))
        XCTAssertNotNil(refusal(["unknown"]))
        // A command line without rules for its options, and a tool that runs commands without a guard.
        XCTAssertNotNil(spec.remoteRefusal(of: ["args": ["list"]], tool: "fake_cli", schema: Self.commandSchema))
        XCTAssertNotNil(spec.remoteRefusal(of: [:], tool: "fake_exec", schema: Self.commandSchema))
    }

    func testARemoteClientCanStillRunTheRemindersCommands() throws {
        let spec = try Self.reminders()
        func refusal(_ tool: String, _ arguments: [Value], input: Value? = nil) -> String? {
            var values: [String: Value] = ["args": .array(arguments)]
            if let input { values["stdin"] = input }
            return spec.remoteRefusal(of: values, tool: tool, schema: Self.commandSchema)
        }
        XCTAssertNil(refusal("reminders_read", ["today", "--json"]))
        XCTAssertNil(
            spec.remoteRefusal(of: ["title": "x"], tool: "reminders_create_reminder", schema: Self.plainSchema)
        )
    }

    func testTheCatalogRefusesWhatItCannotCheckForARemoteClient() throws {
        let suite = "EngineGuardTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tool = EngineTool(
            name: "fake_attach",
            description: "",
            inputSchema: Self.plainSchema,
            readOnly: false,
            destructive: false,
            idempotent: false,
            openWorld: false
        )
        defaults.set(try JSONEncoder().encode([tool]), forKey: "engineTools.fake")
        let catalog = EngineCatalog(bundled: ["fake"], specs: [limitedEngine()], defaults: defaults)
        XCTAssertNil(catalog.remoteRefusal(of: ["id": "a"], tool: "fake_attach"))
        XCTAssertNotNil(catalog.remoteRefusal(of: ["file_path": "/etc/hosts"], tool: "fake_attach"))
        XCTAssertNotNil(catalog.remoteRefusal(of: [:], tool: "notes_attach_clipboard"))
        XCTAssertNil(catalog.remoteRefusal(of: ["path": "a"], tool: "notes_search"))
        let undescribed = EngineCatalog(bundled: ["fake"], defaults: defaults)
        XCTAssertNotNil(undescribed.remoteRefusal(of: [:], tool: "fake_attach"))
    }

    // MARK: - Relaying tools

    func testARelayPassesOnlyMappedChangesThatTheClientMayMake() throws {
        var spec = limitedEngine()
        spec.relays = [
            EngineRelay(
                tool: "fake_once",
                selector: "tool",
                payload: "arguments",
                changes: [
                    "create": ["fake_create"],
                    "attach": ["fake_attach"],
                    "both": ["fake_create", "fake_attach"],
                    "nothing": [],
                ]
            )
        ]
        let suite = "EngineGuardTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tools = ["fake_once", "fake_create", "fake_attach"].map { name in
            EngineTool(
                name: name,
                description: "",
                inputSchema: Self.plainSchema,
                readOnly: false,
                destructive: false,
                idempotent: false,
                openWorld: false
            )
        }
        defaults.set(try JSONEncoder().encode(tools), forKey: "engineTools.fake")
        let catalog = EngineCatalog(bundled: ["fake"], specs: [spec], defaults: defaults)
        XCTAssertTrue(catalog.isRelay("fake_once"))
        XCTAssertFalse(catalog.isRelay("fake_create"))
        let everything: Set<String> = ["fake_once", "fake_create", "fake_attach"]
        func refusal(
            _ change: Value,
            _ arguments: Value = ["id": "a"],
            offered: Set<String>,
            isRemote: Bool = false
        ) -> String? {
            catalog.relayRefusal(
                of: ["tool": change, "arguments": arguments],
                tool: "fake_once",
                offered: offered,
                isRemote: isRemote
            )
        }
        XCTAssertNil(refusal("create", offered: everything))
        XCTAssertNil(refusal("both", offered: everything))
        for change in ["delete", "fake_create", "nothing", "", 1, .null] as [Value] {
            XCTAssertNotNil(refusal(change, offered: everything), "\(change)")
        }
        XCTAssertNotNil(refusal("create", "text", offered: everything))
        // Every tool that the change equals must be one that the client may call now.
        XCTAssertNotNil(refusal("attach", offered: ["fake_once", "fake_create"]))
        XCTAssertNotNil(refusal("both", offered: ["fake_once", "fake_create"]))
        XCTAssertNil(refusal("create", offered: ["fake_once", "fake_create"]))
        // The change's arguments meet the same limits for a client on another device.
        let named: Value = ["id": "a", "file_path": "/etc/hosts"]
        XCTAssertNil(refusal("attach", named, offered: everything))
        XCTAssertNotNil(refusal("attach", named, offered: everything, isRemote: true))
        XCTAssertNil(refusal("attach", offered: everything, isRemote: true))
        XCTAssertNil(catalog.relayRefusal(of: [:], tool: "fake_create", offered: [], isRemote: true))
    }

    func testTheWorkspaceMutationRelayRetiredWithItsTool() throws {
        let spec = try Self.reminders()
        // M5 retired the workspace mutation tool (stage B) and removed its relay with it:
        // the operation journal covers its kinds natively now.
        XCTAssertTrue(spec.relays?.isEmpty ?? true)
        XCTAssertEqual(spec.retired?.last?.tool, "reminders_workspace_mutate")
    }

    // MARK: - Hidden reminder lists

    private func catalogWithEngineTools(_ names: [String]) throws -> EngineCatalog {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let tools = names.map {
            EngineTool(
                name: $0,
                description: "",
                inputSchema: Self.plainSchema,
                readOnly: false,
                destructive: false,
                idempotent: false,
                openWorld: false
            )
        }
        defaults.set(try JSONEncoder().encode(tools), forKey: "engineTools.reminders")
        return EngineCatalog(bundled: ["reminders"], defaults: defaults)
    }

    func testEngineToolsAreOfferedWhileEveryReminderListIsShared() throws {
        let catalog = try catalogWithEngineTools(["reminders_today_numbered", "reminders_read"])
        XCTAssertEqual(catalog.heldTools(listsHidden: false), [])
        XCTAssertNil(catalog.listHoldRefusal(for: "reminders_today_numbered", listsHidden: false))
    }

    func testEngineToolsAreWithheldAndRefusedWhileAReminderListIsHidden() throws {
        let catalog = try catalogWithEngineTools(["reminders_today_numbered", "reminders_read"])
        XCTAssertEqual(catalog.heldTools(listsHidden: true), ["reminders_today_numbered", "reminders_read"])
        let refusal = try XCTUnwrap(catalog.listHoldRefusal(for: "reminders_read", listsHidden: true))
        XCTAssertTrue(refusal.contains("reminder lists are hidden from iMCP+ in Settings"), refusal)
        XCTAssertTrue(refusal.contains("until every list is shared again"), refusal)
        // iMCP's own tools, and tools of other engines, are never held.
        XCTAssertNil(catalog.listHoldRefusal(for: "reminders_lists", listsHidden: true))
        XCTAssertNil(catalog.listHoldRefusal(for: "notes_search", listsHidden: true))
    }

    // MARK: - A tool that needs an engine no build bundles

    func testNotesDeleteFolderIsRefusedWhenTheNotesEngineIsNotBundled() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(bundled: [], defaults: defaults)
        XCTAssertFalse(catalog.isBundled(EngineCatalog.notesEngine))
        XCTAssertEqual(
            catalog.engineGatedRefusal(for: "notes_delete_folder"),
            "notes_delete_folder can't run in this copy of iMCP+: "
                + "it deletes folders through the Notes engine in iMCP+ Helper, and no current build bundles that engine. "
                + "Nothing was changed. Delete the folder in the Notes app, moving its notes out first."
        )
    }

    func testNotesDeleteFolderIsNotEngineGatedWhenTheNotesEngineIsBundled() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(bundled: ["notes"], defaults: defaults)
        XCTAssertTrue(catalog.isBundled(EngineCatalog.notesEngine))
        XCTAssertNil(catalog.engineGatedRefusal(for: "notes_delete_folder"))
    }

    func testTheEngineGateRefusesNoOtherToolWhenTheNotesEngineIsNotBundled() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(bundled: [], defaults: defaults)
        for tool in ["notes_create_folder", "notes_create_smart_folder", "notes_delete_smart_folder", "notes_status"] {
            XCTAssertNil(catalog.engineGatedRefusal(for: tool), tool)
        }
    }

    func testARetiredToolStillRefusesThroughRetirementAndNotTheEngineGate() throws {
        // `ServerController` checks retirement first, so a retired name keeps its retirement
        // refusal, and `notes_delete_folder` is not retired, so the engine gate can answer it.
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(bundled: [], defaults: defaults)
        XCTAssertEqual(
            catalog.retirementRefusal(for: "notes_doctor"),
            "notes_doctor was retired. Use notes_status instead."
        )
        XCTAssertNil(catalog.engineGatedRefusal(for: "notes_doctor"))
        XCTAssertNil(catalog.retirementRefusal(for: "notes_delete_folder"))
    }

    func testEngineAccessLeavesOutHeldAndRetiredToolsLikeTheToolList() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineTests-\(UUID().uuidString)"))
        let tools = ["reminders_today_numbered", "reminders_read", "reminders_run"].map {
            EngineTool(
                name: $0,
                description: "",
                inputSchema: Self.plainSchema,
                readOnly: true,
                destructive: false,
                idempotent: true,
                openWorld: false
            )
        }
        defaults.set(try JSONEncoder().encode(tools), forKey: "engineTools.reminders")
        var surface = EngineSurface()
        surface.retired = [EngineRetirement(tool: "reminders_run", replacement: ["reminders_read"])]
        defaults.set(try JSONEncoder().encode(surface), forKey: "engineSurface.reminders")
        let catalog = EngineCatalog(bundled: ["reminders"], defaults: defaults)
        let offered: [(engine: String?, name: String)] = [
            ("reminders", "reminders_today_numbered"), ("reminders", "reminders_read"), ("reminders", "reminders_run"),
            (nil, "reminders_lists"), ("notes", "notes_read_command"),
        ]

        let open = catalog.access(offered: offered, listsHidden: false)
        XCTAssertEqual(open["reminders"], ["reminders_today_numbered", "reminders_read"])
        XCTAssertEqual(open["notes"], ["notes_read_command"])
        XCTAssertEqual(catalog.withheldTools(listsHidden: false), ["reminders_run"])

        // While a list is hidden, the Reminders engine gets no access at all, so its prompts,
        // resources, templates, and completions are withheld with its tools. Other engines keep theirs.
        let held = catalog.access(offered: offered, listsHidden: true)
        XCTAssertNil(held["reminders"])
        XCTAssertEqual(held["notes"], ["notes_read_command"])
        XCTAssertEqual(
            catalog.withheldTools(listsHidden: true),
            ["reminders_today_numbered", "reminders_read", "reminders_run"]
        )
        XCTAssertFalse(EngineCatalog.allows([], held["reminders"]))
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
        // Lists can't be checked without Reminders access, so the link stays closed.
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
