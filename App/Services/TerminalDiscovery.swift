import Foundation
import MCP
import os

/// A catalog tool that is installed on this Mac.
struct TerminalSuggestion: Equatable, Identifiable, Sendable {
    let entry: TerminalCatalogEntry
    /// Where iMCP Helper found the program.
    let path: String
    /// The first line that the program printed for its version, if it printed one.
    let version: String?

    var id: String { entry.id }
}

/// A command-line tool in the person's tool folders that the catalog has no commands for.
struct TerminalOtherTool: Equatable, Identifiable, Sendable {
    let name: String
    let path: String
    /// A script, not a compiled program.
    let isScript: Bool
    let version: String?

    var id: String { path }

    /// The command that adds it: the program and any arguments. The person's Terminal tool asks before each run.
    var command: String { "\(path) {args...}" }

    /// A name for the tool that clients accept, or nil when the program's name or path
    /// holds characters that would need quoting in a command line.
    var template: TerminalCatalogEntry.Template? {
        let name = TerminalToolDefinition.sanitizedName(name)
        let plain = { (text: String) in
            !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._+-".contains($0)) }
        }
        guard plain(path), !name.isEmpty, !TerminalToolDefinition.reservedNames.contains(name) else { return nil }
        return .init(
            name: name,
            title: self.name,
            summary: "Runs \(self.name) with the arguments that you give.",
            command: command
        )
    }
}

/// Finds which catalog tools are installed. It only looks and never adds anything.
enum TerminalDiscovery {
    /// Where the program is, or nil. In the app, iMCP Helper answers,
    /// since it searches the same folders that it runs programs from.
    typealias Locate = @Sendable (String) async -> String?
    /// The first line a program prints for its version, or nil when it fails.
    typealias Version = @Sendable (_ path: String, _ arguments: [String]) async -> String?

    static func discover(
        in catalog: [TerminalCatalogEntry] = TerminalCatalog.entries,
        locate: @escaping Locate,
        version: @escaping Version
    ) async -> [TerminalSuggestion] {
        await withTaskGroup(of: (Int, TerminalSuggestion?).self) { group in
            for (index, entry) in catalog.enumerated() {
                group.addTask {
                    guard let path = await locate(entry.program) else { return (index, nil) }
                    var found: String?
                    if !entry.versionArguments.isEmpty || entry.mustRunToCount {
                        found = await version(path, entry.versionArguments)
                        if found == nil, entry.mustRunToCount { return (index, nil) }
                    }
                    return (index, TerminalSuggestion(entry: entry, path: path, version: found))
                }
            }
            var results: [(Int, TerminalSuggestion)] = []
            for await (index, suggestion) in group {
                if let suggestion { results.append((index, suggestion)) }
            }
            // The catalog's order, not the order that answers came back.
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// Names of programs that are never run to read a version: they wait for input, stay running,
    /// or change things whatever they are asked.
    static let neverProbed: Set<String> = [
        "vi", "vim", "nvim", "view", "nano", "pico", "emacs", "less", "more", "most", "top", "htop", "btop", "watch",
        "tmux", "screen", "ranger", "mc", "ssh", "sshd", "ssh-agent", "mosh", "mosh-server", "telnet", "ftp", "sftp",
        "nc", "ncat", "socat", "yes", "reset", "clear", "tput", "launchctl", "reboot", "shutdown", "halt", "kill",
        "killall", "pkill", "rm", "rmdir", "dd", "mkfs", "diskutil", "caffeinate", "login", "passwd", "sleep", "say",
        "open", "osascript", "defaults", "tailscaled", "nginx", "httpd", "redis-server", "mysqld", "postgres",
    ]
    /// Name endings that mark a program that stays running or acts as soon as it starts.
    static let neverProbedSuffixes = ["d", "-server", "-daemon", "-agent", "-proxy", "-guard", "-launcher", "-watch"]
    /// The most version probes that run at once.
    static let probeConcurrency = 6

    /// Whether `--version` may be run to read a version. Only compiled programs, since a script can do anything,
    /// and never a name that is known to be interactive or to stay running.
    static func mayProbeVersion(name: String, isScript: Bool) -> Bool {
        let lower = name.lowercased()
        guard !isScript, !lower.hasPrefix("."), !neverProbed.contains(lower) else { return false }
        return !neverProbedSuffixes.contains { lower.hasSuffix($0) }
    }

    /// The listed programs that the catalog doesn't cover, with a version where it is safe to ask for one.
    static func others(
        from listed: [TerminalListedProgram],
        excluding found: [TerminalSuggestion],
        version: @escaping Version
    ) async -> [TerminalOtherTool] {
        let catalogNames = Set(TerminalCatalog.entries.map { ($0.program as NSString).lastPathComponent })
        let foundPaths = Set(found.map(\.path))
        let candidates = listed.filter { !catalogNames.contains($0.name) && !foundPaths.contains($0.path) }
        var versions = [String?](repeating: nil, count: candidates.count)
        await withTaskGroup(of: (Int, String?).self) { group in
            var next = 0
            func start() {
                guard next < candidates.count else { return }
                let index = next
                next += 1
                let program = candidates[index]
                group.addTask {
                    guard mayProbeVersion(name: program.name, isScript: program.isScript) else { return (index, nil) }
                    return (index, await version(program.path, ["--version"]))
                }
            }
            for _ in 0 ..< probeConcurrency { start() }
            for await (index, line) in group {
                versions[index] = line
                start()
            }
        }
        return zip(candidates, versions).map {
            TerminalOtherTool(name: $0.name, path: $0.path, isScript: $0.isScript, version: $1)
        }
    }

    /// Whether the tool is already added, by its name, its command, or the program that it runs.
    /// The tools whose name or path contains every word of the filter, ignoring case, in their order.
    /// A filter of only spaces keeps them all.
    static func matching(_ tools: [TerminalOtherTool], filter: String) -> [TerminalOtherTool] {
        let words = filter.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return tools }
        return tools.filter { tool in
            let text = "\(tool.name) \(tool.path)".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    static func isAdded(_ tool: TerminalOtherTool, given added: [TerminalToolDefinition]) -> Bool {
        added.contains {
            $0.programPath == tool.path || $0.command.hasPrefix(tool.path + " ") || $0.command == tool.path
        }
            || (tool.template.map { isAdded($0, given: added) } ?? false)
    }

    /// Whether a tool with this name or this command line is already added.
    static func isAdded(_ template: TerminalCatalogEntry.Template, given added: [TerminalToolDefinition]) -> Bool {
        added.contains { $0.name == template.name || $0.command == template.command }
    }

    /// Whether the program already has a tool: one that runs it, or one with its name.
    static func isAdded(_ suggestion: TerminalSuggestion, given added: [TerminalToolDefinition]) -> Bool {
        added.contains { definition in
            definition.name == suggestion.entry.toolName || definition.programKey == suggestion.path
                || definition.programKey == suggestion.entry.program
        }
    }

    /// The first non-empty line of a program's output, trimmed to a short length.
    static func versionLine(from output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        return line.map { String($0.prefix(80)) }
    }
}

/// What one scan of the Mac found.
struct TerminalScan: Equatable, Sendable {
    var suggestions: [TerminalSuggestion]
    /// Tools in the person's tool folders that the catalog has nothing for.
    var others: [TerminalOtherTool] = []
    var date: Date
    /// Programs that no earlier scan found, catalog programs and other tools alike.
    /// Empty for the first scan on this Mac.
    var newPrograms: Set<String>
}

/// The last scan, kept so that Settings and clients share one result,
/// and the programs that scans have found, so that a new one can be pointed out.
final class TerminalDiscoveryCache: @unchecked Sendable {
    static let seenKey = "terminalSeenPrograms"
    /// Kept apart, so that the first scan that lists other tools doesn't call every one of them new.
    static let seenOthersKey = "terminalSeenOtherTools"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var scan: TerminalScan?
    private var inflight: Task<TerminalScan, Error>?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var last: TerminalScan? { lock.withLock { scan } }

    /// The last scan unless `refresh` is set or there is none. Callers that ask while a scan runs share it.
    func scan(
        refresh: Bool,
        perform: @escaping @Sendable () async throws -> (suggestions: [TerminalSuggestion], others: [TerminalOtherTool])
    ) async throws -> (scan: TerminalScan, cached: Bool) {
        let (task, cached): (Task<TerminalScan, Error>, Bool) = lock.withLock {
            if let inflight { return (inflight, false) }
            if !refresh, let scan { return (Task { scan }, true) }
            let task = Task { [self] in
                do {
                    let found = try await perform()
                    return lock.withLock {
                        let result = record(found.suggestions, others: found.others)
                        scan = result
                        inflight = nil
                        return result
                    }
                } catch {
                    lock.withLock { inflight = nil }
                    throw error
                }
            }
            inflight = task
            return (task, false)
        }
        return (try await task.value, cached)
    }

    /// Call only with `lock` held.
    private func record(_ found: [TerminalSuggestion], others: [TerminalOtherTool]) -> TerminalScan {
        func fresh(_ ids: Set<String>, key: String) -> Set<String> {
            let seen = defaults.stringArray(forKey: key).map(Set.init)
            defaults.set(Array((seen ?? []).union(ids)).sorted(), forKey: key)
            return seen.map { ids.subtracting($0) } ?? []
        }
        let new = fresh(Set(found.map(\.id)), key: Self.seenKey)
            .union(fresh(Set(others.map(\.id)), key: Self.seenOthersKey))
        return TerminalScan(suggestions: found, others: others, date: Date(), newPrograms: new)
    }
}

extension TerminalService {
    /// The catalog tools that are installed. Without `refresh`, the last scan, if there is one.
    /// Throws when iMCP Helper can't be reached, so that "nothing found" never hides a broken setup.
    func discover(refresh: Bool = false) async throws -> (scan: TerminalScan, cached: Bool) {
        try await discoveryCache.scan(refresh: refresh) { [self] in try await scanMac() }
    }

    /// Runs the program once with fixed arguments to read its version.
    /// Nothing from a client is involved, and the program gets no extra macOS permissions.
    func versionLine(of path: String, arguments: [String], timeoutSeconds: Int = 10) async -> String? {
        let request = TerminalRequest(
            operation: .run,
            program: path,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds,
            inheritsPermissions: false
        )
        guard let response = try? await transport(request), let result = response.result,
            result.exitCode == 0, !result.timedOut
        else { return nil }
        return TerminalDiscovery.versionLine(from: result.output)
    }

    /// Looks in the background, for launch and for turning Terminal on. A failure shows on the next look.
    func scanInBackground() {
        Task { _ = try? await discover(refresh: true) }
    }

    private func scanMac() async throws -> (suggestions: [TerminalSuggestion], others: [TerminalOtherTool]) {
        let failures = OSAllocatedUnfairLock(initialState: [String]())
        let found = await TerminalDiscovery.discover(
            locate: { [self] program in
                do {
                    let response = try await transport(TerminalRequest(operation: .resolve, program: program))
                    return response.path
                } catch {
                    failures.withLock { $0.append("\(error)") }
                    return nil
                }
            },
            version: { [self] in await versionLine(of: $0, arguments: $1) }
        )
        // Every program failing to answer means iMCP Helper didn't, not that the Mac has none of them.
        if found.isEmpty, let message = failures.withLock({ $0 }).first,
            failures.withLock({ $0.count }) >= TerminalCatalog.entries.count
        {
            throw TerminalError("iMCP couldn't reach iMCP Helper to look for tools. \(message)")
        }
        // Other tools are a bonus: a Helper that can't list them still gives the catalog result.
        var listed: [TerminalListedProgram] = []
        if let response = try? await transport(TerminalRequest(operation: .list, program: "")) {
            listed = response.programs ?? []
        }
        let others = await TerminalDiscovery.others(from: listed, excluding: found) { [self] in
            await versionLine(of: $0, arguments: $1, timeoutSeconds: 3)
        }
        return (found, others)
    }

    /// What `terminal_discover` returns.
    static func discoverResult(scan: TerminalScan, cached: Bool, added: [TerminalToolDefinition]) -> Value {
        let found = Set(scan.suggestions.map(\.id))
        let programs: [Value] = scan.suggestions.map { suggestion in
            let definition = suggestion.entry.definition(programPath: suggestion.path)
            let uses: [Value] = suggestion.entry.templates.map { template in
                [
                    "title": .string(template.title),
                    "arguments": .string(TerminalCatalogEntry.usage(of: template.command)),
                    "runs_without_asking": .bool(definition.readOnlyCommands.contains(template.command)),
                ]
            }
            var program: [String: Value] = [
                "catalog_name": .string(suggestion.entry.toolName),
                "tool_name": .string(definition.toolName),
                "program": .string(suggestion.entry.program),
                "title": .string(suggestion.entry.title),
                "description": .string(suggestion.entry.summary),
                "path": .string(suggestion.path),
                "command": .string(definition.command),
                "is_new": .bool(scan.newPrograms.contains(suggestion.id)),
                "already_added": .bool(TerminalDiscovery.isAdded(suggestion, given: added)),
                "common_uses": .array(uses),
            ]
            if let version = suggestion.version { program["version"] = .string(version) }
            return .object(program)
        }
        let missing = TerminalCatalog.entries.filter { !found.contains($0.id) }.map { Value.string($0.program) }
        // Tools that the catalog has no commands for, each with a generic command to add.
        let others: [Value] = scan.others.map { tool in
            var other: [String: Value] = [
                "name": .string(tool.name),
                "path": .string(tool.path),
                "is_script": .bool(tool.isScript),
                "is_new": .bool(scan.newPrograms.contains(tool.id)),
                "already_added": .bool(TerminalDiscovery.isAdded(tool, given: added)),
                "command": .string(tool.command),
                "read_only": false,
            ]
            if let version = tool.version { other["version"] = .string(version) }
            if let template = tool.template {
                other["suggested_name"] = .string(template.name)
                other["description"] = .string(template.summary)
            }
            return .object(other)
        }
        return [
            "scanned_at": .string(scan.date.formatted(.iso8601)),
            "from_last_scan": .bool(cached),
            "found": .array(programs),
            "other_tools": .array(others),
            "not_found": .array(missing),
        ]
    }
}
