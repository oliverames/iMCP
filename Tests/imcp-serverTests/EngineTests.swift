import XCTest

final class EngineTests: XCTestCase {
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
                    allowedCommands: ["rmfolder"]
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
            arguments: ["args": ["rmfolder", "a b"]]
        )
        XCTAssertEqual(result.content.first?.objectValue?["text"], "rmfolder a b\n")
        for refused in [["attach"], ["--json", "rmfolder"], ["rmfold"], []] as [[Value]] {
            let response = await host.perform(
                EngineRequest(operation: .call, engine: "fake", tool: "fake_cli", arguments: ["args": .array(refused)])
            )
            XCTAssertNotNil(response.error, "\(refused)")
        }
    }

    func testAMissingEngineIsReported() async {
        let response = await host.perform(EngineRequest(operation: .list, engine: "absent"))
        XCTAssertEqual(response.error, "This build of iMCP Helper doesn't include the absent engine.")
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
}
