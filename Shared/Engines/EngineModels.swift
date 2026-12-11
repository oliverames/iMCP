import Foundation
import MCP

/// The engines that a build of iMCP Helper carries, described by `Engines/manifest.json`.
///
/// An engine is an MCP server that speaks over standard input and output,
/// bundled inside iMCP Helper so that it runs with the helper's permissions.
/// `Scripts/embed-engines.sh` writes the manifest from local engine descriptions,
/// so the repository holds no engine code.
struct EngineManifest: Codable, Equatable, Sendable {
    var engines: [EngineSpec]
}

struct EngineSpec: Codable, Equatable, Sendable {
    /// `notes` or `reminders`: the iMCP service that offers the engine's tools.
    var id: String
    /// Added to each tool name that doesn't start with it already.
    var prefix: String
    /// The name that iMCP offers for some of the engine's tools, by the engine's own name, in place of the prefixed one.
    /// It keeps an engine tool apart from one of iMCP's own tools that the prefix alone would collide with.
    var names: [String: String]?
    /// For each name that iMCP offered for one of these tools before, the name that it offers now.
    /// iMCP carries the person's per-tool settings over to the new name (see `ToolNameMigration`).
    var formerNames: [String: String]?
    /// The program to run. `${ENGINES}` stands for the engines directory.
    var executable: String
    /// Arguments that start the MCP server.
    var arguments: [String]
    var environment: [String: String]
    /// Files that the engine expects, written when they're missing. `${HOME}` stands for the home folder.
    var files: [EngineFile]?
    /// A tool that runs the engine's command line, for commands that its MCP server leaves out.
    var commandLine: EngineCommandLine?
    /// A command line for commands that change nothing, offered while "Allow tools that make changes" is off.
    /// It runs only with `commands` rules.
    var readOnlyCommandLine: EngineCommandLine?
    /// Limits on what the arguments of the engine's own tools may say.
    var guards: [EngineToolGuard]?
    /// More instances of the MCP server, each with its own environment, for chosen tools.
    var variants: [EngineVariant]?
    /// Which tools a client needs before it gets the engine's prompts, resources, and completions.
    var offers: EngineOfferRules?
    /// The folders whose files a guarded command may read.
    var readRoots: [String]?
    /// Tools that iMCP's own tools replace completely.
    var covered: [EngineCoverage]?
    /// Tools that are gone for good: not listed, and a call is refused with the name of what replaces them.
    var retired: [EngineRetirement]?
    /// What a client on another device may send to tools whose arguments can name a file on this Mac.
    /// An empty list says that no tool needs a rule. Without the list, such a client can't call any tool.
    var remoteTools: [EngineRemoteRule]?
    /// Tools that carry out other tools' changes.
    var relays: [EngineRelay]?
    /// The `_meta` key under which the engine puts its widget's result hints.
    /// iMCP's own results for the same tools use the same key so the widget draws them the same way.
    var widgetMetaKey: String?
    /// For a tool's name as iMCP offers it, whether the tool needs its app running.
    /// `false` says that the tool changes data without the app, so iMCP doesn't open the app for the call.
    /// A tool that isn't listed needs the app, as before. Tools that only read never open it.
    var needsApp: [String: Bool]?

    /// The name that iMCP offers for one of the engine's tools.
    func publicName(_ engineName: String) -> String {
        names?[engineName] ?? EngineHost.publicName(engineName, prefix: prefix)
    }

    /// Whether iMCP holds the engine's app open for a call of `tool`.
    func holdsApp(for tool: String, readOnly: Bool) -> Bool {
        if readOnly { return false }
        return needsApp?[tool] ?? true
    }
}

/// A tool that carries out another tool's change, such as one that doesn't repeat a change on a retry.
/// A client may use it only for changes that it may make with those other tools.
struct EngineRelay: Codable, Equatable, Sendable {
    /// The relaying tool's name as iMCP offers it.
    var tool: String
    /// The argument that names the change.
    var selector: String
    /// The argument that holds the change's own arguments.
    var payload: String
    /// For each change that may pass, the tools that it equals, by the names that iMCP offers.
    /// A change that isn't listed doesn't pass.
    var changes: [String: [String]]

    /// The tools that the call's change equals, and the change's arguments.
    func change(in arguments: [String: Value]) throws -> (targets: [String], payload: [String: Value]) {
        guard let name = arguments[selector]?.stringValue, let targets = changes[name], !targets.isEmpty else {
            let allowed = changes.keys.sorted().joined(separator: ", ")
            throw EngineError("\(tool) passes on only these changes, named by \(selector): \(allowed).")
        }
        guard let object = arguments[payload]?.objectValue else {
            throw EngineError("\(payload) must be an object with the change's arguments.")
        }
        return (targets, object)
    }
}

/// The only forms of a tool's arguments that a client on another device may send.
/// Whatever the rule doesn't list is refused.
struct EngineRemoteRule: Codable, Equatable, Sendable {
    /// The tool's name as iMCP offers it.
    var tool: String
    /// The only arguments that such a client may send. Without this list, any argument.
    var arguments: [String]?
    /// For arguments that hold a list of objects, the only keys that each object may have.
    /// The argument may be absent or null. Every other form of it is refused.
    var objectArrays: [String: [String]]?
}

/// An engine tool that iMCP leaves out of a client's list while that client is offered
/// every one of iMCP's own tools that do the same, arguments and safety checks included.
/// An engine tool that iMCP covers only in part has no entry.
struct EngineCoverage: Codable, Equatable, Sendable {
    /// The engine tool's name as iMCP offers it.
    var tool: String
    /// iMCP's own tools that together replace it.
    var by: [String]
}

/// An engine tool that iMCP no longer offers or runs. This is the step after `EngineCoverage`:
/// a covered tool is only left out of the list and still answers a call, a retired one doesn't.
/// Keep a tool covered for a while first, and retire it once nothing calls it.
struct EngineRetirement: Codable, Equatable, Sendable {
    /// The engine tool's name as iMCP offered it.
    var tool: String
    /// iMCP's own tools that replace it, named in the refusal.
    var replacement: [String]

    /// What a client is told when it calls the tool.
    var refusal: String {
        replacement.isEmpty
            ? "\(tool) was retired and has no replacement."
            : "\(tool) was retired. Use \(replacement.joined(separator: " and ")) instead."
    }
}

struct EngineFile: Codable, Equatable, Sendable {
    var path: String
    var contents: String
}

struct EngineCommandLine: Codable, Equatable, Sendable {
    var name: String
    /// What Settings and clients show for the tool. Without one, they show the name.
    var title: String? = nil
    var description: String
    /// Arguments that come before the caller's.
    var arguments: [String]
    /// The only commands that run, when there are no `commands` rules.
    /// List the ones that no other tool covers and that read no files,
    /// so that the command line can't get around what the engine's own tools restrict.
    var allowedCommands: [String]?
    /// The only commands that run, each with the only options that it takes.
    var commands: [EngineCommandRule]?
    /// Whether a command reaches an outside service.
    var openWorld: Bool?
}

/// One or more commands that may run, and everything that their arguments may say.
/// Anything that the rule doesn't list is refused, abbreviated options included.
struct EngineCommandRule: Codable, Equatable, Sendable {
    /// Command words separated by spaces, such as `list` or `folder create`.
    var names: [String]
    /// Options that take no value.
    var flags: [String]?
    /// Options that take one value.
    var options: [String]?
    /// Options whose value names a file that the command reads, which must be inside a read root.
    /// A value of `-` means standard input, when the rule takes it.
    var inputFiles: [String]?
    /// Options whose value is JSON, which is checked for `refusedKeys`.
    var jsonOptions: [String]?
    /// Keys that no object in a JSON option or in standard input may have, such as one that names a file.
    var refusedKeys: [String]?
    /// Text that an option's value may not start with, such as `@` where it would name a file.
    var refusedPrefixes: [String: String]?
    /// For options whose value may be a JSON object, the only keys that the object may have.
    var itemKeys: [String: [String]]?
    /// When present, the only values that arguments without an option may have.
    var positionals: [String]?
    /// Whether the command may read standard input.
    var standardInput: Bool?
    /// Whether only clients on this Mac may run the command. A rule with `jsonOptions` or `refusedKeys`
    /// is for them only too, since its input can name files in ways that a list of refused keys may miss.
    var localOnly: Bool?
}

/// Limits on one of the engine's own tools.
struct EngineToolGuard: Codable, Equatable, Sendable {
    /// The engine's own name for the tool. Ignored inside a variant's tool.
    var tool: String?
    /// The argument that holds a command and its arguments, checked against `commands`.
    var arguments: String?
    /// The argument that holds the command's standard input.
    var standardInput: String?
    /// Options that may come before the command.
    var leadingFlags: [String]?
    var commands: [EngineCommandRule]?
    /// For arguments that hold JSON objects, the only keys that each object may have.
    var itemKeys: [String: [String]]?
}

/// The engine's MCP server run again with a different environment.
struct EngineVariant: Codable, Equatable, Sendable {
    var id: String
    /// Added to the engine's environment.
    var environment: [String: String]
    var files: [EngineFile]?
    /// The only tools that iMCP takes from this instance.
    var tools: [EngineVariantTool]
}

struct EngineVariantTool: Codable, Equatable, Sendable {
    /// The instance's own name for the tool.
    var name: String
    /// The name that iMCP offers, when it isn't the prefixed name.
    var publicName: String?
    var title: String?
    var description: String?
    /// True when this instance can't change anything with the tool, whatever the tool says of itself.
    var readOnly: Bool?
    var guardRules: EngineToolGuard?
}

struct EngineOfferRules: Codable, Equatable, Sendable {
    /// For a prompt's name, the tools that a client needs, by the names that iMCP offers.
    var prompts: [String: [String]]?
    /// The resources that hold the person's data, and the tool that reads the same data.
    /// A resource without a rule isn't offered, apart from widgets (`ui://`) and skills (`skill://`).
    var resources: [EngineResourceRule]?
    /// For a completion argument's name, the tool that reads the same values.
    var completions: [String: String]?
}

struct EngineResourceRule: Codable, Equatable, Sendable {
    /// A whole URI, or the start of URIs when it ends with `/`.
    var uri: String
    var tool: String
    /// The variant that serves these resources, when the engine's main server doesn't.
    var variant: String?
    /// A URI template to list, for resources that the server serves but doesn't list.
    var template: String?
    var name: String?
}

/// A tool as an engine describes it.
struct EngineTool: Codable, Equatable, Sendable {
    var name: String
    var title: String?
    var description: String
    var inputSchema: Value
    var readOnly: Bool
    var destructive: Bool
    var idempotent: Bool
    var openWorld: Bool
    /// The tool's `_meta`, such as the widget that shows its results.
    var meta: [String: Value]?
}

/// What an engine's tool returned.
struct EngineResult: Codable, Equatable, Sendable {
    /// The MCP content blocks.
    var content: [Value]
    var structuredContent: Value?
    var isError: Bool
    var meta: [String: Value]?
}

/// A prompt, resource, or resource template that an engine offers.
struct EngineOffer: Codable, Equatable, Sendable {
    /// The prompt's name, the resource's URI, or the template.
    var key: String
    /// The MCP list entry.
    var entry: Value
    /// The tools that a client needs for it. Empty means any one of the engine's tools.
    var tools: [String]
}

/// Everything that an engine offers besides tools.
struct EngineSurface: Codable, Equatable, Sendable {
    var prompts: [EngineOffer] = []
    var resources: [EngineOffer] = []
    var templates: [EngineOffer] = []
    /// Resources that can be read without being listed.
    var readRules: [EngineResourceRule] = []
    /// For each completion argument that the engine completes, the tool that a client needs.
    var completions: [String: String] = [:]
    var covered: [EngineCoverage] = []
    var retired: [EngineRetirement] = []

    init() {}

    /// A surface that an earlier build saved has no `retired` list.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        prompts = try values.decode([EngineOffer].self, forKey: .prompts)
        resources = try values.decode([EngineOffer].self, forKey: .resources)
        templates = try values.decode([EngineOffer].self, forKey: .templates)
        readRules = try values.decode([EngineResourceRule].self, forKey: .readRules)
        completions = try values.decode([String: String].self, forKey: .completions)
        covered = try values.decode([EngineCoverage].self, forKey: .covered)
        retired = try values.decodeIfPresent([EngineRetirement].self, forKey: .retired) ?? []
    }

    /// The tools that a client needs to read `uri`, or `nil` if the engine doesn't offer it.
    func requirement(forResource uri: String) -> [String]? {
        if let offer = resources.first(where: { $0.key == uri }) { return offer.tools }
        if let rule = readRules.first(where: { Self.matches(uri, rule: $0) }) { return [rule.tool] }
        // A client keeps a widget by the address it learned, and the address changes with the widget,
        // so an earlier address of an offered widget still reaches the engine, which serves the current one.
        if let family = Self.widgetFamily(uri),
            let offer = resources.first(where: { Self.widgetFamily($0.key) == family })
        {
            return offer.tools
        }
        return nil
    }

    /// A widget's address without the digest that changes with it: `ui://x/widget-0a1b2c3d4e5f.html` is `ui://x/widget`.
    static func widgetFamily(_ uri: String) -> String? {
        guard uri.hasPrefix("ui://"),
            let match = uri.firstMatch(of: /^(ui:\/\/[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+?)-[0-9a-f]{8,64}\.html$/)
        else { return nil }
        return String(match.1)
    }

    /// Whether `uri` is the rule's URI, or a plain path below its prefix.
    static func matches(_ uri: String, rule: EngineResourceRule) -> Bool {
        guard rule.uri.hasSuffix("/") else { return uri == rule.uri }
        guard uri.hasPrefix(rule.uri) else { return false }
        let rest = uri.dropFirst(rule.uri.count)
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-/"
        )
        return !rest.isEmpty && rest.count <= 256 && rest.unicodeScalars.allSatisfy(allowed.contains)
            && !rest.split(separator: "/", omittingEmptySubsequences: false)
                .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }
}

/// A request to the engine side of iMCP Helper.
struct EngineRequest: Codable, Equatable, Sendable {
    enum Operation: String, Codable, Sendable {
        case list
        case call
        case surface
        case getPrompt
        case readResource
        case complete
    }

    var operation: Operation
    var engine: String?
    var tool: String?
    var arguments: [String: Value]?
    /// The MCP parameters of a prompt, resource, or completion request.
    var params: [String: Value]?
}

struct EngineResponse: Codable, Equatable, Sendable {
    var tools: [EngineTool]?
    var result: EngineResult?
    var surface: EngineSurface?
    /// The MCP result of a prompt, resource, or completion request.
    var reply: Value?
    var error: String?
}

struct EngineError: LocalizedError, CustomStringConvertible, Equatable {
    let message: String

    init(_ message: String) { self.message = message }

    var description: String { message }
    var errorDescription: String? { message }
}
