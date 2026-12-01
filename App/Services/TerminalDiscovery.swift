import Foundation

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

    /// The commands of a suggestion that the person hasn't added yet.
    static func remainingTemplates(
        of suggestion: TerminalSuggestion,
        given added: [TerminalToolDefinition]
    ) -> [TerminalCatalogEntry.Template] {
        suggestion.entry.templates.filter { template in
            !added.contains { $0.name == template.name || $0.command == template.command }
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

extension TerminalService {
    /// Looks for a program the way that running it would.
    func locate(_ program: String) async -> String? {
        try? await resolve(program)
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
}
