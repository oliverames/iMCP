import MCP
import XCTest

/// Which engine calls hold the engine's app open. The tools here are made up.
final class EngineNeedsAppTests: XCTestCase {
    private func spec(_ extra: String = "") throws -> EngineSpec {
        let json = """
            {"id": "notes", "prefix": "fake_", "executable": "/usr/bin/true", "arguments": [],
             "environment": {}\(extra)}
            """
        return try JSONDecoder().decode(EngineSpec.self, from: Data(json.utf8))
    }

    func testAnAbsentFieldDecodesAsNilAndEveryChangeKeepsHoldingTheApp() throws {
        let spec = try spec()
        XCTAssertNil(spec.needsApp)
        XCTAssertTrue(spec.holdsApp(for: "fake_change", readOnly: false))
        XCTAssertFalse(spec.holdsApp(for: "fake_look", readOnly: true))
    }

    func testTrueAndFalseDecodePerTool() throws {
        let spec = try spec(#", "needsApp": {"fake_scripted": true, "fake_direct": false}"#)
        XCTAssertEqual(spec.needsApp, ["fake_scripted": true, "fake_direct": false])
        XCTAssertTrue(spec.holdsApp(for: "fake_scripted", readOnly: false))
        XCTAssertFalse(spec.holdsApp(for: "fake_direct", readOnly: false))
        XCTAssertTrue(spec.holdsApp(for: "fake_unlisted", readOnly: false), "A tool without an entry needs the app")
    }

    func testAToolThatOnlyReadsNeverHoldsTheAppWhateverTheFieldSays() throws {
        let spec = try spec(#", "needsApp": {"fake_look": true}"#)
        XCTAssertFalse(spec.holdsApp(for: "fake_look", readOnly: true))
    }

    func testTheFieldSurvivesAnEncodeAndDecode() throws {
        let spec = try spec(#", "needsApp": {"fake_direct": false, "fake_look": false}"#)
        let again = try JSONDecoder().decode(EngineSpec.self, from: JSONEncoder().encode(spec))
        XCTAssertEqual(again, spec)
    }

    func testTheRemindersDescriptionNamesOnlyToolsWithItsPrefix() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Scripts/reminders-engine.json")
        let spec = try JSONDecoder().decode(EngineSpec.self, from: Data(contentsOf: url))
        let marks = try XCTUnwrap(spec.needsApp)
        XCTAssertFalse(marks.isEmpty)
        XCTAssertTrue(marks.keys.allSatisfy { $0.hasPrefix(spec.prefix) })
    }

    func testOnlyTheCallsThatNeedTheAppOpenIt() async throws {
        let app = "com.apple.Notes"
        let workspace = RecordingWorkspace()
        let launcher = AppLauncher(workspace: workspace, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let spec = try spec(#", "needsApp": {"fake_direct": false, "fake_look": false}"#)
        let tools = ["fake_look": true, "fake_peek": true, "fake_direct": false, "fake_scripted": false].map {
            name,
            readOnly in
            EngineTool(
                name: name,
                title: nil,
                description: name,
                inputSchema: .object([:]),
                readOnly: readOnly,
                destructive: !readOnly,
                idempotent: readOnly,
                openWorld: false,
                meta: nil
            )
        }
        // fake_look reads and is marked app-free; fake_peek reads with no entry, which Notes holds (its reads can
        // script Notes); fake_direct changes and is marked app-free; fake_scripted changes with no entry.
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineNeedsAppTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(
            bundled: ["notes"],
            specs: [spec],
            defaults: defaults,
            launcher: launcher
        ) { request in
            switch request.operation {
            case .list: EngineResponse(tools: tools)
            default: EngineResponse(result: EngineResult(content: [], isError: false))
            }
        }
        _ = try await catalog.refresh("notes")

        for name in ["fake_look", "fake_direct"] {
            let tool = try XCTUnwrap(catalog.tools(for: "notes").first { $0.name == name })
            _ = try await tool.callAsFunction([:])
        }
        let launchesWithout = await workspace.launches
        XCTAssertTrue(launchesWithout.isEmpty, "A read and a tool marked as app-free don't open the app")

        let scripted = try XCTUnwrap(catalog.tools(for: "notes").first { $0.name == "fake_scripted" })
        _ = try await scripted.callAsFunction([:])
        let launches = await workspace.launches
        XCTAssertEqual(launches, [app])
    }

    func testANotesReadWithoutAMarkOpensNotesHidden() async throws {
        let spec = try spec(#", "needsApp": {"fake_look": false}"#)
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "EngineNeedsAppTests-\(UUID().uuidString)"))
        let catalog = EngineCatalog(bundled: ["notes"], specs: [spec], defaults: defaults)
        XCTAssertTrue(catalog.holdsApp(for: "fake_peek", engine: "notes", readOnly: true))
        XCTAssertFalse(catalog.holdsApp(for: "fake_look", engine: "notes", readOnly: true))
        XCTAssertFalse(catalog.holdsApp(for: "fake_look", engine: "mail", readOnly: true))
    }
}

private actor RecordingWorkspace: AppLaunching {
    private(set) var launches: [String] = []
    private var running: Set<String> = []

    func isRunning(_ bundleID: String) -> Bool { running.contains(bundleID) }
    func launchHidden(_ bundleID: String) {
        launches.append(bundleID)
        running.insert(bundleID)
    }
    func isInUse(_ bundleID: String) -> Bool { false }
    func quit(_ bundleID: String) { running.remove(bundleID) }
}
