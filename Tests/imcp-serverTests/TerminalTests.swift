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
        XCTAssertEqual(service.listedTools(defaults: defaults).map(\.name), ["terminal_discover", "terminal_read"])
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        XCTAssertEqual(
            service.listedTools(defaults: defaults).map(\.name),
            ["terminal_discover", "terminal_add_tool", "terminal_read", "terminal_write"]
        )
        XCTAssertEqual(service.writeToolNames, ["terminal_add_tool", "terminal_write"])
    }

    func testADeclinedRunNeverReachesTheHelper() async throws {
        let (service, helper, confirmer, _) = try makeService([writer])
        let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_write" })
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
        _ = try await XCTUnwrap(service.tools.first { $0.name == "terminal_read" }).callAsFunction(["file": "x"])
        let run = await helper.runs.first
        XCTAssertEqual(run?.program, "/bin/cat")
    }

    func testReadOnlyToolsDoNotAsk() async throws {
        let (service, helper, confirmer, _) = try makeService([reader])
        _ = try await XCTUnwrap(service.tools.first { $0.name == "terminal_read" }).callAsFunction(["file": "x"])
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
        XCTAssertEqual(service.tools.map(\.name), ["terminal_discover", "terminal_add_tool"])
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

final class TerminalDiscoverToolTests: XCTestCase {
    /// A Mac with some programs installed, answering as iMCP Helper does.
    private actor Mac {
        var installed: [String: String]
        var unreachable = false
        private(set) var resolves = 0

        init(_ installed: [String: String]) { self.installed = installed }

        func setUnreachable() { unreachable = true }
        func install(_ program: String, at path: String) { installed[program] = path }
        func setListed(_ programs: [TerminalListedProgram]) { listed = programs }
        private var listed: [TerminalListedProgram] = []

        func answer(_ request: TerminalRequest) throws -> TerminalResponse {
            if unreachable { throw TerminalError("The connection failed.") }
            if request.operation == .list { return TerminalResponse(programs: listed) }
            if request.operation == .resolve {
                resolves += 1
                let path = request.program.hasPrefix("/") ? request.program : installed[request.program]
                if let path, request.program.hasPrefix("/") ? installed.values.contains(path) : true {
                    return TerminalResponse(path: path)
                }
                return TerminalResponse(error: "iMCP Helper found no program named \(request.program).")
            }
            return TerminalResponse(
                result: TerminalResult(
                    exitCode: 0,
                    output: "\(request.program) 1.0\nmore",
                    errorOutput: "",
                    truncated: false,
                    timedOut: false
                )
            )
        }
    }

    private final class Confirmer: OutboundConfirming, @unchecked Sendable {
        var answer = OutboundConfirmationAnswer.approved
        private(set) var requests: [OutboundConfirmationRequest] = []

        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            requests.append(request)
            return answer
        }
    }

    private func makeService(
        mac: Mac,
        saved: [TerminalToolDefinition] = [],
        confirmer: Confirmer = Confirmer()
    ) throws -> TerminalService {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "TerminalDiscoverTests.\(UUID().uuidString)"))
        let store = TerminalToolStore(defaults: defaults)
        for definition in saved { try store.save(definition) }
        return TerminalService(
            store: store,
            transport: { try await mac.answer($0) },
            confirmer: confirmer,
            home: "/Users/someone"
        )
    }

    private func call(_ service: TerminalService, _ name: String, _ values: [String: Value] = [:]) async throws
        -> [String: Value]
    {
        let tool = try XCTUnwrap(service.tools.first { $0.name == name })
        let value = try await tool.callAsFunction(values)
        return try XCTUnwrap(value.objectValue)
    }

    private func program(_ result: [String: Value], _ name: String) -> [String: Value]? {
        result["found"]?.arrayValue?.compactMap(\.objectValue).first { $0["program"]?.stringValue == name }
    }

    private func command(_ program: [String: Value]?, _ name: String) -> [String: Value]? {
        program?["commands"]?.arrayValue?.compactMap(\.objectValue).first { $0["catalog_name"]?.stringValue == name }
    }

    // MARK: - terminal_discover

    func testDiscoverListsFoundProgramsAndMarksAddedCommands() async throws {
        let mac = Mac(["rg": "/opt/homebrew/bin/rg", "ffmpeg": "/opt/homebrew/bin/ffmpeg"])
        let rg = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "rg" })
        let added = rg.templates[0].definition(programPath: "/opt/homebrew/bin/rg")
        let service = try makeService(mac: mac, saved: [added])

        let result = try await call(service, "terminal_discover")
        XCTAssertEqual(result["found"]?.arrayValue?.count, 2)
        XCTAssertEqual(result["from_last_scan"], false)
        let found = try XCTUnwrap(program(result, "rg"))
        XCTAssertEqual(found["path"], "/opt/homebrew/bin/rg")
        XCTAssertEqual(found["version"], "/opt/homebrew/bin/rg 1.0")
        XCTAssertEqual(command(found, added.name)?["already_added"], true)
        XCTAssertEqual(command(found, rg.templates[1].name)?["already_added"], false)
        XCTAssertEqual(command(found, added.name)?["command"]?.stringValue, added.command)
        XCTAssertEqual(command(found, added.name)?["read_only"]?.boolValue, rg.templates[0].isReadOnly)
        XCTAssertNotNil(command(found, added.name)?["description"]?.stringValue)
        XCTAssertNil(program(result, "jq"))
        XCTAssertTrue(result["not_found"]?.arrayValue?.contains("jq") ?? false)
    }

    func testDiscoverReusesTheLastScanUnlessToldToRefresh() async throws {
        let mac = Mac(["rg": "/opt/homebrew/bin/rg"])
        let service = try makeService(mac: mac)
        _ = try await call(service, "terminal_discover")
        let first = await mac.resolves
        XCTAssertEqual(first, TerminalCatalog.entries.count)

        let again = try await call(service, "terminal_discover")
        XCTAssertEqual(again["from_last_scan"], true)
        let second = await mac.resolves
        XCTAssertEqual(second, first)

        let refreshed = try await call(service, "terminal_discover", ["refresh": true])
        XCTAssertEqual(refreshed["from_last_scan"], false)
        let third = await mac.resolves
        XCTAssertEqual(third, first * 2)

        do {
            _ = try await call(service, "terminal_discover", ["refresh": "yes"])
            XCTFail("A refresh that isn't true or false must fail.")
        } catch let error as TerminalError {
            XCTAssertEqual(error.message, "refresh must be true or false.")
        }
    }

    func testOnlyAProgramThatAppearsAfterTheFirstScanIsNew() async throws {
        let mac = Mac(["rg": "/opt/homebrew/bin/rg"])
        let service = try makeService(mac: mac)
        let first = try await call(service, "terminal_discover")
        XCTAssertEqual(program(first, "rg")?["is_new"], false, "The first scan has nothing to compare with.")

        await mac.install("jq", at: "/opt/homebrew/bin/jq")
        let second = try await call(service, "terminal_discover", ["refresh": true])
        XCTAssertEqual(program(second, "jq")?["is_new"], true)
        XCTAssertEqual(program(second, "rg")?["is_new"], false)

        let third = try await call(service, "terminal_discover", ["refresh": true])
        XCTAssertEqual(program(third, "jq")?["is_new"], false)
    }

    func testAnUnreachableHelperIsAnErrorNotAnEmptyList() async throws {
        let mac = Mac([:])
        await mac.setUnreachable()
        let service = try makeService(mac: mac)
        do {
            _ = try await call(service, "terminal_discover")
            XCTFail("Discovery must say that the helper can't be reached.")
        } catch let error as TerminalError {
            XCTAssertTrue(error.message.contains("couldn't reach iMCP Helper"), error.message)
        }
        let none = Mac([:])
        let empty = try await call(try makeService(mac: none), "terminal_discover")
        XCTAssertEqual(empty["found"]?.arrayValue?.count, 0)
    }

    // MARK: - terminal_add_tool arguments

    func testAddArgumentsNeedACatalogNameOrAWholeCommand() throws {
        let catalog = try TerminalAddRequest([
            "catalog_name": "rg_search", "timeout_seconds": 30, "ask_each_run": false,
        ])
        XCTAssertEqual(catalog.catalogName, "rg_search")
        XCTAssertEqual(catalog.timeoutSeconds, 30)
        XCTAssertEqual(catalog.confirmsEachRun, false)
        XCTAssertNil(catalog.isReadOnly)

        let custom = try TerminalAddRequest([
            "name": "t", "description": "d", "command": "ls {folder}", "read_only": true,
            "use_imcp_permissions": true, "working_folder": "~/work",
        ])
        XCTAssertEqual(custom.command, "ls {folder}")
        XCTAssertEqual(custom.isReadOnly, true)
        XCTAssertEqual(custom.inheritsPermissions, true)
        XCTAssertEqual(custom.workingDirectory, "~/work")

        XCTAssertThrowsError(try TerminalAddRequest([:]))
        XCTAssertThrowsError(try TerminalAddRequest(["name": "t", "command": "ls"]), "A description is needed.")
        XCTAssertThrowsError(try TerminalAddRequest(["catalog_name": "a", "command": "ls"]))
        XCTAssertThrowsError(try TerminalAddRequest(["catalog_name": "a", "read_only": "yes"]))
        XCTAssertThrowsError(try TerminalAddRequest(["catalog_name": 3]))
        XCTAssertThrowsError(try TerminalAddRequest(["catalog_name": "a", "timeout_seconds": 0]))
        XCTAssertThrowsError(try TerminalAddRequest(["catalog_name": "a", "timeout_seconds": 601]))
        XCTAssertThrowsError(try TerminalAddRequest(["catalog_name": "a", "timeout_seconds": "30"]))
    }

    // MARK: - terminal_add_tool

    func testAddingACatalogCommandNeedsApprovalAndSavesItWithTheFoundPath() async throws {
        let mac = Mac(["rg": "/opt/homebrew/bin/rg"])
        let confirmer = Confirmer()
        let service = try makeService(mac: mac, confirmer: confirmer)
        let changes = OSAllocatedCounter()
        service.onToolsChanged = { changes.increment() }
        let rg = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "rg" })
        let template = try XCTUnwrap(rg.templates.first { !$0.isReadOnly } ?? rg.templates.first)

        confirmer.answer = .declined
        do {
            _ = try await call(service, "terminal_add_tool", ["catalog_name": .string(template.name)])
            XCTFail("A declined add must fail.")
        } catch is OutboundConfirmationError {}
        XCTAssertTrue(service.store.definitions.isEmpty)
        XCTAssertEqual(changes.value, 0)

        confirmer.answer = .approved
        let result = try await call(
            service,
            "terminal_add_tool",
            ["catalog_name": .string(template.name), "timeout_seconds": 20]
        )
        XCTAssertEqual(result["added"]?.stringValue, "terminal_\(template.name)")
        let saved = try XCTUnwrap(service.store.definitions.first)
        XCTAssertEqual(saved.programPath, "/opt/homebrew/bin/rg")
        XCTAssertEqual(saved.command, template.command)
        XCTAssertEqual(saved.timeoutSeconds, 20)
        XCTAssertEqual(saved.isReadOnly, template.isReadOnly)
        XCTAssertEqual(changes.value, 1)
        let shown = try XCTUnwrap(confirmer.requests.last)
        XCTAssertEqual(shown.action, "Add Terminal Tool")
        XCTAssertTrue(shown.details.contains { $0.label == "Command" && $0.value == template.command })

        // The same name is refused before anyone is asked.
        let asked = confirmer.requests.count
        do {
            _ = try await call(service, "terminal_add_tool", ["catalog_name": .string(template.name)])
            XCTFail("A name that exists must be refused.")
        } catch let error as TerminalError {
            XCTAssertEqual(error.message, "Another tool is named \(template.name).")
        }
        XCTAssertEqual(confirmer.requests.count, asked)
    }

    func testAddingACustomCommandChecksTheNameTheCommandAndTheProgram() async throws {
        let mac = Mac(["ls": "/bin/ls"])
        let confirmer = Confirmer()
        let service = try makeService(mac: mac, confirmer: confirmer)
        let base: [String: Value] = ["name": "list", "description": "Lists a folder.", "command": "ls {folder}"]

        let result = try await call(service, "terminal_add_tool", base.merging(["read_only": true]) { $1 })
        XCTAssertEqual(result["read_only"], true)
        XCTAssertEqual(result["asks_before_each_run"], false)
        XCTAssertEqual(service.store.definitions.first?.programPath, "/bin/ls")

        let failures: [(String, [String: Value])] = [
            ("duplicate", base),
            ("reserved", base.merging(["name": "discover"]) { $1 }),
            ("bad name", base.merging(["name": "Bad Name"]) { $1 }),
            ("bad command", base.merging(["name": "other", "command": "ls \"unclosed"]) { $1 }),
            ("missing program", base.merging(["name": "other", "command": "nothing {x}"]) { $1 }),
            ("relative folder", base.merging(["name": "other", "working_folder": "work"]) { $1 }),
            ("blank description", base.merging(["name": "other", "description": "  "]) { $1 }),
        ]
        let asked = confirmer.requests.count
        for (label, values) in failures {
            do {
                _ = try await call(service, "terminal_add_tool", values)
                XCTFail("\(label) must be refused.")
            } catch is TerminalError {}
        }
        XCTAssertEqual(confirmer.requests.count, asked, "Nobody is asked about a tool that can't be saved.")
        XCTAssertEqual(service.store.definitions.count, 1)
    }

    func testACatalogCommandThatChangesThingsCannotBeMarkedReadOnlyOrBeMissing() async throws {
        let mac = Mac(["ffmpeg": "/opt/homebrew/bin/ffmpeg"])
        let service = try makeService(mac: mac)
        let writer = try XCTUnwrap(TerminalCatalog.entries.lazy.flatMap(\.templates).first { !$0.isReadOnly })
        do {
            _ = try await call(
                service,
                "terminal_add_tool",
                ["catalog_name": .string(writer.name), "read_only": true]
            )
            XCTFail("A catalog command can't claim to be read-only when it isn't.")
        } catch let error as TerminalError {
            XCTAssertTrue(error.message.contains("read-only"), error.message)
        }
        let xcodebuild = try XCTUnwrap(TerminalCatalog.entries.first { $0.title == "xcodebuild" })
        do {
            _ = try await call(
                service,
                "terminal_add_tool",
                ["catalog_name": .string(xcodebuild.templates[0].name)]
            )
            XCTFail("A program that isn't installed can't be added.")
        } catch let error as TerminalError {
            XCTAssertTrue(error.message.contains("isn't installed"), error.message)
        }
        do {
            _ = try await call(service, "terminal_add_tool", ["catalog_name": "nope"])
            XCTFail("An unknown catalog name must fail.")
        } catch let error as TerminalError {
            XCTAssertTrue(error.message.contains("terminal_discover"), error.message)
        }
        XCTAssertTrue(service.store.definitions.isEmpty)
    }

    // MARK: - Other command-line tools

    func testListingKeepsOnlyRunnableProgramsOnceEach() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("list-\(UUID().uuidString)")
        let first = root.appendingPathComponent("a"), second = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(
            at: first.appendingPathComponent("folder"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String, in folder: URL, data: Data, mode: Int = 0o755) throws {
            let url = folder.appendingPathComponent(name)
            try data.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        let machO = try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/sips"))
        try make("tool-a", in: first, data: machO)
        try make("tool-b", in: first, data: Data("#!/bin/sh\necho hi\n".utf8))
        try make("notes", in: first, data: Data("plain text".utf8))
        try make("locked", in: first, data: machO, mode: 0o644)
        try make(".hidden", in: first, data: machO)
        try make("tool-a", in: second, data: Data("#!/bin/sh\n".utf8))
        try make("tool-c", in: second, data: machO)
        try FileManager.default.createSymbolicLink(
            atPath: first.appendingPathComponent("zz-alias").path,
            withDestinationPath: first.appendingPathComponent("tool-a").path
        )
        try FileManager.default.createSymbolicLink(
            atPath: first.appendingPathComponent("zz-shell").path,
            withDestinationPath: "/bin/sh"
        )

        let listed = TerminalRunner().listPrograms(in: [first.path, second.path])
        XCTAssertEqual(listed.map(\.name), ["tool-a", "tool-b", "tool-c"])
        XCTAssertEqual(listed.map(\.isScript), [false, true, false])
        XCTAssertEqual(listed.first?.path, first.appendingPathComponent("tool-a").path)
    }

    func testTheHelperListsTheToolFoldersButNotUsrBin() {
        let folders = TerminalRunner(home: "/Users/someone").listingFolders
        for folder in ["/opt/homebrew/bin", "/usr/local/bin", "/Users/someone/.local/bin"] {
            XCTAssertTrue(folders.contains(folder), folder)
        }
        XCTAssertFalse(folders.contains("/usr/bin"))
        XCTAssertFalse(folders.contains("/bin"))
    }

    func testOnlySafeProgramsAreAskedForAVersion() {
        XCTAssertTrue(TerminalDiscovery.mayProbeVersion(name: "tokei", isScript: false))
        XCTAssertFalse(TerminalDiscovery.mayProbeVersion(name: "tokei", isScript: true), "A script can do anything.")
        for name in ["vim", "tmux", "cloudflared", "sshd", "my-server", "pcc-proxy", "yes", ".hidden"] {
            XCTAssertFalse(TerminalDiscovery.mayProbeVersion(name: name, isScript: false), name)
        }
    }

    func testOtherToolsSkipCatalogProgramsAndProbeWithinTheLimit() async throws {
        let rg = TerminalListedProgram(name: "rg", path: "/opt/homebrew/bin/rg", isScript: false)
        var listed = [rg, TerminalListedProgram(name: "launcher.sh", path: "/x/launcher.sh", isScript: true)]
        listed += (0 ..< 20).map { TerminalListedProgram(name: "tool\($0)", path: "/x/tool\($0)", isScript: false) }
        listed.append(TerminalListedProgram(name: "vim", path: "/x/vim", isScript: false))
        let entry = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "rg" })
        let found = [TerminalSuggestion(entry: entry, path: rg.path, version: nil)]
        let running = OSAllocatedCounter(), peak = OSAllocatedCounter(), probed = OSAllocatedCounter()
        let others = await TerminalDiscovery.others(from: listed, excluding: found) { path, arguments in
            XCTAssertEqual(arguments, ["--version"])
            probed.increment()
            running.increment()
            peak.raise(to: running.value)
            try? await Task.sleep(for: .milliseconds(20))
            running.decrement()
            return "v \(path)"
        }
        XCTAssertEqual(others.count, 22, "rg is a catalog tool, so it isn't listed again.")
        XCTAssertEqual(others.first { $0.name == "launcher.sh" }?.version, nil)
        XCTAssertEqual(others.first { $0.name == "vim" }?.version, nil)
        XCTAssertEqual(others.first { $0.name == "tool3" }?.version, "v /x/tool3")
        XCTAssertEqual(probed.value, 20, "Not the script and not vim.")
        XCTAssertLessThanOrEqual(peak.value, TerminalDiscovery.probeConcurrency)
    }

    func testAnOtherToolGetsAGenericAskingCommandOnlyIfItsPathIsPlain() throws {
        let tool = TerminalOtherTool(name: "Tokei.v2", path: "/opt/homebrew/bin/tokei", isScript: false, version: nil)
        let template = try XCTUnwrap(tool.template)
        XCTAssertEqual(template.name, "tokei_v2")
        XCTAssertEqual(template.command, "/opt/homebrew/bin/tokei {args...}")
        XCTAssertFalse(template.isReadOnly)
        let definition = template.definition(programPath: tool.path)
        XCTAssertTrue(definition.confirmsEachRun)
        XCTAssertNoThrow(try definition.validate(against: []))
        XCTAssertNil(TerminalOtherTool(name: "a", path: "/Users/x y/bin/a", isScript: false, version: nil).template)
        XCTAssertNil(TerminalOtherTool(name: "add_tool", path: "/x/add_tool", isScript: false, version: nil).template)
        XCTAssertTrue(TerminalDiscovery.isAdded(tool, given: [definition]))
        XCTAssertFalse(TerminalDiscovery.isAdded(tool, given: []))
    }

    func testDiscoverReturnsCatalogToolsFirstAndOtherToolsAfter() async throws {
        let mac = Mac(["rg": "/opt/homebrew/bin/rg"])
        await mac.setListed([
            TerminalListedProgram(name: "rg", path: "/opt/homebrew/bin/rg", isScript: false),
            TerminalListedProgram(name: "tokei", path: "/opt/homebrew/bin/tokei", isScript: false),
            TerminalListedProgram(name: "mine", path: "/Users/someone/.local/bin/mine", isScript: true),
        ])
        let added = TerminalToolDefinition(
            name: "mine",
            summary: "x",
            command: "/Users/someone/.local/bin/mine {args...}",
            programPath: "/Users/someone/.local/bin/mine"
        )
        let service = try makeService(mac: mac, saved: [added])
        let first = try await call(service, "terminal_discover")
        XCTAssertEqual(first["found"]?.arrayValue?.count, 1)
        let others = try XCTUnwrap(first["other_tools"]?.arrayValue?.compactMap(\.objectValue))
        XCTAssertEqual(others.compactMap { $0["name"]?.stringValue }, ["tokei", "mine"])
        let tokei = others[0]
        XCTAssertEqual(tokei["version"], "/opt/homebrew/bin/tokei 1.0")
        XCTAssertEqual(tokei["command"], "/opt/homebrew/bin/tokei {args...}")
        XCTAssertEqual(tokei["suggested_name"], "tokei")
        XCTAssertEqual(tokei["already_added"], false)
        XCTAssertEqual(tokei["is_new"], false, "The first scan has nothing to compare with.")
        XCTAssertEqual(others[1]["already_added"], true)
        XCTAssertNil(others[1]["version"], "A script isn't run.")

        await mac.setListed([
            TerminalListedProgram(name: "tokei", path: "/opt/homebrew/bin/tokei", isScript: false),
            TerminalListedProgram(name: "newbie", path: "/opt/homebrew/bin/newbie", isScript: false),
        ])
        let second = try await call(service, "terminal_discover", ["refresh": true])
        let names = Dictionary(
            uniqueKeysWithValues: try XCTUnwrap(second["other_tools"]?.arrayValue?.compactMap(\.objectValue))
                .map { ($0["name"]?.stringValue ?? "", $0["is_new"]) }
        )
        XCTAssertEqual(names["newbie"], true)
        XCTAssertEqual(names["tokei"], false)

        // The suggestion adds with the same tool: name and command from the list, approved by the person.
        await mac.install("tokei", at: "/opt/homebrew/bin/tokei")
        let result = try await call(
            service,
            "terminal_add_tool",
            ["name": "tokei", "description": "Counts lines of code.", "command": "/opt/homebrew/bin/tokei {args...}"]
        )
        XCTAssertEqual(result["asks_before_each_run"], true)
        XCTAssertEqual(service.store.definitions.last?.programPath, "/opt/homebrew/bin/tokei")
    }

    // MARK: - On this Mac

    func testTheHelperSearchesTheUsualFolders() {
        let paths = TerminalRunner(home: "/Users/someone").searchPath
        for folder in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/Users/someone/.local/bin"] {
            XCTAssertTrue(paths.contains(folder), folder)
        }
    }

    func testDiscoveryWorksEndToEndWithTheRealRunner() async throws {
        let runner = TerminalRunner()
        let service = try makeService(mac: Mac([:]))
        let live = TerminalService(
            store: service.store,
            // Listing is left out: it would run `--version` on whatever is installed on the machine that tests.
            transport: { $0.operation == .list ? TerminalResponse(programs: []) : await runner.perform($0) },
            confirmer: Confirmer(),
            home: NSHomeDirectory()
        )
        let result = try await call(live, "terminal_discover")
        // Apple's own tools are on every Mac.
        let sips = try XCTUnwrap(program(result, "/usr/bin/sips"))
        XCTAssertEqual(sips["path"], "/usr/bin/sips")
        XCTAssertNotNil(command(sips, "sips_image_info"))
    }
}
