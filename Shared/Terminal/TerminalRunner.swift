import Darwin
import Foundation

/// Finds and runs one program for a `TerminalRequest`.
///
/// The program starts with `posix_spawn`, since the Mac Catalyst SDK has no `Process`,
/// in its own process group, with a fixed environment and nothing on standard input.
struct TerminalRunner: Sendable {
    var home: String = NSHomeDirectory()

    /// Where a program named without a path is looked for, in order.
    var searchPath: [String] {
        [
            "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "\(home)/.local/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
    }

    /// Answers one request. A failure is a response with `error`.
    func perform(_ request: TerminalRequest) async -> TerminalResponse {
        do {
            switch request.operation {
            case .resolve:
                return TerminalResponse(path: try resolve(request.program))
            case .run:
                return TerminalResponse(result: try await run(request))
            case .list:
                return TerminalResponse(programs: listPrograms())
            }
        } catch {
            return TerminalResponse(error: "\(error)")
        }
    }

    /// Folders that `list` reads: the places where people install their own tools.
    /// /usr/bin and /bin hold hundreds of system programs, so only catalog entries are looked up there.
    var listingFolders: [String] {
        var folders = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin"]
        // Formulae that Homebrew keeps out of its bin folder.
        for prefix in ["/opt/homebrew/opt", "/usr/local/opt"] {
            let formulae = (try? FileManager.default.contentsOfDirectory(atPath: prefix)) ?? []
            folders += formulae.sorted().map { "\(prefix)/\($0)/bin" }
        }
        return folders
    }

    /// The most programs that `list` returns.
    static let listLimit = 2_000

    /// The compiled programs and `#!` scripts that can run in the folders, each name once, by name.
    /// A file of another kind, a folder, a shell, and a second link to the same file are left out.
    func listPrograms(in folders: [String]? = nil) -> [TerminalListedProgram] {
        var names = Set<String>()
        var targets = Set<String>()
        var programs: [TerminalListedProgram] = []
        for folder in folders ?? listingFolders {
            let entries = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
            for name in entries where !name.hasPrefix(".") && !names.contains(name) {
                let path = "\(folder)/\(name)"
                guard Self.isExecutableFile(path), let isScript = Self.kind(ofFileAt: path) else { continue }
                let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                guard !targets.contains(target),
                    TerminalProgramPolicy.refusal(forProgramAt: path) == nil,
                    TerminalProgramPolicy.refusal(forProgramAt: target) == nil
                else { continue }
                names.insert(name)
                targets.insert(target)
                programs.append(TerminalListedProgram(name: name, path: path, isScript: isScript))
                if programs.count >= Self.listLimit { return programs }
            }
        }
        return programs
    }

    /// Whether the file is a script (true) or a compiled program (false), or nil for anything else.
    static func kind(ofFileAt path: String) -> Bool? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count >= 2 else { return nil }
        if head.starts(with: [0x23, 0x21]) { return true }
        let magic = [UInt8](head)
        guard magic.count == 4 else { return nil }
        let machO: [[UInt8]] = [
            [0xFE, 0xED, 0xFA, 0xCE], [0xFE, 0xED, 0xFA, 0xCF], [0xCE, 0xFA, 0xED, 0xFE],
            [0xCF, 0xFA, 0xED, 0xFE], [0xCA, 0xFE, 0xBA, 0xBE], [0xBE, 0xBA, 0xFE, 0xCA],
        ]
        return machO.contains(magic) ? false : nil
    }

    /// The path of a program that may run.
    func resolve(_ program: String) throws -> String {
        guard !program.isEmpty, !program.contains("\0") else { throw TerminalError("Name a program to run.") }
        let candidates: [String]
        if program.hasPrefix("~/") {
            candidates = [home + program.dropFirst()]
        } else if program.hasPrefix("/") {
            candidates = [program]
        } else if program.contains("/") {
            throw TerminalError("\(program) must be a full path or the name of a program.")
        } else {
            candidates = searchPath.map { "\($0)/\(program)" }
        }
        guard let path = candidates.first(where: Self.isExecutableFile) else {
            throw TerminalError(
                program.contains("/")
                    ? "There is no program at \(program) that can run."
                    : "iMCP+ Helper found no program named \(program). Give its full path."
            )
        }
        // A link with another name doesn't get a shell past the rule.
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if let refusal = TerminalProgramPolicy.refusal(forProgramAt: path)
            ?? TerminalProgramPolicy.refusal(forProgramAt: target)
        {
            throw TerminalError(refusal)
        }
        return path
    }

    private static func isExecutableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    func run(_ request: TerminalRequest) async throws -> TerminalResult {
        let path = try resolve(request.program)
        guard !request.arguments.contains(where: { $0.contains("\0") }) else {
            throw TerminalError("An argument contains a null character.")
        }
        let requested = request.workingDirectory.flatMap { $0.isEmpty ? nil : $0 } ?? home
        // Canonicalize before checking and spawning, so a linked working directory is the folder that runs.
        let directory = URL(fileURLWithPath: requested).resolvingSymlinksInPath().path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue
        else { throw TerminalError("The folder \(directory) doesn't exist.") }
        let seconds = min(
            max(request.timeoutSeconds, TerminalLimits.timeouts.lowerBound),
            TerminalLimits.timeouts.upperBound
        )
        let child = try Self.spawn(
            path,
            arguments: request.arguments,
            directory: directory,
            environment: environment(programAt: path).merging(
                (request.environment ?? [:]).filter { TerminalRequest.requestableEnvironment.contains($0.key) }
            ) { _, requested in requested },
            inheritsPermissions: request.inheritsPermissions
        )
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: Self.collect(child, timeout: .seconds(seconds)))
            }
        }
    }

    /// A fixed environment, so that nothing from the login session changes what a tool does.
    /// The program's own folder comes first in `PATH`,
    /// so that a script finds the interpreter that was installed next to it.
    func environment(programAt path: String) -> [String: String] {
        var directories = [(path as NSString).deletingLastPathComponent]
        for directory in searchPath where !directories.contains(directory) {
            directories.append(directory)
        }
        return [
            "HOME": home,
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "TMPDIR": NSTemporaryDirectory(),
            "PATH": directories.joined(separator: ":"),
            "LANG": "en_US.UTF-8",
            "TERM": "dumb",
            "NO_COLOR": "1",
        ]
    }

    // MARK: - Processes

    struct Child: Sendable {
        let processIdentifier: pid_t
        let output: Int32
        let error: Int32
    }

    static func spawn(
        _ path: String,
        arguments: [String],
        directory: String,
        environment: [String: String],
        inheritsPermissions: Bool
    ) throws -> Child {
        var outputPipe: [Int32] = [-1, -1]
        var errorPipe: [Int32] = [-1, -1]
        func closeAll() {
            for descriptor in outputPipe + errorPipe where descriptor >= 0 { Darwin.close(descriptor) }
        }
        guard pipe(&outputPipe) == 0, pipe(&errorPipe) == 0 else {
            closeAll()
            throw TerminalError("Couldn't create the program's pipes: \(String(cString: strerror(errno))).")
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Nothing is typed into the program, so it can't wait at a prompt.
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outputPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errorPipe[1], STDERR_FILENO)
        do { try addChangeDirectory(&actions, directory) } catch {
            closeAll()
            throw error
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        var blockedSignals = sigset_t()
        sigemptyset(&blockedSignals)
        posix_spawnattr_setsigmask(&attributes, &blockedSignals)
        // A group of its own, so that stopping the program also stops what it started.
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(
            &attributes,
            Int16(
                POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF
                    | POSIX_SPAWN_SETSIGMASK
            )
        )
        if !inheritsPermissions {
            do { try disclaimResponsibility(&attributes) } catch {
                closeAll()
                throw error
            }
        }

        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv + envp { free(pointer) }
        }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        guard status == 0 else {
            closeAll()
            throw TerminalError("Couldn't start \(path): \(String(cString: strerror(status))).")
        }
        Darwin.close(outputPipe[1])
        Darwin.close(errorPipe[1])
        return Child(processIdentifier: pid, output: outputPipe[0], error: errorPipe[0])
    }

    private typealias AddChangeDirectory =
        @convention(c) (
            UnsafeMutablePointer<posix_spawn_file_actions_t?>, UnsafePointer<CChar>
        ) -> Int32

    /// Starts the program in `directory`.
    /// The Mac Catalyst SDK marks the function unavailable, although macOS provides it to the same process.
    private static func addChangeDirectory(
        _ actions: inout posix_spawn_file_actions_t?,
        _ directory: String
    ) throws {
        guard let symbol = dlsym(anyImage, "posix_spawn_file_actions_addchdir_np"),
            unsafeBitCast(symbol, to: AddChangeDirectory.self)(&actions, directory) == 0
        else { throw TerminalError("Couldn't start the program in \(directory).") }
    }

    /// `RTLD_DEFAULT`, which Swift doesn't import.
    private static var anyImage: UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: -2) }

    private typealias SetDisclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32

    /// Makes macOS treat the program as responsible for its own protected requests,
    /// so that it doesn't get iMCP's permissions.
    ///
    /// The function isn't public, so a macOS without it refuses the run instead of sharing the permissions.
    private static func disclaimResponsibility(_ attributes: inout posix_spawnattr_t?) throws {
        guard let symbol = dlsym(anyImage, "responsibility_spawnattrs_setdisclaim"),
            unsafeBitCast(symbol, to: SetDisclaim.self)(&attributes, 1) == 0
        else {
            throw TerminalError(
                "This version of macOS can't keep iMCP+'s permissions away from the program, so it wasn't run. Turn on \"Use iMCP+'s permissions\" for the tool to run it with them."
            )
        }
    }

    /// Reads what the program prints until it ends, stopping it after `timeout`.
    static func collect(_ child: Child, timeout: Duration) -> TerminalResult {
        /// How long a stopped program has to exit before it is killed.
        let stopGrace = Duration.seconds(2)
        /// How long to keep reading after the program exits, when something it started still holds a pipe.
        let readGrace = Duration.milliseconds(500)

        var streams = [
            Stream(descriptor: child.output, limit: TerminalLimits.output),
            Stream(descriptor: child.error, limit: TerminalLimits.errorOutput),
        ]
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var killAt: ContinuousClock.Instant?
        var exitCode: Int32?
        var stopReadingAt: ContinuousClock.Instant?
        var timedOut = false

        while exitCode == nil || streams.contains(where: \.isOpen) {
            var polled = streams.map {
                pollfd(fd: $0.isOpen ? $0.descriptor : -1, events: Int16(POLLIN), revents: 0)
            }
            if poll(&polled, nfds_t(polled.count), 50) > 0 {
                for index in streams.indices where polled[index].revents != 0 {
                    streams[index].read()
                }
            }
            if exitCode == nil {
                var status: Int32 = 0
                let waited = waitpid(child.processIdentifier, &status, WNOHANG)
                if waited == child.processIdentifier {
                    exitCode = status & 0o177 == 0 ? (status >> 8) & 0xff : 128 + (status & 0o177)
                    stopReadingAt = clock.now + readGrace
                } else if waited < 0, errno != EINTR {
                    exitCode = -1
                    stopReadingAt = clock.now + readGrace
                }
            }
            if exitCode == nil {
                if let kill = killAt {
                    if clock.now >= kill { killpg(child.processIdentifier, SIGKILL) }
                } else if clock.now >= deadline {
                    timedOut = true
                    killpg(child.processIdentifier, SIGTERM)
                    killAt = clock.now + stopGrace
                }
            } else if let stop = stopReadingAt, clock.now >= stop, streams.contains(where: \.isOpen) {
                killpg(child.processIdentifier, SIGKILL)
                for index in streams.indices { streams[index].close() }
            }
        }

        return TerminalResult(
            exitCode: exitCode ?? -1,
            output: String(decoding: streams[0].data, as: UTF8.self),
            errorOutput: String(decoding: streams[1].data, as: UTF8.self),
            truncated: streams.contains(where: \.truncated),
            timedOut: timedOut
        )
    }

    /// One pipe from the program. Output past the limit is read and dropped, so the program isn't blocked.
    private struct Stream {
        let descriptor: Int32
        let limit: Int
        var data = Data()
        var truncated = false
        var isOpen = true

        mutating func read() {
            var buffer = [UInt8](repeating: 0, count: 65536)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR || errno == EAGAIN { return }
            guard count > 0 else { return close() }
            let room = limit - data.count
            if room > 0 { data.append(contentsOf: buffer[0 ..< min(count, room)]) }
            if count > room { truncated = true }
        }

        mutating func close() {
            guard isOpen else { return }
            isOpen = false
            Darwin.close(descriptor)
        }
    }
}
