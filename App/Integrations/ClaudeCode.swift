import AppKit
import Foundation
import MCP
import OSLog

private let log = Logger.integration("claude-code")
private let configBookmarkKey = "me.mattt.iMCP.claudeCodeConfigBookmark"

/// Adds iMCP to Claude Code's user-scope MCP servers, the same entry
/// that `claude mcp add-json --scope user iMCP …` writes to `~/.claude.json`.
///
/// iMCP runs in the App Sandbox, where it can't launch `claude` or see its settings,
/// so it edits the file that the person lets it open.
enum ClaudeCode {
    static let serverName = "iMCP"

    /// Whether Claude Code's settings file is bookmarked and still carries the `iMCP` server entry.
    static var isConfigured: Bool {
        guard let data = UserDefaults.standard.data(forKey: configBookmarkKey) else { return false }
        var isStale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        else { return false }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let fileData = try? Data(contentsOf: url) else { return false }
        return MCPClientConfig.hasServer(serverName, in: fileData)
    }

    enum Error: LocalizedError {
        case noFileSelected

        var errorDescription: String? {
            "No Claude Code settings file was selected."
        }
    }

    /// The entry for iMCP, which keeps `credential` if the settings already have one.
    static func serverEntry(credential: String?) -> [String: Value] {
        let command = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/imcp-server").path
        var entry: [String: Value] = [
            "type": "stdio",
            "command": .string(command),
            "args": .array([]),
        ]
        if let credential {
            entry["env"] = .object([ClientCredential.environmentVariable: .string(credential)])
        }
        return entry
    }

    /// Writes iMCP into Claude Code's settings.
    ///
    /// iMCP identifies Claude Code by its code signature, so it writes no credential.
    /// It keeps a credential that an earlier version wrote, which keeps working.
    @MainActor
    static func install() throws {
        let url = try configURL()
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        // Read and write back-to-back: Claude Code updates this file too.
        // Only treat a missing file as empty; rethrow any other read error so a transient
        // permission or lock error cannot wipe existing Claude Code settings.
        let current: Data?
        do {
            current = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            current = nil
        }
        let existing = MCPClientConfig.environmentValue(
            ClientCredential.environmentVariable,
            server: serverName,
            in: current
        )
        let updated = try MCPClientConfig.upserting(
            server: serverName,
            entry: serverEntry(credential: existing),
            into: current
        )
        try MCPClientConfig.writeAtomically(updated, to: url)
        log.notice("Added iMCP to Claude Code settings")
    }

    /// The menu command: confirms, then writes the settings.
    @MainActor
    static func showConfigurationPanel() {
        let alert = NSAlert()
        alert.messageText = "Set Up iMCP+ Server"
        alert.informativeText = """
            This adds iMCP to Claude Code's MCP servers in ~/.claude.json. \
            iMCP identifies Claude Code by its code signature.

            Your existing server configurations won't be affected.
            """
        alert.addButton(withTitle: "Set Up")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            try install()
        } catch Error.noFileSelected {
            return
        } catch {
            let failure = NSAlert(error: error)
            failure.messageText = "Configuration Error"
            failure.runModal()
        }
    }

    /// The settings file, which the person opens once and iMCP remembers.
    @MainActor
    private static func configURL() throws -> URL {
        if let data = UserDefaults.standard.data(forKey: configBookmarkKey) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                return url
            }
        }

        let panel = NSOpenPanel()
        panel.message = "Choose .claude.json in your home folder so that iMCP+ can add itself to Claude Code."
        panel.prompt = "Choose"
        panel.directoryURL = FileManager.userHomeDirectoryURL
        panel.nameFieldStringValue = ".claude.json"
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { throw Error.noFileSelected }

        if let bookmark = try? url.bookmarkData(options: .withSecurityScope) {
            UserDefaults.standard.set(bookmark, forKey: configBookmarkKey)
        }
        return url
    }
}
