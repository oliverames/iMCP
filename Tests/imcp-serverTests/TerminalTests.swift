import Darwin
import Foundation
import MCP
import XCTest

final class TerminalCommandTests: XCTestCase {
    private let example = "rg [--ignore-case] [--max-count {limit:integer}] {pattern} [{folders...}]"

    func testPlaceholdersBecomeParameters() throws {
        let command = try TerminalCommand(example)
        XCTAssertEqual(command.program, "rg")
        XCTAssertEqual(command.parameters.map(\.name), ["ignore_case", "limit", "pattern", "folders"])
        XCTAssertEqual(command.parameters.map(\.kind), [.flag, .integer, .text, .list])
        XCTAssertEqual(command.parameters.map(\.isRequired), [false, false, true, false])

        let schema = command.inputSchema(descriptions: ["pattern": "What to find"]).objectValue
        XCTAssertEqual(schema?["type"], "object")
        XCTAssertEqual(schema?["required"], ["pattern"])
        XCTAssertEqual(schema?["additionalProperties"], false)
    }

    func testArgumentsKeepEachValueWhole() throws {
        let command = try TerminalCommand(example)
        XCTAssertEqual(
            try command.arguments(for: ["pattern": "a b; rm -rf ~ $(x)"], home: "/h"),
            ["a b; rm -rf ~ $(x)"]
        )
        XCTAssertEqual(
            try command.arguments(
                for: ["pattern": "x", "ignore_case": true, "limit": 3, "folders": ["/a", "/b c"]],
                home: "/h"
            ),
            ["--ignore-case", "--max-count", "3", "x", "/a", "/b c"]
        )
        XCTAssertEqual(try command.arguments(for: ["pattern": "x", "ignore_case": false], home: "/h"), ["x"])
    }

    func testValuesCannotBecomeOptions() throws {
        let command = try TerminalCommand("rg --max-count {limit:integer} {pattern}")
        XCTAssertThrowsError(try command.arguments(for: ["pattern": "--pre=/bin/sh", "limit": 1], home: "/h"))
        // A number may be negative.
        XCTAssertEqual(
            try command.arguments(for: ["pattern": "x", "limit": -1], home: "/h"),
            ["--max-count", "-1", "x"]
        )
        let separated = try TerminalCommand("rg -- {pattern}")
        XCTAssertEqual(try separated.arguments(for: ["pattern": "-x"], home: "/h"), ["--", "-x"])
        let attached = try TerminalCommand("rg --regexp={pattern}")
        XCTAssertEqual(try attached.arguments(for: ["pattern": "-x"], home: "/h"), ["--regexp=-x"])
    }

    func testNoPlaceholderArrangementLetsAValueBecomeAnOption() throws {
        // After an empty value, and with a combining character joined to the dash.
        let joined = try TerminalCommand("rg {prefix}{pattern}")
        XCTAssertThrowsError(try joined.arguments(for: ["prefix": "", "pattern": "--pre=x"], home: "/h"))
        XCTAssertThrowsError(try joined.arguments(for: ["prefix": "-\u{301}x", "pattern": "y"], home: "/h"))
        // An empty list leaves its whole group out, so the option can't take the next word.
        let listed = try TerminalCommand("grep [-e {patterns...}] {file}")
        XCTAssertEqual(try listed.arguments(for: ["patterns": [], "file": "f"], home: "/h"), ["f"])
    }

    func testSeparatorsAndBracketsInsideGroups() throws {
        let separated = try TerminalCommand("rg [-- {path}]")
        XCTAssertEqual(try separated.arguments(for: ["path": "-x"], home: "/h"), ["--", "-x"])
        XCTAssertFalse(try TerminalCommand("git log [-- {paths...}]").acceptsOptions)
        // The group's `--` doesn't protect what comes after the group.
        let later = try TerminalCommand("tool [-- {a}] {b}")
        XCTAssertThrowsError(try later.arguments(for: ["b": "-x"], home: "/h"))
        let nested = try TerminalCommand("jq [--path .a[0]] {file}")
        XCTAssertEqual(
            try nested.arguments(for: ["path": true, "file": "f"], home: "/h"),
            ["--path", ".a[0]", "f"]
        )
    }

    func testBadValuesAreRefused() throws {
        let command = try TerminalCommand("tool {count:integer} [--range {from} {to}]")
        XCTAssertThrowsError(try command.arguments(for: [:], home: "/h"))
        XCTAssertThrowsError(try command.arguments(for: ["count": "3"], home: "/h"))
        XCTAssertThrowsError(try command.arguments(for: ["count": 1, "other": "x"], home: "/h"))
        XCTAssertThrowsError(try command.arguments(for: ["count": 1, "from": "a"], home: "/h"))
        XCTAssertThrowsError(try command.arguments(for: ["count": 1, "from": "a\0", "to": "b"], home: "/h"))
    }

    func testAListOfOptionsIsNotReadOnly() throws {
        let open = try TerminalCommand("git {args...}")
        XCTAssertTrue(open.acceptsOptions)
        XCTAssertFalse(TerminalToolDefinition(isReadOnly: true).isEffectivelyReadOnly(open))
        XCTAssertFalse(try TerminalCommand("git log -- {paths...}").acceptsOptions)
    }

    func testQuotesAndOtherBracesAreLiteral() throws {
        let command = try TerminalCommand(
            #"~/bin/tool -w '%{http_code}' --filter "{a: .b} two words" {} \{name} '[x]' ~/notes "" {value}"#
        )
        XCTAssertEqual(command.program, "~/bin/tool")
        XCTAssertEqual(command.parameters.map(\.name), ["value"])
        XCTAssertEqual(
            try command.arguments(for: ["value": "~/x"], home: "/h"),
            ["-w", "%{http_code}", "--filter", "{a: .b} two words", "{}", "{name}", "[x]", "/h/notes", "", "~/x"]
        )
    }

    func testMistakesAreExplained() {
        for line in [
            "", "{program} x", "[x] y", "bash -c {script}", "/usr/bin/env python", "sudo ls",
            "tool [--a", "tool 'open", "tool {a} {a}", "tool {a:date}", "tool x{a...}", "tool [[--a]]", "tool []",
        ] {
            XCTAssertThrowsError(try TerminalCommand(line), line)
        }
    }
}

final class TerminalRunnerTests: XCTestCase {
    private let runner = TerminalRunner()

    private func run(
        _ program: String,
        _ arguments: [String] = [],
        directory: String? = nil,
        timeout: Int = 20
    ) async throws -> TerminalResult {
        try await runner.run(
            TerminalRequest(
                operation: .run,
                program: program,
                arguments: arguments,
                workingDirectory: directory,
                timeoutSeconds: timeout,
                inheritsPermissions: true
            )
        )
    }

    func testRunsWithoutAShell() async throws {
        let result = try await run("echo", ["$HOME *", ";ls"])
        XCTAssertEqual(result.output, "$HOME * ;ls\n")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertFalse(result.timedOut)
    }

    func testReportsFailureFolderAndEmptyInput() async throws {
        let failed = try await run("/bin/ls", ["/no/such/path"])
        XCTAssertNotEqual(failed.exitCode, 0)
        XCTAssertTrue(failed.errorOutput.contains("/no/such/path"))
        let folder = try await run("pwd", directory: "/usr")
        XCTAssertEqual(folder.output, "/usr\n")
        // Standard input is empty, so a program that reads it ends.
        let read = try await run("cat")
        XCTAssertEqual(read.exitCode, 0)
    }

    func testStopsAProgramThatRunsTooLong() async throws {
        let start = ContinuousClock.now
        let result = try await run("sleep", ["30"], timeout: 1)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
    }

    func testCutsLongOutput() async throws {
        let result = try await run("head", ["-c", "300000", "/dev/zero"])
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.output.utf8.count, TerminalLimits.output)
        XCTAssertEqual(result.exitCode, 0)
    }

    func testRefusesShellsEvenThroughALink() async throws {
        XCTAssertThrowsError(try runner.resolve("/bin/sh"))
        XCTAssertThrowsError(try runner.resolve("zsh"))
        XCTAssertThrowsError(try runner.resolve("relative/tool"))
        XCTAssertThrowsError(try runner.resolve("no-such-program-anywhere"))
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("harmless-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/bin/bash")
        defer { try? FileManager.default.removeItem(at: link) }
        XCTAssertThrowsError(try runner.resolve(link.path))
    }

    /// Without "Use iMCP's permissions", macOS must treat the program as its own responsible process.
    func testPermissionsAreOnlySharedWhenAsked() throws {
        typealias Responsible = @convention(c) (pid_t) -> pid_t
        let symbol = try XCTUnwrap(
            dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        )
        let responsible = unsafeBitCast(symbol, to: Responsible.self)
        for inherits in [false, true] {
            let child = try TerminalRunner.spawn(
                "/bin/sleep",
                arguments: ["5"],
                directory: "/",
                environment: [:],
                inheritsPermissions: inherits
            )
            let owner = responsible(child.processIdentifier)
            killpg(child.processIdentifier, SIGKILL)
            _ = TerminalRunner.collect(child, timeout: .seconds(5))
            if inherits {
                XCTAssertEqual(owner, responsible(getpid()))
            } else {
                XCTAssertEqual(owner, child.processIdentifier)
            }
        }
    }
}

final class TerminalServiceTests: XCTestCase {
    private actor Helper {
        private(set) var runs: [TerminalRequest] = []

        func answer(_ request: TerminalRequest) -> TerminalResponse {
            if request.operation == .resolve {
                let path = request.program.hasPrefix("/") ? request.program : "/opt/bin/\(request.program)"
                return TerminalResponse(path: path)
            }
            runs.append(request)
            return TerminalResponse(
                result: TerminalResult(
                    exitCode: 0,
                    output: "done",
                    errorOutput: "",
                    truncated: false,
                    timedOut: false
                )
            )
        }
    }

    private final class Confirmer: OutboundConfirming, @unchecked Sendable {
        var answer = OutboundConfirmationAnswer.declined
        private(set) var requests: [OutboundConfirmationRequest] = []

        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            requests.append(request)
            return answer
        }
    }

    private func makeService(
        _ definitions: [TerminalToolDefinition]
    ) throws -> (TerminalService, Helper, Confirmer, UserDefaults) {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "TerminalTests.\(UUID().uuidString)"))
        let store = TerminalToolStore(defaults: defaults)
        for definition in definitions { try store.save(definition) }
        let helper = Helper()
        let confirmer = Confirmer()
        let service = TerminalService(
            store: store,
            transport: { await helper.answer($0) },
            confirmer: confirmer,
            home: "/Users/someone"
        )
        return (service, helper, confirmer, defaults)
    }

    private let reader = TerminalToolDefinition(
        name: "read",
        summary: "Reads.",
        command: "cat {file}",
        isReadOnly: true
    )
    private let writer = TerminalToolDefinition(
        name: "write",
        summary: "Writes.",
        command: "touch {file}",
        workingDirectory: "~/work"
    )

    func testWriteToolsNeedAllowWrites() throws {
        let (service, _, _, defaults) = try makeService([reader, writer])
        XCTAssertEqual(service.listedTools(defaults: defaults).map(\.name), ["terminal_read"])
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        XCTAssertEqual(service.listedTools(defaults: defaults).map(\.name), ["terminal_read", "terminal_write"])
    }

    func testADeclinedRunNeverReachesTheHelper() async throws {
        let (service, helper, confirmer, _) = try makeService([writer])
        let tool = try XCTUnwrap(service.tools.first)
        do {
            _ = try await tool.callAsFunction(["file": "a\u{202E}b"])
            XCTFail("A declined run must fail.")
        } catch is OutboundConfirmationError {}
        let declined = await helper.runs
        XCTAssertTrue(declined.isEmpty)
        XCTAssertEqual(confirmer.requests.first?.body, "1. \"a\\u{202E}b\"")

        confirmer.answer = .approved
        let value = try await tool.callAsFunction(["file": "x"])
        XCTAssertEqual(value, ["output": "done"])
        let run = await helper.runs.first
        XCTAssertEqual(run?.program, "/opt/bin/touch")
        XCTAssertEqual(run?.arguments, ["x"])
        XCTAssertEqual(run?.workingDirectory, "/Users/someone/work")
        XCTAssertEqual(run?.inheritsPermissions, false)
    }

    func testTheSavedPathIsTheOneThatRuns() async throws {
        var pinned = reader
        pinned.programPath = "/bin/cat"
        let (service, helper, _, _) = try makeService([pinned])
        _ = try await XCTUnwrap(service.tools.first).callAsFunction(["file": "x"])
        let run = await helper.runs.first
        XCTAssertEqual(run?.program, "/bin/cat")
    }

    func testReadOnlyToolsDoNotAsk() async throws {
        let (service, helper, confirmer, _) = try makeService([reader])
        _ = try await XCTUnwrap(service.tools.first).callAsFunction(["file": "x"])
        XCTAssertTrue(confirmer.requests.isEmpty)
        let runs = await helper.runs
        XCTAssertEqual(runs.count, 1)
    }

    func testTheStoreKeepsNamesUniqueAndValid() throws {
        let (service, _, _, _) = try makeService([reader])
        var copy = writer
        copy.name = "read"
        XCTAssertThrowsError(try service.store.save(copy))
        copy.name = "Bad Name"
        XCTAssertThrowsError(try service.store.save(copy))
        service.store.remove(reader.id)
        XCTAssertTrue(service.tools.isEmpty)
    }

    func testFailuresCarryTheProgramsOutput() {
        let failed = TerminalResult(exitCode: 2, output: "half", errorOutput: "why", truncated: false, timedOut: false)
        XCTAssertThrowsError(try TerminalService.value(from: failed, timeoutSeconds: 5)) { error in
            XCTAssertTrue("\(error)".contains("exit status 2"))
            XCTAssertTrue("\(error)".contains("why"))
            XCTAssertTrue("\(error)".contains("half"))
        }
    }
}

final class TerminalCatalogTests: XCTestCase {
    private var templates: [(entry: TerminalCatalogEntry, template: TerminalCatalogEntry.Template)] {
        TerminalCatalog.entries.flatMap { entry in entry.templates.map { (entry, $0) } }
    }

    func testEveryShippedTemplateIsAValidTool() throws {
        XCTAssertEqual(Set(templates.map(\.template.name)).count, templates.count, "Tool names are unique.")
        XCTAssertEqual(Set(TerminalCatalog.entries.map(\.program)).count, TerminalCatalog.entries.count)
        for (entry, template) in templates {
            let definition = template.definition(programPath: entry.program)
            let command = try definition.validate(against: [])
            XCTAssertTrue(
                entry.program.hasSuffix(command.program) || entry.program == command.program,
                "\(template.name) runs \(command.program), not \(entry.program)"
            )
            if template.isReadOnly {
                XCTAssertFalse(command.acceptsOptions, "\(template.name) lets a client add options.")
                XCTAssertTrue(definition.isEffectivelyReadOnly(command))
            }
            // Every described parameter exists, so none is left over after a rename.
            let names = Set(command.parameters.map(\.name))
            XCTAssertTrue(
                Set(template.parameterDescriptions.keys).isSubset(of: names),
                "\(template.name) describes a parameter it doesn't have."
            )
            XCTAssertFalse(template.summary.contains("—"))
        }
    }

    func testXcodebuildUsesOnlyApplesCopyAndFfmpegUsesVideoToolbox() throws {
        let xcodebuild = try XCTUnwrap(TerminalCatalog.entries.first { $0.title == "xcodebuild" })
        XCTAssertEqual(xcodebuild.program, "/usr/bin/xcodebuild")
        XCTAssertEqual(Set(xcodebuild.templates.map(\.name)).count, 4)
        for template in xcodebuild.templates { XCTAssertTrue(template.command.hasPrefix("/usr/bin/xcodebuild ")) }
        let ffmpeg = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "ffmpeg" })
        let video = ffmpeg.templates.filter { $0.command.contains("-c:v") }
        XCTAssertEqual(video.count, 2)
        for template in video { XCTAssertTrue(template.command.contains("_videotoolbox"), template.name) }
    }

    func testDiscoveryOffersOnlyWhatIsInstalled() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, mode) in [("rg", 0o755), ("jq", 0o755), ("fd", 0o644), ("git", 0o755)] {
            let url = directory.appendingPathComponent(name)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        let root = directory.path
        let suggestions = await TerminalDiscovery.discover(
            locate: { program in
                let path = "\(root)/\((program as NSString).lastPathComponent)"
                return FileManager.default.isExecutableFile(atPath: path) ? path : nil
            },
            // A stand-in that only asks for developer tools fails to print a version.
            version: { path, _ in path.hasSuffix("/git") ? nil : "v1" }
        )
        // In the catalog's order: not-executable fd and the stand-in git are left out.
        XCTAssertEqual(suggestions.map(\.entry.title), ["ripgrep (rg)", "jq"])
        XCTAssertEqual(suggestions.map(\.version), ["v1", "v1"])
        XCTAssertEqual(suggestions.first?.path, "\(root)/rg")
    }

    func testAddedCommandsAreNotOfferedAgain() throws {
        let entry = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "rg" })
        let suggestion = TerminalSuggestion(entry: entry, path: "/opt/homebrew/bin/rg", version: nil)
        XCTAssertEqual(TerminalDiscovery.remainingTemplates(of: suggestion, given: []).count, entry.templates.count)
        let added = entry.templates[0].definition(programPath: suggestion.path)
        let renamed = TerminalToolDefinition(name: "mine", command: entry.templates[1].command)
        XCTAssertTrue(TerminalDiscovery.remainingTemplates(of: suggestion, given: [added, renamed]).isEmpty)
    }

    func testVersionLineTakesTheFirstLine() {
        XCTAssertEqual(
            TerminalDiscovery.versionLine(from: "\nffmpeg version 9.1 Copyright\nbuilt with\n"),
            "ffmpeg version 9.1 Copyright"
        )
        XCTAssertNil(TerminalDiscovery.versionLine(from: " \n"))
    }
}
