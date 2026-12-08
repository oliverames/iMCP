import Darwin
import Foundation
import MCP

/// A child process with pipes for its standard input, output, and error.
///
/// The Mac Catalyst SDK has no `Process`, so this uses `posix_spawn`.
/// The child inherits no descriptors beyond those three,
/// and macOS attributes its protected requests to the process that spawned it.
final class EngineChild: @unchecked Sendable {
    let processIdentifier: pid_t
    let input: Int32
    let output: Int32
    let error: Int32

    init(executable: String, arguments: [String], environment: [String: String]) throws {
        var inputPipe: [Int32] = [-1, -1]
        var outputPipe: [Int32] = [-1, -1]
        var errorPipe: [Int32] = [-1, -1]
        func closeAll() {
            for descriptor in inputPipe + outputPipe + errorPipe where descriptor >= 0 { Darwin.close(descriptor) }
        }
        guard pipe(&inputPipe) == 0, pipe(&outputPipe) == 0, pipe(&errorPipe) == 0 else {
            closeAll()
            throw EngineError("Couldn't create the engine's pipes: \(String(cString: strerror(errno))).")
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inputPipe[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, outputPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errorPipe[1], STDERR_FILENO)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv + envp { free(pointer) }
        }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        guard status == 0 else {
            closeAll()
            throw EngineError("Couldn't start \(executable): \(String(cString: strerror(status))).")
        }
        Darwin.close(inputPipe[0])
        Darwin.close(outputPipe[1])
        Darwin.close(errorPipe[1])
        // A write to an engine that exited reports an error instead of raising SIGPIPE.
        _ = fcntl(inputPipe[1], F_SETNOSIGPIPE, 1)
        processIdentifier = pid
        input = inputPipe[1]
        output = outputPipe[0]
        error = errorPipe[0]
    }

    /// Writes all of `data` to the child's standard input.
    func write(_ data: Data) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(input, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw EngineError("The engine stopped reading: \(String(cString: strerror(errno))).")
                }
                offset += written
            }
        }
    }

    /// Reads from `descriptor` until it closes, passing each chunk to `body`, then closes it.
    static func drain(_ descriptor: Int32, _ body: (Data) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { break }
            body(Data(buffer[0 ..< count]))
        }
        Darwin.close(descriptor)
    }

    func terminate() {
        kill(processIdentifier, SIGTERM)
    }

    /// Waits for the child to exit and returns its exit code, or 128 plus the signal that ended it.
    @discardableResult
    func wait() -> Int32 {
        var status: Int32 = 0
        while waitpid(processIdentifier, &status, 0) < 0 {
            if errno != EINTR { return -1 }
        }
        if status & 0o177 == 0 { return (status >> 8) & 0xff }
        return 128 + (status & 0o177)
    }
}

/// An MCP server running as a child process, spoken to with one JSON-RPC message per line.
final class EngineServer: @unchecked Sendable {
    /// The largest message that the engine may send.
    static let messageLimit = 32 * 1024 * 1024

    private let child: EngineChild
    private let lock = NSLock()
    private var pending: [Int: CheckedContinuation<Value, Error>] = [:]
    private var nextID = 0
    private var exitMessage: String?
    private var recentErrorOutput = Data()
    private var declared: [String: Value] = [:]
    private let writeQueue = DispatchQueue(label: "imcp.engine.write")
    /// Only `writeQueue` reads and writes this, so nothing is written to a descriptor after it closes.
    private var isInputClosed = false

    init(child: EngineChild) {
        self.child = child
        Thread.detachNewThread { [self] in readOutput() }
        Thread.detachNewThread { [child, weak self] in
            EngineChild.drain(child.error) { self?.keepErrorOutput($0) }
        }
    }

    var isRunning: Bool { lock.withLock { exitMessage == nil } }

    /// What iMCP tells an engine that it can do: show the engine's widgets (MCP Apps).
    /// An engine links its widgets only for a client that says so,
    /// and iMCP forwards the links to its own clients, which ignore what they can't show.
    static let clientCapabilities: Value = [
        "extensions": [
            "io.modelcontextprotocol/ui": ["mimeTypes": ["text/html;profile=mcp-app"]]
        ]
    ]

    /// What the engine said it offers in the handshake.
    var capabilities: [String: Value] { lock.withLock { declared } }

    /// Completes the MCP handshake.
    func initialize(timeout: Duration = .seconds(30)) async throws {
        let result = try await request(
            "initialize",
            [
                "protocolVersion": "2025-06-18",
                "capabilities": Self.clientCapabilities,
                "clientInfo": ["name": "iMCP", "version": "1"],
            ],
            timeout: timeout
        )
        let offered = result.objectValue?["capabilities"]?.objectValue ?? [:]
        lock.withLock { declared = offered }
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    /// Sends a request and returns its result.
    func request(_ method: String, _ params: [String: Value], timeout: Duration) async throws -> Value {
        let id = lock.withLock {
            nextID += 1
            return nextID
        }
        let expiry = Task { [weak self] in
            try await Task.sleep(for: timeout)
            guard let self, let continuation = self.take(id) else { return }
            try? self.send([
                "jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": .int(id)],
            ])
            continuation.resume(
                throwing: EngineError(
                    "The engine didn't answer in time. A change may still complete; check before trying again."
                )
            )
        }
        defer { expiry.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            let exited: String? = lock.withLock {
                if let exitMessage { return exitMessage }
                pending[id] = continuation
                return nil
            }
            if let exited {
                continuation.resume(throwing: EngineError(exited))
                return
            }
            do {
                try send(["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": .object(params)])
            } catch {
                take(id)?.resume(throwing: error)
            }
        }
    }

    func stop() { child.terminate() }

    private func send(_ message: [String: Value]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = try encoder.encode(Value.object(message))
        data.append(0x0A)
        try writeQueue.sync {
            guard !isInputClosed else { throw EngineError("The engine has exited.") }
            try child.write(data)
        }
    }

    @discardableResult
    private func take(_ id: Int) -> CheckedContinuation<Value, Error>? {
        lock.withLock { pending.removeValue(forKey: id) }
    }

    private func keepErrorOutput(_ data: Data) {
        lock.withLock {
            recentErrorOutput.append(data)
            if recentErrorOutput.count > 4096 { recentErrorOutput = Data(recentErrorOutput.suffix(4096)) }
        }
    }

    private func readOutput() {
        var buffer = Data()
        var oversized = false
        EngineChild.drain(child.output) { chunk in
            guard !oversized else { return }
            var start = chunk.startIndex
            while let newline = chunk[start...].firstIndex(of: 0x0A) {
                buffer.append(chunk[start ..< newline])
                receive(buffer)
                buffer = Data()
                start = chunk.index(after: newline)
            }
            buffer.append(chunk[start...])
            if buffer.count > Self.messageLimit {
                oversized = true
                buffer = Data()
                child.terminate()
            }
        }
        let code = child.wait()
        writeQueue.sync {
            isInputClosed = true
            Darwin.close(child.input)
        }
        let waiting: [CheckedContinuation<Value, Error>] = lock.withLock {
            let detail = String(decoding: recentErrorOutput, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            exitMessage =
                oversized
                ? "The engine sent a message that is too large, so iMCP+ Helper stopped it."
                : "The engine exited with status \(code). \(detail.suffix(600))"
            defer { pending = [:] }
            return Array(pending.values)
        }
        let message = lock.withLock { exitMessage } ?? "The engine exited."
        for continuation in waiting { continuation.resume(throwing: EngineError(message)) }
    }

    private func receive(_ line: Data) {
        guard let message = try? JSONDecoder().decode(Value.self, from: line),
            case .object(let object) = message,
            // Requests and notifications from the engine carry a method; only responses matter here.
            object["method"] == nil,
            let id = object["id"]?.intValue,
            let continuation = take(id)
        else { return }
        if let failure = object["error"]?.objectValue {
            continuation.resume(
                throwing: EngineError(failure["message"]?.stringValue ?? "The engine reported an error.")
            )
        } else {
            continuation.resume(returning: object["result"] ?? .null)
        }
    }
}
