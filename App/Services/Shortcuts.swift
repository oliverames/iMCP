import Foundation
import JSONSchema
import OSLog

private let log = Logger.service("shortcuts")

final class ShortcutsService: Service {
    static let shared = ShortcutsService()

    private let shortcutsPath = "/usr/bin/shortcuts"
    private let executionTimeout: Duration = .seconds(300)
    /// Asks the person before each run, since a shortcut can do anything that Shortcuts can.
    private let confirmer: any OutboundConfirming

    init(confirmer: any OutboundConfirming = MacOutboundConfirmer()) {
        self.confirmer = confirmer
    }

    var tools: [Tool] {
        Tool(
            name: "shortcuts_list",
            description:
                "List the shortcuts on this Mac, or only those in one folder. Use shortcuts_folders to find folder names",
            inputSchema: .object(
                properties: [
                    "folder": .string(
                        description:
                            "Optional folder name or identifier. Use \"none\" for shortcuts that are not in a folder"
                    )
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Shortcuts",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.listShortcuts(folder: arguments["folder"]?.stringValue)
        }

        Tool(
            name: "shortcuts_folders",
            description: "List the folders in the Shortcuts app, with their identifiers",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Shortcut Folders",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            try await self.listFolders()
        }

        Tool(
            name: "shortcuts_view",
            description: "Open a shortcut in the Shortcuts editor and bring Shortcuts to the front",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "The name of the shortcut to open")
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "View Shortcut",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard let name = arguments["name"]?.stringValue, !name.isEmpty else {
                throw ShortcutsCreateError.invalid("name is required")
            }
            return try await self.viewShortcut(name: name)
        }

        Tool(
            name: ShortcutsCreate.toolName,
            description: Self.createDescription,
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description:
                            "The new shortcut's name, up to \(ShortcutsCreate.maximumNameLength) characters"
                    ),
                    "color": .string(
                        description:
                            "Optional icon color: \(ShortcutsCreate.colors.keys.sorted().joined(separator: ", "))"
                    ),
                    "glyph": .integer(
                        description: "Optional icon glyph number, from 0 to 65535. Leave it out for the default icon",
                        minimum: 0,
                        maximum: 65_535
                    ),
                    "actions": .array(
                        description: "The shortcut's steps, in order",
                        items: .object(
                            properties: [
                                "identifier": .string(
                                    description: "The action identifier, such as is.workflow.actions.gettext"
                                ),
                                "parameters": .object(
                                    description:
                                        "Optional action parameters, such as {\"WFTextActionText\": \"Hello\"}",
                                    additionalProperties: true
                                ),
                            ],
                            required: ["identifier"],
                            additionalProperties: false
                        ),
                        minItems: 1,
                        maxItems: ShortcutsCreate.maximumActions
                    ),
                ],
                required: ["name", "actions"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Shortcut",
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments in
            guard let name = arguments["name"]?.stringValue else {
                throw ShortcutsCreateError.invalid("name is required")
            }
            return try await self.createShortcut(
                name: try ShortcutsCreate.validatedName(name),
                actions: try ShortcutsCreate.validatedActions(from: arguments["actions"]),
                color: try ShortcutsCreate.validatedColor(arguments["color"]?.stringValue),
                glyph: try ShortcutsCreate.validatedGlyph(arguments["glyph"]?.intValue)
            )
        }

        Tool(
            name: "shortcuts_run",
            description: "Run a shortcut by name, optionally with text input",
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description: "The name of the shortcut to run"
                    ),
                    "input": .string(
                        description: "Optional text input to pass to the shortcut"
                    ),
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Run Shortcut",
                destructiveHint: true,
                openWorldHint: true
            )
        ) { arguments in
            guard case let .string(name) = arguments["name"] else {
                throw NSError(
                    domain: "ShortcutsError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Shortcut name is required"]
                )
            }

            let input = arguments["input"]?.stringValue

            return try await self.confirmer.approve(
                Self.runConfirmation(name: name, input: input, clientName: ToolCallContext.clientName)
            ) {
                try await self.runShortcut(name: name, input: input)
            }
        }
    }

    /// The window that names the shortcut and the start of its input.
    static func runConfirmation(name: String, input: String?, clientName: String?) -> OutboundConfirmationRequest {
        var details: [OutboundConfirmationRequest.Detail] = [.init(label: "Shortcut", value: name)]
        if let input, !input.isEmpty {
            details.append(.init(label: "Input", value: input, maxLength: 300))
        }
        return OutboundConfirmationRequest(action: "Run Shortcut", clientName: clientName, details: details)
    }

    // MARK: - Private Implementation

    private func runProcess(
        _ process: Process,
        outputPipe: Pipe? = nil,
        errorPipe: Pipe? = nil,
        timeout: Duration? = nil,
        timeoutError: (@Sendable () -> Error)? = nil
    ) async throws -> (status: Int32, stdout: Data, stderr: Data) {
        final class PipeBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            private let limit: Int
            init(limit: Int = 8 * 1024 * 1024) { self.limit = limit }
            func append(_ chunk: Data) {
                lock.withLock {
                    guard data.count < limit else { return }
                    let remaining = limit - data.count
                    data.append(chunk.prefix(remaining))
                }
            }
            func snapshot() -> Data { lock.withLock { data } }
        }

        let stdoutBuffer = PipeBuffer()
        let stderrBuffer = PipeBuffer()

        final class PipeEOFTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var remaining: Int
            private var waiters: [CheckedContinuation<Void, Never>] = []
            init(count: Int) { self.remaining = count }
            func markEOF() {
                let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
                    guard remaining > 0 else { return [] }
                    remaining -= 1
                    guard remaining == 0 else { return [] }
                    let current = waiters
                    waiters.removeAll()
                    return current
                }
                for waiter in toResume { waiter.resume() }
            }
            func finishAll() {
                let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
                    remaining = 0
                    let current = waiters
                    waiters.removeAll()
                    return current
                }
                for waiter in toResume { waiter.resume() }
            }
            func waitUntilDone() async {
                await withCheckedContinuation { continuation in
                    let done = lock.withLock { () -> Bool in
                        if remaining == 0 { return true }
                        waiters.append(continuation)
                        return false
                    }
                    if done { continuation.resume() }
                }
            }
        }

        let pipeCount = (outputPipe != nil ? 1 : 0) + (errorPipe != nil ? 1 : 0)
        let eofTracker = PipeEOFTracker(count: pipeCount)

        if let outputPipe {
            process.standardOutput = outputPipe
            outputPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    eofTracker.markEOF()
                } else {
                    stdoutBuffer.append(chunk)
                }
            }
        }
        if let errorPipe {
            process.standardError = errorPipe
            errorPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    eofTracker.markEOF()
                } else {
                    stderrBuffer.append(chunk)
                }
            }
        }

        let terminateWithEscalation: @Sendable () -> Void = {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if process.isRunning, pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }

        final class StartGate: @unchecked Sendable {
            private let lock = NSLock()
            private var started = false
            private var cancelled = false

            func tryStart() -> Bool {
                lock.withLock {
                    guard !cancelled else { return false }
                    started = true
                    return true
                }
            }

            func markCancelled() -> Bool {
                lock.withLock {
                    cancelled = true
                    return started
                }
            }

            func isCancelled() -> Bool {
                lock.withLock { cancelled }
            }
        }
        let startGate = StartGate()

        let waitForExit: @Sendable () async throws -> Int32 = {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    process.terminationHandler = { proc in
                        continuation.resume(returning: proc.terminationStatus)
                    }
                    guard startGate.tryStart() else {
                        outputPipe?.fileHandleForReading.readabilityHandler = nil
                        errorPipe?.fileHandleForReading.readabilityHandler = nil
                        eofTracker.finishAll()
                        process.terminationHandler = nil
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try process.run()
                        if startGate.isCancelled() {
                            terminateWithEscalation()
                        }
                    } catch {
                        outputPipe?.fileHandleForReading.readabilityHandler = nil
                        errorPipe?.fileHandleForReading.readabilityHandler = nil
                        eofTracker.finishAll()
                        process.terminationHandler = nil
                        continuation.resume(throwing: error)
                    }
                }
            } onCancel: {
                if startGate.markCancelled() {
                    terminateWithEscalation()
                }
            }
        }

        let status: Int32
        do {
            if let timeout {
                status = try await withThrowingTaskGroup(of: Int32.self) { group in
                    group.addTask { try await waitForExit() }
                    group.addTask {
                        try await Task.sleep(for: timeout)
                        terminateWithEscalation()
                        throw timeoutError?() ?? CancellationError()
                    }
                    guard let first = try await group.next() else {
                        throw CancellationError()
                    }
                    group.cancelAll()
                    return first
                }
            } else {
                status = try await waitForExit()
            }
        } catch {
            outputPipe?.fileHandleForReading.readabilityHandler = nil
            errorPipe?.fileHandleForReading.readabilityHandler = nil
            eofTracker.finishAll()
            throw error
        }

        // Wait briefly for readabilityHandler callbacks to flush final buffered bytes through
        // PipeBuffer's cap without mixing readToEnd() or blocking on inherited child FDs.
        if pipeCount > 0 {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await eofTracker.waitUntilDone() }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(250))
                    eofTracker.finishAll()
                }
                _ = await group.next()
                group.cancelAll()
            }
            outputPipe?.fileHandleForReading.readabilityHandler = nil
            errorPipe?.fileHandleForReading.readabilityHandler = nil
        }
        return (status, stdoutBuffer.snapshot(), stderrBuffer.snapshot())
    }

    private static let createDescription =
        "Start creating a shortcut. iMCP+ builds it, signs it, and opens it in Shortcuts, which shows its Add Shortcut sheet. The shortcut is not added until the person clicks Add Shortcut there, so tell them to confirm it. Each action is an identifier plus parameters in Shortcuts' file format, which Apple doesn't document, so keep a first shortcut simple and open it with shortcuts_view to check it. Common identifiers and parameters: is.workflow.actions.gettext (WFTextActionText), is.workflow.actions.showresult (Text), is.workflow.actions.alert (WFAlertActionTitle, WFAlertActionMessage), is.workflow.actions.notification (WFNotificationActionTitle, WFNotificationActionBody), is.workflow.actions.url (WFURLActionURL), is.workflow.actions.openurl, is.workflow.actions.openapp (WFAppIdentifier), is.workflow.actions.speaktext (WFText), is.workflow.actions.wait (WFDelayTime), is.workflow.actions.ask (WFAskActionPrompt), is.workflow.actions.getclipboard, is.workflow.actions.setclipboard, is.workflow.actions.comment (WFCommentActionText). Each action receives the previous action's output."

    private func runCLI(_ arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shortcutsPath)
        process.arguments = arguments

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        defer {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            outputPipe.fileHandleForReading.closeFile()
            errorPipe.fileHandleForReading.closeFile()
        }

        let result: (status: Int32, stdout: Data, stderr: Data)
        do {
            result = try await runProcess(process, outputPipe: outputPipe, errorPipe: errorPipe, timeout: .seconds(30))
        } catch {
            log.error("Failed to run shortcuts command: \(error.localizedDescription, privacy: .private)")
            throw NSError(
                domain: "ShortcutsError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed to run shortcuts command: \(error.localizedDescription)"
                ]
            )
        }

        guard result.status == 0 else {
            let errorMessage = String(data: result.stderr, encoding: .utf8) ?? "Unknown error"
            log.error(
                "shortcuts \(arguments[0]) failed with status \(result.status): \(errorMessage, privacy: .private)"
            )
            throw NSError(
                domain: "ShortcutsError",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "shortcuts \(arguments[0]) failed: \(errorMessage)"]
            )
        }

        return String(data: result.stdout, encoding: .utf8) ?? ""
    }

    private func listShortcuts(folder: String?) async throws -> Value {
        var arguments = ["list"]
        if let folder, !folder.isEmpty { arguments += ["--folder-name", folder] }
        let output = try await runCLI(arguments)

        let shortcuts =
            output
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        log.info("Found \(shortcuts.count) shortcuts")

        return .array(shortcuts.map { .string($0) })
    }

    private func listFolders() async throws -> Value {
        let output = try await runCLI(["list", "--folders", "--show-identifiers"])
        return .array(
            ShortcutsListParsing.entries(from: output).map { entry in
                var object: [String: Value] = ["name": .string(entry.name)]
                if let identifier = entry.identifier { object["identifier"] = .string(identifier) }
                return .object(object)
            }
        )
    }

    private func validateShortcutName(_ name: String) throws {
        guard !name.isEmpty, !name.hasPrefix("-") else {
            throw NSError(
                domain: "ShortcutsError",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Shortcut name must not be empty or start with '-'."]
            )
        }
    }

    private func viewShortcut(name: String) async throws -> Value {
        try validateShortcutName(name)
        _ = try await runCLI(["view", name])
        return .object(["opened": .bool(true), "shortcut": .string(name)])
    }

    private func createShortcut(
        name: String,
        actions: [ShortcutAction],
        color: Int64?,
        glyph: Int?
    ) async throws -> Value {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "iMCP-shortcuts",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let importer = ShortcutsImporter(steps: SystemShortcutsImportSteps(), directory: directory)
        return try await importer.importShortcut(name: name, actions: actions, color: color, glyph: glyph)
    }

    private func runShortcut(name: String, input: String?) async throws -> Value {
        try validateShortcutName(name)
        log.info("Running shortcut: \(name, privacy: .private)")

        let tempDir = FileManager.default.temporaryDirectory
        let outputFileURL = tempDir.appendingPathComponent("shortcut_output_\(UUID().uuidString).txt")

        var arguments = ["run", name, "--output-path", outputFileURL.path]
        var inputFileURL: URL?

        if let input = input {
            let inputURL = tempDir.appendingPathComponent("shortcut_input_\(UUID().uuidString).txt")
            try input.write(to: inputURL, atomically: true, encoding: .utf8)
            arguments.append(contentsOf: ["--input-path", inputURL.path])
            inputFileURL = inputURL
        }

        defer {
            if let inputURL = inputFileURL {
                try? FileManager.default.removeItem(at: inputURL)
            }
            try? FileManager.default.removeItem(at: outputFileURL)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shortcutsPath)
        process.arguments = arguments

        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        defer {
            errorPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.closeFile()
        }

        let result: (status: Int32, stdout: Data, stderr: Data)
        do {
            result = try await runProcess(
                process,
                errorPipe: errorPipe,
                timeout: executionTimeout,
                timeoutError: {
                    NSError(
                        domain: "ShortcutsError",
                        code: 6,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Shortcut '\(name)' timed out after 5 minutes"
                        ]
                    )
                }
            )
        } catch {
            log.error(
                "Failed to run shortcut '\(name, privacy: .private)': \(error.localizedDescription, privacy: .private)"
            )
            throw error
        }

        guard result.status == 0 else {
            let errorMessage = String(data: result.stderr, encoding: .utf8) ?? "Unknown error"
            log.error(
                "Shortcut '\(name, privacy: .private)' failed with status \(result.status): \(errorMessage, privacy: .private)"
            )
            throw NSError(
                domain: "ShortcutsError",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Shortcut '\(name)' failed: \(errorMessage)"]
            )
        }

        var output: String?
        if FileManager.default.fileExists(atPath: outputFileURL.path) {
            let maxOutputBytes = 4 * 1024 * 1024
            if let handle = try? FileHandle(forReadingFrom: outputFileURL) {
                defer { try? handle.close() }
                if let data = try? handle.read(upToCount: maxOutputBytes + 1) {
                    let truncated = data.count > maxOutputBytes
                    let slice = truncated ? data.prefix(maxOutputBytes) : data
                    var text = String(decoding: slice, as: UTF8.self)
                    if truncated { text += "\n… (output truncated at 4 MiB)" }
                    output = text
                }
            }
        }

        log.info("Shortcut '\(name, privacy: .private)' completed successfully")

        if let output = output, !output.isEmpty {
            return .object([
                "success": .bool(true),
                "shortcut": .string(name),
                "output": .string(output),
            ])
        }

        return .object([
            "success": .bool(true),
            "shortcut": .string(name),
        ])
    }
}
