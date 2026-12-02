import Foundation
import MCP
import Ontology
import Security

/// The XPC interface that iMCP Helper exports to iMCP.
///
/// The helper is a per-user launchd agent that iMCP registers with `SMAppService`.
/// It owns HomeKit, which native macOS apps can't use,
/// and it runs the engines that need permissions the sandboxed app can't have.
/// Each call carries JSON in `Data`, so the interface stays five methods
/// however many tools there are.
/// Both ends validate the other's code signature, so no pairing code or shared key exists.
@objc(HomeHelperXPC)
protocol HomeHelperXPC {
    /// Replies with a JSON-encoded `HomeXPCStatus`.
    func status(reply: @escaping @Sendable (Data) -> Void)
    /// Asks macOS for Home access, which nothing else does, and replies with a JSON-encoded `HomeXPCStatus`.
    /// The person's answer shows in later statuses.
    func requestHomeAccess(reply: @escaping @Sendable (Data) -> Void)
    /// Takes a JSON-encoded `HomeXPCRequest` and replies with a JSON-encoded `HomeXPCResponse`.
    /// A failed tool call is a response with `error`, not an XPC error,
    /// so an XPC error always means that the connection failed.
    func callTool(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
    /// Takes a JSON-encoded `EngineRequest` and replies with a JSON-encoded `EngineResponse`.
    func engine(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
    /// Takes a JSON-encoded `TerminalRequest` and replies with a JSON-encoded `TerminalResponse`.
    func terminal(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
    /// Takes a JSON-encoded `StageFileRequest` and replies with a JSON-encoded `StageFileResponse`.
    /// The helper writes a file Messages is about to send into Messages' own Attachments folder,
    /// which the sandboxed app can't write to.
    func stageFile(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
    /// Takes a JSON-encoded `MessagesActionRequest` and replies with a JSON-encoded `MessagesActionResponse`.
    /// The helper opens a conversation in Messages and does one thing to one message through Accessibility,
    /// which the sandboxed app can't hold: a tapback, a threaded reply, an edit, or Undo Send.
    func messagesAction(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
    /// Takes a JSON-encoded `VoiceMemoRenameRequest` and replies with a JSON-encoded `VoiceMemoRenameResponse`.
    /// The helper renames one voice memo through Core Data, after a backup of the library.
    /// The sandboxed app can't write to the Voice Memos library, and the helper has Full Disk Access.
    func voiceMemoRename(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
    /// Takes a JSON-encoded `ShortcutSignRequest` and replies with a JSON-encoded `ShortcutSignResponse`.
    /// The helper signs a shortcut file with `shortcuts sign`, which fails with an HTTP 400 inside the sandboxed app.
    func signShortcut(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
}

/// A request to stage, or to remove, a file that Messages sends.
/// The request never carries a destination folder: the helper picks it,
/// so a client can't make the helper write or delete anywhere else.
struct StageFileRequest: Codable, Equatable, Sendable {
    enum Operation: String, Codable, Sendable {
        case stage
        case remove
    }

    var operation: Operation
    /// The file name, for `stage`.
    var name: String?
    /// The file's bytes, for `stage`.
    var content: Data?
    /// A path that an earlier `stage` returned, for `remove`.
    var path: String?
}

struct StageFileResponse: Codable, Equatable, Sendable {
    /// The staged file's path, for `stage`.
    var path: String?
    var error: String?
}

/// Where and how iMCP Helper stages files for Messages. The decisions live here, apart from XPC,
/// so they can be tested: the folder is fixed, a name can't leave its folder, only a folder this code
/// made can be removed, and old ones are swept away.
enum MessagesFileStaging {
    /// How long a staged copy stays. Messages copies the file into its own storage when it sends.
    static let retention: TimeInterval = 60 * 60

    /// `~/Library/Messages/Attachments/iMCP` for the given home folder.
    static func directory(home: URL) -> URL {
        home.appendingPathComponent("Library/Messages/Attachments/iMCP", isDirectory: true)
    }

    /// Whether `name` is a plain file name that stays inside the folder made for it.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\0") && !name.contains(":")
    }

    /// Writes the file into a new folder of its own under `directory`, after sweeping old folders.
    static func stage(
        name: String,
        content: Data,
        in directory: URL,
        now: Date = Date(),
        retention: TimeInterval = MessagesFileStaging.retention
    ) throws -> URL {
        guard isValidName(name) else { throw StagingError("The file name \"\(name)\" isn't a plain file name.") }
        sweep(in: directory, now: now, retention: retention)
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name)
            try content.write(to: url, options: .withoutOverwriting)
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw StagingError(error.localizedDescription)
        }
    }

    /// The folder `stage` made for `path`, or nil when `path` is not a file one level inside
    /// a UUID-named folder directly under `directory`.
    static func stagedFolder(of path: String, in directory: URL) -> URL? {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let folder = file.deletingLastPathComponent()
        guard folder.deletingLastPathComponent().path == directory.standardizedFileURL.path,
            UUID(uuidString: folder.lastPathComponent) != nil
        else { return nil }
        return folder
    }

    /// Removes the folder `stage` made for `path`. Anything else is refused.
    static func remove(path: String, in directory: URL) throws {
        guard let folder = stagedFolder(of: path, in: directory) else {
            throw StagingError("That path isn't a file iMCP staged.")
        }
        try FileManager.default.removeItem(at: folder)
    }

    /// Removes staged folders older than `retention`. Folders it didn't make are left alone.
    static func sweep(in directory: URL, now: Date = Date(), retention: TimeInterval = MessagesFileStaging.retention) {
        let keys: [URLResourceKey] = [.creationDateKey, .isDirectoryKey]
        guard
            let folders = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: keys
            )
        else { return }
        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
            let values = try? folder.resourceValues(forKeys: Set(keys))
            guard values?.isDirectory == true, let created = values?.creationDate,
                now.timeIntervalSince(created) > retention
            else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Runs one request against `directory`.
    static func perform(_ request: StageFileRequest, in directory: URL, now: Date = Date()) -> StageFileResponse {
        do {
            switch request.operation {
            case .stage:
                guard let name = request.name, let content = request.content else {
                    throw StagingError("A stage request needs a name and content.")
                }
                return StageFileResponse(path: try stage(name: name, content: content, in: directory, now: now).path)
            case .remove:
                guard let path = request.path else { throw StagingError("A remove request needs a path.") }
                try remove(path: path, in: directory)
                return StageFileResponse()
            }
        } catch {
            return StageFileResponse(error: (error as? StagingError)?.message ?? error.localizedDescription)
        }
    }

    struct StagingError: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }
}

struct HomeXPCRequest: Codable, Equatable, Sendable {
    var tool: String
    var arguments: [String: Value]
}

struct HomeXPCResponse: Codable, Equatable, Sendable {
    /// The tool's result as JSON text.
    var result: String?
    /// The error message when the call failed.
    var error: String?

    static func success(_ result: String) -> Self { .init(result: result, error: nil) }
    static func failure(_ message: String) -> Self { .init(result: nil, error: message) }
}

struct HomeXPCStatus: Codable, Equatable, Sendable {
    var protocolVersion: Int
    /// Whether HomeKit finished loading its homes.
    var homeKitReady: Bool
    /// Why HomeKit isn't ready, or whether it is still loading.
    var detail: String?
    /// Nil only from a helper with an older protocol, which the version check refuses.
    var access: HomeAccess?
}

/// Names, versions, and code signing requirements that iMCP and iMCP Helper agree on.
/// Everything derives from the app's bundle identifier,
/// so a build with its own identifiers finds its own helper and not the upstream one.
enum HomeHelperIdentity {
    /// The version of the XPC interface. The helper reports it in its status.
    static let protocolVersion = 11
    /// The Info.plist key that marks an app as iMCP Helper.
    static let markerKey = "iMCPHelper"

    /// The bundle identifier of this fork's iMCP, which the helper uses when it can't tell otherwise.
    static let defaultAppBundleIdentifier = "com.amesconsulting.imcp.mac"

    /// Where a build of iMCP embeds the helper, relative to the app bundle.
    static let embeddedHelperRelativePath = "Contents/Helpers/iMCP Helper.app"

    /// The bundle identifier of the iMCP that goes with a helper.
    /// Each build names its helper after its app (`co.dododo.iMCP` and `co.dododo.iMCP.Helper`,
    /// or `com.amesconsulting.imcp.mac` and `com.amesconsulting.imcp.mac.helper`).
    static func appBundleIdentifier(helperBundleIdentifier: String?) -> String {
        guard let helperBundleIdentifier else { return defaultAppBundleIdentifier }
        let suffix = ".helper"
        guard helperBundleIdentifier.count > suffix.count,
            helperBundleIdentifier.lowercased().hasSuffix(suffix)
        else { return defaultAppBundleIdentifier }
        return String(helperBundleIdentifier.dropLast(suffix.count))
    }

    /// The Mach service that the helper's launchd agent registers.
    static func machServiceName(appBundleIdentifier: String) -> String { appBundleIdentifier + ".home-xpc" }

    /// The agent's launchd label.
    static func agentLabel(appBundleIdentifier: String) -> String { appBundleIdentifier + ".home-helper" }

    /// The file name of the agent's plist in `Contents/Library/LaunchAgents`.
    static func agentPlistName(appBundleIdentifier: String) -> String {
        agentLabel(appBundleIdentifier: appBundleIdentifier) + ".plist"
    }

    // MARK: - Code signing

    /// A signing identifier that is safe to put between quotes in a requirement.
    static func isValidIdentifier(_ identifier: String) -> Bool {
        !identifier.isEmpty
            && identifier.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" || $0 == "_"
            }
    }

    /// Team identifiers are ten uppercase letters and digits.
    static func isValidTeamIdentifier(_ team: String) -> Bool {
        team.count == 10 && team.unicodeScalars.allSatisfy { ("A" ... "Z").contains($0) || ("0" ... "9").contains($0) }
    }

    /// The requirement for the process on the other end: signed by Apple-issued certificates of `team`,
    /// with exactly the signing identifier `identifier`.
    /// Returns nil unless both are well formed, so a caller can't be tricked into a looser requirement.
    static func requirement(identifier: String, team: String) -> String? {
        guard isValidIdentifier(identifier), isValidTeamIdentifier(team) else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// What iMCP requires of the helper.
    static func helperRequirement(helperBundleIdentifier: String, team: String) -> String? {
        requirement(identifier: helperBundleIdentifier, team: team)
    }

    /// What the helper requires of a client: iMCP, signed by the helper's own team.
    static func clientRequirement(helperBundleIdentifier: String, team: String) -> String? {
        requirement(identifier: appBundleIdentifier(helperBundleIdentifier: helperBundleIdentifier), team: team)
    }

    /// The team identifier that signed this process, or nil when it is unsigned or ad hoc signed.
    static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard
            SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess,
            let dictionary = information as? [String: Any]
        else { return nil }
        let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
        return team.flatMap { isValidTeamIdentifier($0) ? $0 : nil }
    }
}

/// Runs a `HomeXPCRequest` against the Home tools, as the helper does for each XPC call.
struct HomeToolDispatcher: Sendable {
    let backend: any HomeBackend

    func perform(_ data: Data) async -> HomeXPCResponse {
        do {
            let request = try JSONDecoder().decode(HomeXPCRequest.self, from: data)
            let tools = HomeTools.tools(backend: backend)
            guard let tool = tools.first(where: { $0.name == request.tool }) else {
                throw HomeError("Unknown Home tool: \(request.tool)")
            }
            try ToolInput.validate(request.arguments, schema: tool.inputSchema)
            let value = try await tool.callAsFunction(request.arguments)
            let encoder = JSONEncoder()
            encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] = TimeZone.current
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return .success(String(decoding: try encoder.encode(value), as: UTF8.self))
        } catch {
            return .failure("\(error)")
        }
    }
}
