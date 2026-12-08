import Foundation
import MCP
import XCTest

/// These tests never open Shortcuts or add anything to its library.
/// They sign only a file in a temporary folder.
final class ShortcutsCreateTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutsCreateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func actions(_ items: [Value]) throws -> [ShortcutAction] {
        try ShortcutsCreate.validatedActions(from: .array(items))
    }

    private func assertInvalid(
        _ body: () throws -> Void,
        contains text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertTrue("\(error)".contains(text), "\(error)", file: file, line: line)
        }
    }

    // MARK: - Tools

    func testCreateIsAWriteAndTheViewAndFolderToolsAreReads() {
        let service = ShortcutsService.shared
        XCTAssertEqual(service.tools.first { $0.name == "shortcuts_create" }?.isWrite, true)
        for name in ["shortcuts_list", "shortcuts_folders", "shortcuts_view"] {
            XCTAssertEqual(service.tools.first { $0.name == name }?.isWrite, false, name)
        }
        XCTAssertEqual(service.tools.first { $0.name == "shortcuts_run" }?.isWrite, true)
        let description = service.tools.first { $0.name == "shortcuts_create" }?.description ?? ""
        XCTAssertFalse(description.contains("\u{2014}"))
    }

    // MARK: - Validation

    func testNames() throws {
        XCTAssertEqual(try ShortcutsCreate.validatedName("  Morning  "), "Morning")
        assertInvalid({ _ = try ShortcutsCreate.validatedName("   ") }, contains: "empty")
        assertInvalid({ _ = try ShortcutsCreate.validatedName("a\nb") }, contains: "control")
        assertInvalid(
            { _ = try ShortcutsCreate.validatedName(String(repeating: "a", count: 101)) },
            contains: "at most"
        )
    }

    func testColorsAndGlyphs() throws {
        XCTAssertNil(try ShortcutsCreate.validatedColor(nil))
        XCTAssertEqual(try ShortcutsCreate.validatedColor(" Dark Orange "), 4_251_333_119)
        assertInvalid({ _ = try ShortcutsCreate.validatedColor("mauve") }, contains: "color must be one of")
        XCTAssertEqual(try ShortcutsCreate.validatedGlyph(59_771), 59_771)
        assertInvalid({ _ = try ShortcutsCreate.validatedGlyph(70_000) }, contains: "glyph")
        assertInvalid({ _ = try ShortcutsCreate.validatedGlyph(-1) }, contains: "glyph")
    }

    func testIdentifiers() {
        for good in ["is.workflow.actions.gettext", "com.apple.mobilenotes.SharingExtension"] {
            XCTAssertTrue(ShortcutsCreate.isValidIdentifier(good), good)
        }
        for bad in ["", "gettext", "is.workflow.actions.", "is workflow.actions.x", "../x.y", "a..b"] {
            XCTAssertFalse(ShortcutsCreate.isValidIdentifier(bad), bad)
        }
    }

    func testActionShapes() throws {
        assertInvalid({ _ = try ShortcutsCreate.validatedActions(from: nil) }, contains: "required")
        assertInvalid({ _ = try ShortcutsCreate.validatedActions(from: .string("x")) }, contains: "array")
        assertInvalid({ _ = try self.actions([]) }, contains: "empty")
        assertInvalid({ _ = try self.actions([.string("x")]) }, contains: "actions[0]")
        assertInvalid({ _ = try self.actions([.object(["identifier": .string("nope")])]) }, contains: "identifier")
        assertInvalid(
            {
                _ = try self.actions([
                    .object(["identifier": .string("is.workflow.actions.gettext"), "parameters": .string("x")])
                ])
            },
            contains: "parameters must be an object"
        )
        assertInvalid(
            {
                _ = try self.actions([
                    .object([
                        "identifier": .string("is.workflow.actions.gettext"),
                        "parameters": .object(["WFTextActionText": .null]),
                    ])
                ])
            },
            contains: "can't be null"
        )
        let many = Array(
            repeating: Value.object(["identifier": .string("is.workflow.actions.comment")]),
            count: ShortcutsCreate.maximumActions + 1
        )
        assertInvalid({ _ = try self.actions(many) }, contains: "at most")

        var nested: Value = .string("x")
        for _ in 0 ..< (ShortcutsCreate.maximumDepth + 1) { nested = .array([nested]) }
        assertInvalid(
            {
                _ = try self.actions([
                    .object([
                        "identifier": .string("is.workflow.actions.gettext"), "parameters": .object(["a": nested]),
                    ])
                ])
            },
            contains: "deep"
        )
    }

    // MARK: - Building

    func testWorkflowPropertyList() throws {
        let built = try actions([
            .object([
                "identifier": .string("is.workflow.actions.gettext"),
                "parameters": .object(["WFTextActionText": .string("Hello")]),
            ]),
            .object([
                "identifier": .string("is.workflow.actions.wait"),
                "parameters": .object(["WFDelayTime": .int(2), "Flag": .bool(true), "Ratio": .double(0.5)]),
            ]),
            .object(["identifier": .string("is.workflow.actions.getclipboard")]),
        ])
        let data = try ShortcutsCreate.serialized(
            ShortcutsCreate.workflow(actions: built, color: 463_140_863, glyph: 59_771)
        )
        XCTAssertEqual(Array(data.prefix(6)), Array("bplist".utf8))

        let plist = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
        let steps = try XCTUnwrap(plist["WFWorkflowActions"] as? [[String: Any]])
        XCTAssertEqual(steps.count, 3)
        XCTAssertEqual(steps[0]["WFWorkflowActionIdentifier"] as? String, "is.workflow.actions.gettext")
        XCTAssertEqual(
            (steps[0]["WFWorkflowActionParameters"] as? [String: Any])?["WFTextActionText"] as? String,
            "Hello"
        )
        let wait = try XCTUnwrap(steps[1]["WFWorkflowActionParameters"] as? [String: Any])
        XCTAssertEqual(wait["WFDelayTime"] as? Int, 2)
        XCTAssertEqual(wait["Flag"] as? Bool, true)
        XCTAssertEqual(wait["Ratio"] as? Double, 0.5)
        XCTAssertEqual((steps[2]["WFWorkflowActionParameters"] as? [String: Any])?.count, 0)
        let icon = try XCTUnwrap(plist["WFWorkflowIcon"] as? [String: Any])
        XCTAssertEqual(icon["WFWorkflowIconStartColor"] as? Int, 463_140_863)
        XCTAssertEqual(icon["WFWorkflowIconGlyphNumber"] as? Int, 59_771)
        XCTAssertEqual(plist["WFWorkflowMinimumClientVersion"] as? Int, 900)
        XCTAssertEqual(plist["WFWorkflowClientVersion"] as? String, "1200")
    }

    func testIconIsLeftOutWhenNotGiven() throws {
        let plist = ShortcutsCreate.workflow(actions: [], color: nil, glyph: nil)
        XCTAssertEqual((plist["WFWorkflowIcon"] as? [String: Any])?.count, 0)
    }

    func testFileNames() {
        XCTAssertEqual(ShortcutsCreate.fileName(for: "Plan: A/B"), "Plan- A-B")
        XCTAssertEqual(ShortcutsCreate.fileName(for: ".hidden"), "_hidden")
        XCTAssertEqual(ShortcutsCreate.fileName(for: "Café ☕"), "Café ☕")
    }

    // MARK: - Import steps

    private final class FakeSteps: ShortcutsImportSteps, @unchecked Sendable {
        var signed: [(input: URL, output: URL, inputExisted: Bool)] = []
        var opened: [URL] = []
        var failSigning = false
        var failOpening = false

        func sign(input: URL, output: URL) async throws {
            signed.append((input, output, FileManager.default.fileExists(atPath: input.path)))
            if failSigning { throw ShortcutsCreateError.signingFailed("no") }
            try Data("signed".utf8).write(to: output)
        }

        func open(_ signedFile: URL) async throws {
            opened.append(signedFile)
            if failOpening { throw ShortcutsCreateError.couldNotOpen("no") }
        }
    }

    private let oneAction = [ShortcutAction(identifier: "is.workflow.actions.comment", parameters: [:])]

    func testImportSignsThenOpensAFileNamedAfterTheShortcutAndReportsPending() async throws {
        let steps = FakeSteps()
        let importer = ShortcutsImporter(steps: steps, directory: directory)
        let result = try await importer.importShortcut(name: "Plan: A", actions: oneAction, color: nil, glyph: nil)

        let signedCall = try XCTUnwrap(steps.signed.first)
        XCTAssertTrue(signedCall.inputExisted)
        XCTAssertEqual(signedCall.input.pathExtension, "shortcut")
        XCTAssertEqual(signedCall.output.lastPathComponent, "Plan- A.shortcut")
        XCTAssertEqual(steps.opened, [signedCall.output])
        XCTAssertTrue(FileManager.default.fileExists(atPath: signedCall.output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: signedCall.input.path), "the unsigned file is removed")
        XCTAssertEqual(result.objectValue?["status"]?.stringValue, "awaiting_confirmation")
        XCTAssertEqual(result.objectValue?["actionCount"]?.intValue, 1)
    }

    func testAFailureLeavesNothingBehindAndOpensNothingAfterASigningFailure() async throws {
        let steps = FakeSteps()
        steps.failSigning = true
        let importer = ShortcutsImporter(steps: steps, directory: directory)
        do {
            _ = try await importer.importShortcut(name: "A", actions: oneAction, color: nil, glyph: nil)
            XCTFail("signing failure was swallowed")
        } catch {
            XCTAssertEqual(error as? ShortcutsCreateError, .signingFailed("no"))
        }
        XCTAssertTrue(steps.opened.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])

        steps.failSigning = false
        steps.failOpening = true
        do {
            _ = try await importer.importShortcut(name: "A", actions: oneAction, color: nil, glyph: nil)
            XCTFail("open failure was swallowed")
        } catch {
            XCTAssertEqual(error as? ShortcutsCreateError, .couldNotOpen("no"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testOldFilesAreRemovedByTheNextImport() async throws {
        let old = directory.appendingPathComponent("old", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -7200)],
            ofItemAtPath: old.path
        )
        let recent = directory.appendingPathComponent("recent", isDirectory: true)
        try FileManager.default.createDirectory(at: recent, withIntermediateDirectories: true)

        let importer = ShortcutsImporter(steps: FakeSteps(), directory: directory)
        _ = try await importer.importShortcut(name: "A", actions: oneAction, color: nil, glyph: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
    }

    // MARK: - The real signing tool

    /// Signs the bytes of a built file, as iMCP+ Helper does, and adds nothing to the library.
    func testTheSigningToolAcceptsTheFileThatIsBuilt() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ShortcutSigning.toolPath))
        let data = try ShortcutsCreate.serialized(
            ShortcutsCreate.workflow(actions: oneAction, color: ShortcutsCreate.colors["blue"], glyph: nil)
        )
        let response = ShortcutSigning.perform(ShortcutSignRequest(unsigned: data), workDirectory: directory)
        // "Anyone" signing asks Apple's servers, so it needs an Apple Account and network access.
        // A CI runner has neither, so a refusal there skips the test. On a Mac it still fails.
        if let error = response.error, ProcessInfo.processInfo.environment["CI"] != nil {
            throw XCTSkip("shortcuts sign is not available on this runner: \(error)")
        }
        XCTAssertNil(response.error)
        XCTAssertGreaterThan(response.signed?.count ?? 0, 1000)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path),
            [],
            "the work folder is removed"
        )
    }

    func testSigningRefusesEmptyAndMalformedFilesAndReportsTheToolsMessage() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ShortcutSigning.toolPath))
        XCTAssertNotNil(ShortcutSigning.perform(ShortcutSignRequest(unsigned: Data()), workDirectory: directory).error)
        let bad = ShortcutSigning.perform(ShortcutSignRequest(unsigned: Data("nope".utf8)), workDirectory: directory)
        XCTAssertNil(bad.signed)
        XCTAssertFalse(bad.error?.isEmpty ?? true)
        let missingTool = ShortcutSigning.perform(
            ShortcutSignRequest(unsigned: Data("x".utf8)),
            workDirectory: directory,
            toolPath: "/nonexistent/shortcuts"
        )
        XCTAssertNotNil(missingTool.error)
    }

    func testSigningMessagesRoundTripThroughJSON() throws {
        let request = ShortcutSignRequest(unsigned: Data([1, 2, 3]))
        XCTAssertEqual(try JSONDecoder().decode(ShortcutSignRequest.self, from: JSONEncoder().encode(request)), request)
        let response = ShortcutSignResponse(signed: Data([4]), error: nil)
        XCTAssertEqual(
            try JSONDecoder().decode(ShortcutSignResponse.self, from: JSONEncoder().encode(response)),
            response
        )
    }

    // MARK: - Reading the list output

    func testFolderListingParsing() {
        let output = """
            Favorites (1FE3CB9E-0EB9-4FF9-B783-F76312C35386)
            Home (Main) (5E73C79A-4B91-4B8F-9C83-A78FEF907749)
            No identifier

            """
        let entries = ShortcutsListParsing.entries(from: output)
        XCTAssertEqual(entries.map(\.name), ["Favorites", "Home (Main)", "No identifier"])
        XCTAssertEqual(entries[0].identifier, "1FE3CB9E-0EB9-4FF9-B783-F76312C35386")
        XCTAssertEqual(entries[1].identifier, "5E73C79A-4B91-4B8F-9C83-A78FEF907749")
        XCTAssertNil(entries[2].identifier)
    }
}
