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

    /// Whether a tool with this name or this command line is already added.
    static func isAdded(_ template: TerminalCatalogEntry.Template, given added: [TerminalToolDefinition]) -> Bool {
        added.contains { $0.name == template.name || $0.command == template.command }
    }

    /// The commands of a suggestion that the person hasn't added yet.
    static func remainingTemplates(
        of suggestion: TerminalSuggestion,
        given added: [TerminalToolDefinition]
    ) -> [TerminalCatalogEntry.Template] {
        suggestion.entry.templates.filter { !isAdded($0, given: added) }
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
    var date: Date
    /// Programs that no earlier scan found. Empty for the first scan on this Mac.
    var newPrograms: Set<String>
}

/// The last scan, kept so that Settings and clients share one result,
/// and the programs that scans have found, so that a new one can be pointed out.
final class TerminalDiscoveryCache: @unchecked Sendable {
    static let seenKey = "terminalSeenPrograms"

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
        perform: @escaping @Sendable () async throws -> [TerminalSuggestion]
    ) async throws -> (scan: TerminalScan, cached: Bool) {
        let (task, cached): (Task<TerminalScan, Error>, Bool) = lock.withLock {
            if let inflight { return (inflight, false) }
            if !refresh, let scan { return (Task { scan }, true) }
            let task = Task { [self] in
                do {
                    let found = try await perform()
                    return lock.withLock {
                        let result = record(found)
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
    private func record(_ found: [TerminalSuggestion]) -> TerminalScan {
        let ids = Set(found.map(\.id))
        let seen = defaults.stringArray(forKey: Self.seenKey).map(Set.init)
        defaults.set(Array((seen ?? []).union(ids)).sorted(), forKey: Self.seenKey)
        return TerminalScan(suggestions: found, date: Date(), newPrograms: seen.map { ids.subtracting($0) } ?? [])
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
    func versionLine(of path: String, arguments: [String]) async -> String? {
        let request = TerminalRequest(
            operation: .run,
            program: path,
            arguments: arguments,
            timeoutSeconds: 10,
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

    private func scanMac() async throws -> [TerminalSuggestion] {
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
        return found
    }

    /// What `terminal_discover` returns.
    static func discoverResult(scan: TerminalScan, cached: Bool, added: [TerminalToolDefinition]) -> Value {
        let found = Set(scan.suggestions.map(\.id))
        let programs: [Value] = scan.suggestions.map { suggestion in
            let commands: [Value] = suggestion.entry.templates.map { template in
                [
                    "catalog_name": .string(template.name),
                    "tool_name": .string(TerminalToolDefinition.namePrefix + template.name),
                    "command": .string(template.command),
                    "description": .string(template.summary),
                    "read_only": .bool(template.isReadOnly),
                    "already_added": .bool(TerminalDiscovery.isAdded(template, given: added)),
                ]
            }
            var program: [String: Value] = [
                "program": .string(suggestion.entry.program),
                "title": .string(suggestion.entry.title),
                "path": .string(suggestion.path),
                "is_new": .bool(scan.newPrograms.contains(suggestion.id)),
                "commands": .array(commands),
            ]
            if let version = suggestion.version { program["version"] = .string(version) }
            return .object(program)
        }
        let missing = TerminalCatalog.entries.filter { !found.contains($0.id) }.map { Value.string($0.program) }
        return [
            "scanned_at": .string(scan.date.formatted(.iso8601)),
            "from_last_scan": .bool(cached),
            "found": .array(programs),
            "not_found": .array(missing),
        ]
    }
}
