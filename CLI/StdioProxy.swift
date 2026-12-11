import Dispatch
import Logging
import MCP
import SystemPackage

import struct Foundation.Data

/// A proxy between standard I/O and a connected socket to the iMCP app.
actor StdioProxy {
    private let channel: DispatchIO
    private let queue = DispatchQueue(label: "me.mattt.iMCP.server.socket")
    private let stdinQueue = DispatchQueue(label: "me.mattt.iMCP.server.stdin")
    private let stdinChunkSize: Int
    private let inputDescriptor: FileDescriptor
    private let outputDescriptor: FileDescriptor
    private var isRunning = false

    /// Whether the proxy has read anything from stdin.
    ///
    /// Once it has, the session belongs to this connection,
    /// and `imcp-server` must not continue it on another one.
    private(set) var hasReadInput = false

    /// Fork-only: runs if the app doesn't answer the client's first message at once.
    private let pendingNotice: DelayedNotice?

    /// Creates a proxy that forwards stdin to `socket` and socket data to stdout.
    ///
    /// The proxy owns `socket` and closes it when it stops.
    ///
    /// - Parameters:
    ///   - socket: A socket connected to an app that passed the code-signing check.
    ///   - stdinChunkSize: Read chunk size for stdin; frames grow dynamically up to `MCPStdinFrames.maximumFrameBytes`.
    ///   - inputDescriptor: Descriptor to read client frames from (defaults to standard input).
    ///   - outputDescriptor: Descriptor to write server responses to (defaults to standard output).
    ///   - pendingNotice: Armed when the client first writes and cancelled when the app first answers.
    init(
        socket: Int32,
        stdinChunkSize: Int = 64 * 1024,
        inputDescriptor: FileDescriptor = .standardInput,
        outputDescriptor: FileDescriptor = .standardOutput,
        pendingNotice: DelayedNotice? = nil
    ) {
        self.pendingNotice = pendingNotice
        self.channel = DispatchIO(type: .stream, fileDescriptor: socket, queue: queue) { _ in
            close(socket)
        }
        self.channel.setLimit(lowWater: 1)
        self.stdinChunkSize = max(1024, stdinChunkSize)
        self.inputDescriptor = inputDescriptor
        self.outputDescriptor = outputDescriptor
    }

    /// Sends `hello`, then relays messages until either side closes.
    func start(hello: Data) async throws {
        guard !isRunning else { return }
        isRunning = true

        do {
            try await write(hello)
            try await relay()
        } catch {
            await stop()
            throw error
        }
        await stop()
    }

    private func relay() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [stdinChunkSize] in
                do {
                    try await self.handleStdinToSocket(chunkSize: stdinChunkSize)
                } catch {
                    await log.error("Stdin handler failed: \(error)")
                    throw error
                }
            }

            group.addTask {
                do {
                    try await self.handleSocketToStdout()
                } catch {
                    await log.error("Socket handler failed: \(error)")
                    throw error
                }
            }

            // Wait for either task to finish or fail.
            // Closing the channel ends a pending socket read,
            // and cancelling the read source wakes a blocked stdin waiter.
            let firstError: (any Swift.Error)?
            do {
                try await group.next()
                firstError = nil
            } catch {
                firstError = error
            }
            await self.stop()
            group.cancelAll()
            if let firstError {
                throw firstError
            }
        }
    }

    /// Stops the proxy and closes the socket.
    func stop() async {
        isRunning = false
        pendingNotice?.cancel()
        channel.close(flags: .stop)
    }

    private func write(_ data: Data) async throws {
        let payload = data.withUnsafeBytes { DispatchData(bytes: $0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Swift.Error>) in
            channel.write(offset: 0, data: payload, queue: queue) { done, _, error in
                guard done else { return }
                if error == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: StdioProxyError.connectionClosed)
                }
            }
        }
    }

    private func setNonBlocking(fileDescriptor: FileDescriptor) throws {
        let flags = fcntl(fileDescriptor.rawValue, F_GETFL)
        guard flags >= 0 else {
            throw MCPError.transportError(Errno.badFileDescriptor)
        }
        let result = fcntl(fileDescriptor.rawValue, F_SETFL, flags | O_NONBLOCK)
        guard result >= 0 else {
            throw MCPError.transportError(Errno.badFileDescriptor)
        }
    }

    private func handleStdinToSocket(chunkSize: Int) async throws {
        let stdin = inputDescriptor
        try setNonBlocking(fileDescriptor: stdin)

        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var frames = MCPStdinFrames()

        while true {
            guard isRunning else {
                await log.debug("Connection no longer active, stopping stdin handler")
                throw StdioProxyError.connectionClosed
            }

            let bytesRead: Int
            do {
                bytesRead = try buffer.withUnsafeMutableBufferPointer { pointer in
                    try stdin.read(into: UnsafeMutableRawBufferPointer(pointer))
                }
            } catch let error as Errno where error == .wouldBlock {
                // Event-driven wait: wakes immediately when stdin becomes readable or hits EOF,
                // or throws when the relay task is cancelled.
                try await waitUntilReadable(stdin)
                continue
            }

            if bytesRead == 0 {
                // The MCP client closed stdin. Exit rather than return:
                // a clean return made MCPService reconnect in a tight loop
                // while stdin stayed at EOF.
                await log.debug("EOF reached on stdin, stopping stdin handler")
                throw StdioProxyError.connectionClosed
            }

            hasReadInput = true
            for frame in try frames.append(Data(buffer[0 ..< bytesRead])) {
                try await write(frame)
                pendingNotice?.arm()
                await log.debug("Sent \(frame.count) bytes to iMCP")
            }
        }
    }

    private func waitUntilReadable(_ descriptor: FileDescriptor) async throws {
        try Task.checkCancellation()
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor.rawValue, queue: stdinQueue)
        try await waitForSource(source)
    }

    private func handleSocketToStdout() async throws {
        let chunks = AsyncThrowingStream<DispatchData, Swift.Error> { continuation in
            channel.read(offset: 0, length: Int.max, queue: queue) { done, data, error in
                if let data, !data.isEmpty {
                    continuation.yield(data)
                }
                guard done else { return }
                if error == 0 || error == ECANCELED {
                    continuation.finish()
                } else {
                    continuation.finish(throwing: Errno(rawValue: error))
                }
            }
        }

        do {
            for try await chunk in chunks {
                pendingNotice?.cancel()
                await log.debug("Received \(chunk.count) bytes from iMCP")
                try await writeToStdout(Data(chunk))
            }
        } catch is Errno {
            // The app reset the connection.
        }

        await log.debug("iMCP closed the connection")
        throw StdioProxyError.connectionClosed
    }

    private func writeToStdout(_ data: Data) async throws {
        let stdout = outputDescriptor
        var remaining = data[...]
        while !remaining.isEmpty {
            do {
                let written = try remaining.withUnsafeBytes { try stdout.write($0) }
                remaining = remaining.dropFirst(written)
            } catch let error as Errno where error == .wouldBlock {
                // Stdout can share a nonblocking file description with stdin; wait for writability.
                try await waitUntilWritable(stdout)
            }
        }
    }

    private func waitUntilWritable(_ descriptor: FileDescriptor) async throws {
        try Task.checkCancellation()
        let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor.rawValue, queue: queue)
        try await waitForSource(source)
    }

    private func waitForSource(_ source: any DispatchSourceProtocol) async throws {
        final class OnceBox: @unchecked Sendable {
            private let lock = DispatchQueue(label: "me.mattt.iMCP.server.source-once")
            private var continuation: CheckedContinuation<Void, Swift.Error>?
            private var cancelled = false

            func start(_ continuation: CheckedContinuation<Void, Swift.Error>, source: any DispatchSourceProtocol) {
                let alreadyCancelled = lock.sync { () -> Bool in
                    if cancelled { return true }
                    self.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    source.cancel()
                    source.resume()
                    continuation.resume(throwing: StdioProxyError.connectionClosed)
                    return
                }
                source.setEventHandler { [self] in
                    self.finish(.success(()), source: source)
                }
                source.setCancelHandler { [self] in
                    self.finish(.failure(StdioProxyError.connectionClosed), source: source)
                }
                source.resume()
                if lock.sync(execute: { cancelled }) {
                    source.cancel()
                }
            }

            func finish(_ result: Result<Void, Swift.Error>, source: any DispatchSourceProtocol) {
                let pending = lock.sync { () -> CheckedContinuation<Void, Swift.Error>? in
                    let current = continuation
                    continuation = nil
                    return current
                }
                source.cancel()
                pending?.resume(with: result)
            }

            func cancel(source: any DispatchSourceProtocol) {
                let pending = lock.sync { () -> CheckedContinuation<Void, Swift.Error>? in
                    cancelled = true
                    let current = continuation
                    continuation = nil
                    return current
                }
                source.cancel()
                pending?.resume(throwing: StdioProxyError.connectionClosed)
            }
        }
        let box = OnceBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.start(continuation, source: source)
            }
        } onCancel: {
            box.cancel(source: source)
        }
    }
}
