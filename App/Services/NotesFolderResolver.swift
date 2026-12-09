import Foundation

/// Finds the folder that a tool argument names, among the folders of one account.
///
/// A folder can be named by its plain name at any depth ("Tattoos" for Personal/Tattoos), by a path
/// ("Personal/Tattoos"), and with or without the emoji or symbols its real name starts with
/// ("Links" for "🔖 Links"). The first rule in this order that finds exactly one folder decides:
///
/// 1. A name with no "/" that is the name of a top-level folder, ignoring case. Names that worked
///    before nested folders could be named keep working, even when a nested folder has the same name.
/// 2. The exact name or path (a path starts at the top of the account).
/// 3. The same, ignoring case, diacritics, and leading emoji, symbols, and spaces in each name.
/// 4. A path that matches the end of a folder's path, exactly and then with that looser comparison.
///
/// A rule that finds several folders refuses with their paths, so that nothing is moved or written
/// to a guess.
enum NotesFolderResolver {
    struct Entry: Equatable, Sendable {
        let id: String
        let name: String
        /// The id of the folder that holds this one; empty or not among the entries for a top-level folder.
        let parentID: String
    }

    enum Failure: Error, Equatable {
        case notFound
        case ambiguous([String])
    }

    /// The name without the emoji, symbols, punctuation, and spaces it starts with, folded for comparison.
    static func looseName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var scalars = Substring(trimmed).unicodeScalars
        while let first = scalars.first, !(first.properties.isAlphabetic || first.properties.numericType != nil) {
            scalars.removeFirst()
        }
        // A name made only of symbols is compared whole.
        let stripped = scalars.isEmpty ? trimmed : String(scalars)
        return stripped.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// The names from the top of the account down to `entry`.
    static func components(of entry: Entry, in entries: [Entry]) -> [String] {
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var names = [entry.name]
        var seen: Set<String> = [entry.id]
        var parent = entry.parentID
        while !parent.isEmpty, let next = byID[parent], seen.insert(next.id).inserted {
            names.insert(next.name, at: 0)
            parent = next.parentID
        }
        return names
    }

    /// The entry that `wanted` names; throws `Failure` when none or several do.
    static func resolve(_ wanted: [String], in entries: [Entry]) throws -> Entry {
        guard !wanted.isEmpty else { throw Failure.notFound }
        let ids = Set(entries.map(\.id))
        let paths = entries.map { (entry: $0, path: components(of: $0, in: entries)) }
        let isTop: (Entry) -> Bool = { $0.parentID.isEmpty || !ids.contains($0.parentID) }
        let looseWanted = wanted.map(looseName)

        var rules: [(Entry, [String]) -> Bool] = []
        if wanted.count == 1 {
            rules.append { entry, path in
                isTop(entry) && path[0].compare(wanted[0], options: .caseInsensitive) == .orderedSame
            }
        }
        rules.append { _, path in path == wanted || (wanted.count == 1 && path.last == wanted[0]) }
        rules.append { _, path in
            let loose = path.map(looseName)
            return loose == looseWanted || (wanted.count == 1 && loose.last == looseWanted[0])
        }
        if wanted.count > 1 {
            rules.append { _, path in path.count > wanted.count && Array(path.suffix(wanted.count)) == wanted }
            rules.append { _, path in
                path.count > wanted.count && Array(path.suffix(wanted.count)).map(looseName) == looseWanted
            }
        }
        for rule in rules {
            let hits = paths.filter { rule($0.entry, $0.path) }
            if hits.count == 1 { return hits[0].entry }
            if hits.count > 1 { throw Failure.ambiguous(hits.map { $0.path.joined(separator: "/") }.sorted()) }
        }
        throw Failure.notFound
    }

    /// The path of real folder names for `path`, found in the folders of `account` (the default account when nil).
    ///
    /// A folder that isn't found leaves the path as given, so the script's own "no folder" error, or the
    /// creation of the missing folders, follows. With `allowMissingLeaves`, the part of the path that does
    /// exist is replaced by its real names and the rest is kept, for a request that creates folders.
    static func resolvedPath(
        _ path: NotesFolderPath,
        account: String?,
        allowMissingLeaves: Bool = false,
        runner: any NotesScriptRunning
    ) async throws -> NotesFolderPath {
        guard !path.components.isEmpty else { return path }
        let fields = try await runner.run(
            NotesOrganizeScripts.source,
            calling: NotesOrganizeScripts.listFolders(account: account)
        )
        let entries = try NotesScriptFolder.list(from: fields).map {
            Entry(id: $0.id, name: $0.name, parentID: $0.parentID)
        }
        return try resolvedPath(path, in: entries, allowMissingLeaves: allowMissingLeaves)
    }

    /// The path components of the folder a reference names, found through the account's folder tree.
    static func components(
        forReference reference: NotesReference,
        account: String?,
        runner: any NotesScriptRunning,
        mapper: any NotesIDMapping
    ) async throws -> [String] {
        let resolved = try await mapper.resolve(reference, kind: .folder)
        let fields = try await runner.run(
            NotesOrganizeScripts.source,
            calling: NotesOrganizeScripts.listFolders(account: account)
        )
        let entries = try NotesScriptFolder.list(from: fields).map {
            Entry(id: $0.id, name: $0.name, parentID: $0.parentID)
        }
        guard let entry = entries.first(where: { $0.id == resolved.scriptID }) else {
            throw NotesWriteError.invalid(
                "no folder has the id \(reference.text); use notes_folders to find its path"
            )
        }
        return components(of: entry, in: entries)
    }

    static func resolvedPath(
        _ path: NotesFolderPath,
        in entries: [Entry],
        allowMissingLeaves: Bool = false
    ) throws -> NotesFolderPath {
        let lengths = allowMissingLeaves ? Array((1 ... path.components.count).reversed()) : [path.components.count]
        for length in lengths {
            let prefix = Array(path.components.prefix(length))
            do {
                let found = try resolve(prefix, in: entries)
                let real = components(of: found, in: entries)
                return NotesFolderPath(components: real + path.components.dropFirst(length))
            } catch Failure.ambiguous(let candidates) {
                throw NotesWriteError.invalid(
                    "\"\(prefix.joined(separator: "/"))\" matches more than one folder: "
                        + candidates.joined(separator: ", ") + ". Write the full path, or use the folder's id."
                )
            } catch Failure.notFound {
                continue
            }
        }
        return path
    }
}
