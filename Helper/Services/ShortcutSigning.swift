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

    /// A fixed environment, as TerminalRunner and the engines use,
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
        let child: EngineChild
        do {
            child = try EngineChild(
                executable: toolPath,
                arguments: ["sign", "--mode", "anyone", "--input", input.path, "--output", output.path],
                environment: environment
            )
        } catch {
            throw ShortcutSigningError(message: error.localizedDescription)
        }
        Darwin.close(child.input)
        // The tool writes little, so one thread drains its output while this one reads its errors.
        Thread.detachNewThread { EngineChild.drain(child.output) { _ in } }
        var errorData = Data()
        EngineChild.drain(child.error) { errorData.append($0) }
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
