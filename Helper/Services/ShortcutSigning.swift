import Darwin
import Foundation

// Signing a shortcut file with `/usr/bin/shortcuts sign`.
//
// "Anyone" signing asks Apple's servers for a signature, and the sandboxed app can't do that:
// the tool answers with an HTTP 400 there. iMCP Helper isn't sandboxed, so the app sends the unsigned file's
// bytes to the helper, which signs them in a temporary folder of its own and returns the signed bytes.
// This file lives in the helper because the Mac Catalyst app has no `Process`.

struct ShortcutSigningError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

enum ShortcutSigning {
    static let toolPath = "/usr/bin/shortcuts"
    static let maximumBytes = 5_000_000

    /// A fixed environment, as TerminalRunner uses,
    /// so that nothing from the helper's own environment reaches the tool.
    static var environment: [String: String] {
        [
            "HOME": NSHomeDirectory(),
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "TMPDIR": NSTemporaryDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
        ]
    }

    /// Signs the file at `input` so that anyone can import it, and writes the result to `output`.
    /// `shortcuts sign` accepts only an input whose name ends in `.shortcut`.
    static func sign(input: URL, output: URL, toolPath: String = toolPath) throws {
        let child = try SpawnedProcess(
            executable: toolPath,
            arguments: ["sign", "--mode", "anyone", "--input", input.path, "--output", output.path],
            environment: environment
        )
        Darwin.close(child.input)
        // The tool writes little, so one thread drains its output while this one reads its errors.
        Thread.detachNewThread { SpawnedProcess.drain(child.output) { _ in } }
        var errorData = Data()
        SpawnedProcess.drain(child.error) { errorData.append($0) }
        let status = child.wait()
        guard status == 0, FileManager.default.fileExists(atPath: output.path) else {
            let message = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ShortcutSigningError(
                message: message?.isEmpty == false ? message! : "exit status \(status)"
            )
        }
    }

    /// Signs the bytes of one unsigned file in a temporary folder under `workDirectory`, which it removes afterwards.
    static func perform(
        _ request: ShortcutSignRequest,
        workDirectory: URL = FileManager.default.temporaryDirectory,
        toolPath: String = toolPath
    ) -> ShortcutSignResponse {
        guard !request.unsigned.isEmpty, request.unsigned.count <= maximumBytes else {
            return .failure("The shortcut file is empty or larger than \(maximumBytes) bytes.")
        }
        let folder = workDirectory.appendingPathComponent(
            "iMCP-shortcut-signing-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let input = folder.appendingPathComponent("unsigned.shortcut")
            let output = folder.appendingPathComponent("signed.shortcut")
            try request.unsigned.write(to: input)
            try sign(input: input, output: output, toolPath: toolPath)
            return ShortcutSignResponse(signed: try Data(contentsOf: output), error: nil)
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}

/// Minimal `posix_spawn` child process with pipes for standard I/O (Mac Catalyst has no `Process`).
private final class SpawnedProcess: @unchecked Sendable {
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
            throw ShortcutSigningError(message: "Couldn't create process pipes: \(String(cString: strerror(errno))).")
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
            throw ShortcutSigningError(message: "Couldn't start \(executable): \(String(cString: strerror(status))).")
        }
        Darwin.close(inputPipe[0])
        Darwin.close(outputPipe[1])
        Darwin.close(errorPipe[1])
        _ = fcntl(inputPipe[1], F_SETNOSIGPIPE, 1)
        processIdentifier = pid
        input = inputPipe[1]
        output = outputPipe[0]
        error = errorPipe[0]
    }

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
