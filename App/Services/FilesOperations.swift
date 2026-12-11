import Foundation
import MCP
import OSLog

private let log = Logger.service("files")

/// What the Files tools do to the file system, once a path has been resolved.
///
/// None of these checks a setting: the tools that change files check it before they call these.
enum FilesOperations {
    // MARK: - Reading

    private static func attributes(of url: URL) throws -> [FileAttributeKey: Any] {
        try FileManager.default.attributesOfItem(atPath: url.path)
    }

    private static func kind(of attributes: [FileAttributeKey: Any]) -> String {
        switch attributes[.type] as? FileAttributeType {
        case .typeRegular: return "file"
        case .typeDirectory: return "directory"
        case .typeSymbolicLink: return "symlink"
        default: return "other"
        }
    }

    private static func entry(path: String, name: String, info: stat?) -> Value {
        guard let info else {
            return ["path": .string(path), "name": .string(name), "type": "unreadable"]
        }
        var value: [String: Value] = [
            "name": .string(name),
            "path": .string(path),
            "type": .string(
                info.isRegularFile ? "file" : info.isDirectory ? "directory" : info.isSymbolicLink ? "symlink" : "other"
            ),
            "modified": .string(FilesDate.string(info.modified)),
        ]
        if info.isRegularFile { value["size"] = .int(Int(info.st_size)) }
        return .object(value)
    }

    static func list(
        _ directory: FilesAccess.Resolved,
        glob: String?,
        includeHidden: Bool,
        offset: Int,
        limit: Int
    ) throws -> Value {
        let folder = try FilesDirectory.open(
            directory.root,
            components: directory.canonicalComponents,
            displayPath: directory.displayPath
        )
        // The names are read through the descriptor, so a folder swapped for a link since the check isn't listed.
        let names = try folder.entryNames(displayPath: directory.displayPath)
            .filter { includeHidden || !$0.hasPrefix(".") }
            .filter { !FilesAccess.isPhotosLibraryName($0) }
            .filter { name in glob.map { FilesGlob.matches($0, name: name) } ?? true }
            // Names in a folder are unique, so a name is its own tie-breaker.
            .sorted(byLocalizedName: { $0 }, tieBreaker: { $0 })
        let page = FilesPaging.page(of: names, offset: offset, limit: limit)
        let entries = page.items.map { name in
            entry(
                path: directory.displayPath + "/" + name,
                name: name,
                info: try? folder.status(of: name, displayPath: directory.displayPath)
            )
        }
        return [
            "path": .string(directory.displayPath),
            "entries": .array(entries),
            "total": .int(names.count),
            "offset": .int(max(offset, 0)),
            "nextOffset": page.nextOffset.map { .int($0) } ?? .null,
        ]
    }

    /// Describes an item from its folder's descriptor, without following a link.
    ///
    /// - Parameters:
    ///   - item: The path followed to its target, which is what is described.
    ///   - linkItem: The same path not followed, which says whether the client's path is a link.
    static func stat(
        _ item: FilesAccess.Resolved,
        linkItem: FilesAccess.Resolved,
        includeHash: Bool
    ) throws -> Value {
        var info = Darwin.stat()
        var parent: FilesDirectory?
        // The canonical path is empty both for the shared root itself and for a
        // link that resolves to it (`isRoot` only looks at the path as written).
        if item.canonicalComponents.isEmpty {
            let folder = try FilesDirectory.open(item.root, components: [], displayPath: item.displayPath)
            guard fstat(folder.fd, &info) == 0 else { throw FilesError.posix(errno, item.displayPath) }
        } else {
            let folder = try FilesDirectory.openParent(of: item)
            guard let name = item.canonicalComponents.last,
                let found = try folder.status(of: name, displayPath: item.displayPath)
            else { throw FilesError.notFound(item.displayPath) }
            info = found
            parent = folder
        }
        var isSymlink = false
        if !linkItem.isRoot, let name = linkItem.canonicalComponents.last {
            let folder = try FilesDirectory.openParent(of: linkItem)
            isSymlink = try folder.status(of: name, displayPath: linkItem.displayPath)?.isSymbolicLink ?? false
        }

        let name = item.canonicalComponents.last ?? item.root.name
        var value: [String: Value] = [
            "name": .string(name),
            "path": .string(item.displayPath),
            "type": .string(
                info.isRegularFile ? "file" : info.isDirectory ? "directory" : info.isSymbolicLink ? "symlink" : "other"
            ),
            "isSymlink": .bool(isSymlink),
            "isHidden": .bool(name.hasPrefix(".")),
            "modified": .string(FilesDate.string(info.modified)),
            "created": .string(
                FilesDate.string(
                    Date(
                        timeIntervalSince1970: TimeInterval(info.st_birthtimespec.tv_sec)
                            + TimeInterval(info.st_birthtimespec.tv_nsec) / 1e9
                    )
                )
            ),
            "permissions": .string(String(info.st_mode & 0o7777, radix: 8)),
        ]
        if info.isRegularFile { value["size"] = .int(Int(info.st_size)) }
        if includeHash {
            guard info.isRegularFile, let parent else { throw FilesError.notAFile(item.displayPath) }
            let descriptor = try parent.openFile(name, flags: O_RDONLY, displayPath: item.displayPath)
            defer { close(descriptor) }
            var opened = Darwin.stat()
            guard fstat(descriptor, &opened) == 0 else { throw FilesError.posix(errno, item.displayPath) }
            value["sha256"] = .string(try FilesHash.sha256(descriptor: descriptor))
        }
        return .object(value)
    }

    enum ReadFormat: String, CaseIterable {
        case auto, text, base64
    }

    /// How the content of a write or append is given.
    enum WriteFormat: String, CaseIterable {
        case text, base64
    }

    /// The bytes that a write or append puts in the file, checked against the per-call limit.
    private static func payload(_ content: String, format: WriteFormat, tool: String) throws -> Data {
        let limit = FilesLimits.maximumWriteBytes
        let data: Data
        switch format {
        case .text:
            data = Data(content.utf8)
        case .base64:
            // Refuse before decoding, so a huge string never turns into a huge buffer.
            guard content.utf8.count <= (limit + 2) / 3 * 4 + 4 else {
                throw FilesError.tooLarge(
                    "The content is over the \(limit) bytes that one \(tool) takes. Send a smaller piece and append the rest."
                )
            }
            guard let decoded = Data(base64Encoded: content, options: .ignoreUnknownCharacters) else {
                throw FilesError.invalidArgument("content isn't valid base64")
            }
            data = decoded
        }
        guard data.count <= limit else {
            throw FilesError.tooLarge(
                "The content is \(data.count) bytes, over the \(limit) bytes that one \(tool) takes. Write the first part, then append the rest."
            )
        }
        return data
    }

    static func read(
        _ file: FilesAccess.Resolved,
        offset: Int,
        maxBytes: Int,
        format: ReadFormat
    ) throws -> Value {
        guard !file.isRoot, let name = file.canonicalComponents.last else {
            throw FilesError.notAFile(file.displayPath)
        }
        let parent = try FilesDirectory.openParent(of: file)
        let descriptor = try parent.openFile(name, flags: O_RDONLY, displayPath: file.displayPath)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = Darwin.stat()
        guard fstat(descriptor, &info) == 0 else { throw FilesError.posix(errno, file.displayPath) }
        guard info.isRegularFile else { throw FilesError.notAFile(file.displayPath) }
        let size = Int(info.st_size)

        let sample = try handle.read(upToCount: 8192) ?? Data()
        let detected = FilesText.detect(sample: sample, isWholeFile: size <= sample.count)

        var common: [String: Value] = [
            "path": .string(file.displayPath),
            "size": .int(size),
        ]
        common["modified"] = .string(FilesDate.string(info.modified))

        let asText: Bool
        switch format {
        case .auto: asText = detected != nil
        case .text:
            guard detected != nil else {
                throw FilesError.invalidArgument(
                    "\"\(file.displayPath)\" isn't text. Use format \"base64\" to read its bytes."
                )
            }
            asText = true
        case .base64: asText = false
        }

        if !asText {
            // A binary file that `auto` can't return whole is refused, not silently cut.
            if format == .auto, size > FilesLimits.maximumBinaryBytes {
                throw FilesError.binaryFile(
                    path: file.displayPath,
                    size: size,
                    limit: FilesLimits.maximumBinaryBytes
                )
            }
            let count = min(maxBytes, FilesLimits.maximumReadBytes)
            try handle.seek(toOffset: UInt64(min(offset, size)))
            let data = try handle.read(upToCount: count) ?? Data()
            let end = min(offset, size) + data.count
            common["format"] = "base64"
            common["content"] = .string(data.base64EncodedString())
            common["offset"] = .int(min(offset, size))
            common["bytesRead"] = .int(data.count)
            common["truncated"] = .bool(end < size)
            common["nextOffset"] = end < size ? .int(end) : .null
            return .object(common)
        }

        let (encoding, bomLength) = detected ?? (.utf8, 0)
        var start = min(offset, size)
        if offset == 0 { start = bomLength }
        if encoding != .utf8 && encoding != .windows1252 && offset > 0 {
            throw FilesError.invalidArgument(
                "\"\(file.displayPath)\" is \(encoding.rawValue) text, which can only be read from offset 0."
            )
        }
        try handle.seek(toOffset: UInt64(start))
        // A window holds at least one whole character, so that reading always moves forward.
        var data = try handle.read(upToCount: max(maxBytes, 4)) ?? Data()
        var end = start + data.count

        switch encoding {
        case .utf8:
            if start > 0 {
                // A window can start inside a character: skip what is left of it.
                let skip = FilesText.leadingContinuationLength(data)
                data = data.dropFirst(skip)
                start += skip
            }
            if end < size {
                let cut = FilesText.incompleteUTF8SuffixLength(data)
                data = data.dropLast(cut)
                end -= cut
            }
        case .utf16LittleEndian, .utf16BigEndian:
            if data.count % 2 == 1 {
                data = data.dropLast()
                end -= 1
            }
        case .windows1252:
            break
        }

        guard let text = String(data: Data(data), encoding: encoding.stringEncoding) else {
            throw FilesError.invalidArgument(
                "\"\(file.displayPath)\" has content that isn't valid \(encoding.rawValue). Use format \"base64\"."
            )
        }
        common["format"] = "text"
        common["encoding"] = .string(encoding.rawValue)
        common["content"] = .string(text)
        common["offset"] = .int(start)
        common["bytesRead"] = .int(end - start)
        let more = end < size
        common["truncated"] = .bool(more)
        common["nextOffset"] = more && (encoding == .utf8 || encoding == .windows1252) ? .int(end) : .null
        if more && !(encoding == .utf8 || encoding == .windows1252) {
            common["note"] = "Only the first part of this \(encoding.rawValue) file is returned."
        }
        return .object(common)
    }

    // MARK: - Searching

    /// What a search has found so far, and the limits that end it.
    private struct SearchState {
        var matches: [Value] = []
        var truncated = false
        var timedOut = false
        var scanned = 0
        var skipped = 0
        let limit: Int
        let deadline: Date
    }

    /// Searches shared folders without following a link.
    ///
    /// The walk reads each folder through a descriptor and opens each subfolder and file relative to its folder
    /// with `O_NOFOLLOW`, so an item swapped for a link while the search runs is skipped, never followed.
    /// - Parameter beforeOpening: Called with an item's name just before it is opened. Tests use it to swap items.
    static func search(
        in roots: [FilesAccess.Resolved],
        name: String?,
        content: String?,
        includeHidden: Bool,
        limit: Int,
        seconds: Double,
        now: () -> Date = Date.init,
        beforeOpening: (String) -> Void = { _ in }
    ) throws -> Value {
        var state = SearchState(limit: limit, deadline: now().addingTimeInterval(seconds))
        for root in roots {
            let folder = try FilesDirectory.open(
                root.root,
                components: root.canonicalComponents,
                displayPath: root.displayPath
            )
            walk(
                folder,
                displayPath: root.displayPath,
                name: name,
                content: content,
                includeHidden: includeHidden,
                now: now,
                beforeOpening: beforeOpening,
                state: &state
            )
            if state.truncated || state.timedOut { break }
        }
        // `skipped` counts the items that vanished and the files that couldn't be opened or read
        // during the walk. It is reported once here, rather than logged per item.
        if state.skipped > 0 {
            log.warning(
                "Search skipped \(state.skipped, privacy: .public) item(s) that vanished or couldn't be opened"
            )
        }
        return [
            "matches": .array(state.matches),
            "truncated": .bool(state.truncated),
            "timedOut": .bool(state.timedOut),
            "scanned": .int(state.scanned),
        ]
    }

    private static func walk(
        _ folder: FilesDirectory,
        displayPath: String,
        name query: String?,
        content: String?,
        includeHidden: Bool,
        now: () -> Date,
        beforeOpening: (String) -> Void,
        state: inout SearchState
    ) {
        let names: [String]
        do {
            names = try folder.entryNames(displayPath: displayPath)
        } catch {
            log.error(
                "Couldn't list the folder \"\(displayPath, privacy: .private)\": \(error.localizedDescription, privacy: .private)"
            )
            return
        }
        for name in names.sorted() {
            if state.truncated || state.timedOut { return }
            if now() > state.deadline || Task.isCancelled {
                state.timedOut = true
                return
            }
            if !includeHidden, name.hasPrefix(".") { continue }
            if FilesAccess.isPhotosLibraryName(name) { continue }
            guard let info = try? folder.status(of: name, displayPath: displayPath) else {
                state.skipped += 1
                continue
            }
            state.scanned += 1
            let itemPath = displayPath + "/" + name
            let isDirectory = info.isDirectory
            let isSymlink = info.isSymbolicLink

            if query.map({ FilesGlob.nameMatches($0, name: name) }) ?? true {
                if let content {
                    // Content is searched in files only, and never through a symbolic link.
                    if info.isRegularFile {
                        beforeOpening(name)
                        // The closure reads a copy of the deadline: capturing `state` itself
                        // would overlap the `&state` inout access in the same call.
                        let deadline = state.deadline
                        let found = lines(
                            in: folder,
                            named: name,
                            containing: content,
                            maxHits: state.limit - state.matches.count + 1,
                            shouldStop: { now() > deadline || Task.isCancelled },
                            state: &state
                        )
                        for hit in found.hits {
                            if state.matches.count >= state.limit {
                                state.truncated = true
                                return
                            }
                            state.matches.append([
                                "path": .string(itemPath),
                                "line": .int(hit.line),
                                "text": .string(hit.text),
                            ])
                        }
                        if !found.completed {
                            state.timedOut = true
                            return
                        }
                    }
                } else {
                    if state.matches.count >= state.limit {
                        state.truncated = true
                        return
                    }
                    state.matches.append([
                        "path": .string(itemPath),
                        "type": .string(isSymlink ? "symlink" : isDirectory ? "directory" : "file"),
                    ])
                }
            }

            if isDirectory {
                beforeOpening(name)
                // A folder that became a link, or can't be opened, is skipped.
                guard let child = try? folder.child(name, displayPath: itemPath) else {
                    state.skipped += 1
                    continue
                }
                walk(
                    child,
                    displayPath: itemPath,
                    name: query,
                    content: content,
                    includeHidden: includeHidden,
                    now: now,
                    beforeOpening: beforeOpening,
                    state: &state
                )
            }
        }
    }

    /// The lines of a text file that contain `needle`, ignoring case, read from a descriptor opened without
    /// following links. The file is read in pieces, so its size doesn't matter. Binary files and files that
    /// aren't UTF-8 or Windows text have none.
    /// - Parameters:
    ///   - maxHits: Reading stops once this many lines have matched.
    ///   - shouldStop: Asked between pieces. If it says yes, `completed` is false and the file was not read to its end.
    ///   - state: The search in progress. A file that can't be opened or read adds one to its `skipped` count.
    private static func lines(
        in folder: FilesDirectory,
        named name: String,
        containing needle: String,
        maxHits: Int = .max,
        shouldStop: () -> Bool = { false },
        state: inout SearchState
    ) -> (hits: [(line: Int, text: String)], completed: Bool) {
        guard let descriptor = try? folder.openFile(name, flags: O_RDONLY | O_NONBLOCK, displayPath: name) else {
            state.skipped += 1
            return ([], true)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = Darwin.stat()
        guard fstat(descriptor, &info) == 0 else {
            state.skipped += 1
            return ([], true)
        }
        // `openFile` already refused anything that isn't a regular file, so this is only a backstop.
        guard info.isRegularFile else { return ([], true) }
        let sample: Data
        do {
            // Nil at the end of an empty file is not a failure: it is a sample of no bytes.
            sample = try handle.read(upToCount: 8192) ?? Data()
        } catch {
            state.skipped += 1
            return ([], true)
        }
        guard let detected = FilesText.detect(sample: sample, isWholeFile: Int(info.st_size) <= sample.count),
            detected.encoding == .utf8 || detected.encoding == .windows1252
        else { return ([], true) }

        var scanner = FilesLineScanner(needle: needle, encoding: detected.encoding.stringEncoding)
        var piece: Data? = sample.dropFirst(detected.bomLength)
        while let data = piece, !data.isEmpty {
            scanner.feed(data)
            if scanner.hits.count >= maxHits { return (scanner.hits, true) }
            if shouldStop() { return (scanner.hits, false) }
            do {
                piece = try autoreleasepool { () throws -> Data? in
                    try handle.read(upToCount: FilesLimits.streamChunkBytes)
                }
            } catch {
                // A failed read ends this file, counted once here. Nil is the end of the file, not a failure.
                state.skipped += 1
                piece = nil
            }
        }
        scanner.finish()
        return (scanner.hits, true)
    }

    // MARK: - Changing

    /// What a client says the file looked like when it read it.
    struct Precondition: Equatable {
        var modified: Date?
        var sha256: String?

        var isEmpty: Bool { modified == nil && sha256 == nil }
    }

    /// Writes a file that is new, or that is unchanged since the client read it.
    ///
    /// An existing file is replaced only if the client says what it read (`precondition`)
    /// or that it doesn't mind losing the content (`overwrite`).
    /// The file that is replaced goes to the Trash as "<name> (replaced <time>)", from which the person can put it
    /// back. If the Trash refuses it, it stays next to the file under that name. It is never deleted.
    ///
    /// The folder that holds the file is opened without following links,
    /// a new file is created exclusively, and an existing one is replaced by swapping a new file in for it,
    /// so a link put in the path after it was checked is never written through.
    /// The swap replaces only the file that was checked: see ``replace(_:with:in:checked:requireUnchanged:displayPath:)``.
    /// - Parameters:
    ///   - beforeReplace: Called once the new content is ready, just before the swap.
    ///     Tests use it to change the file after the check.
    ///   - moveToTrash: Trashes the replaced file. Tests replace it to make the Trash fail.
    static func write(
        _ file: FilesAccess.Resolved,
        content: String,
        format: WriteFormat = .text,
        overwrite: Bool,
        precondition: Precondition,
        beforeReplace: () -> Void = {},
        moveToTrash: TrashEntry = FilesOperations.trashEntry
    ) throws -> Value {
        guard !file.isRoot, let name = file.canonicalComponents.last else {
            throw FilesError.notAFile(file.displayPath)
        }
        let data = try payload(content, format: format, tool: "write")
        let parent = try FilesDirectory.openParent(of: file)
        var replaced: [String: Value] = [:]

        let existing = try parent.status(of: name, displayPath: file.displayPath)
        if let existing {
            if existing.isSymbolicLink { throw FilesError.changedWhileWorking(file.displayPath) }
            guard existing.isRegularFile else { throw FilesError.notAFile(file.displayPath) }

            let reading = try parent.openFile(name, flags: O_RDONLY, displayPath: file.displayPath)
            defer { close(reading) }
            var info = Darwin.stat()
            guard fstat(reading, &info) == 0 else { throw FilesError.posix(errno, file.displayPath) }
            try check(
                precondition,
                displayPath: file.displayPath,
                modified: info.modified,
                hash: { try FilesHash.sha256(descriptor: reading) }
            )
            if precondition.isEmpty && !overwrite {
                throw FilesError.alreadyExists(file.displayPath)
            }

            // Keep the name as the file system spells it, so a request in another case doesn't rename the file.
            let diskName = URL(
                fileURLWithPath: try parent.onDiskPath(of: name, displayPath: file.displayPath)
            ).lastPathComponent

            let temporary = ".imcp-\(UUID().uuidString).tmp"
            let output = try parent.openFile(
                temporary,
                flags: O_WRONLY | O_CREAT | O_EXCL,
                mode: info.st_mode & 0o7777,
                displayPath: file.displayPath
            )
            // Close the descriptor on every path out, including a write that
            // throws halfway through.
            var outputIsOpen = true
            defer {
                if outputIsOpen { close(output) }
            }
            do {
                try writeAll(data, to: output, displayPath: file.displayPath)
                // Carry over the extended attributes (Finder tags among them), the ACL, and the mode.
                // Not COPYFILE_STAT: the new content must get a new modification date.
                guard fcopyfile(reading, output, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0 else {
                    throw FilesError.posix(errno, file.displayPath)
                }
                fchmod(output, info.st_mode & 0o7777)
                fsync(output)
                close(output)
                outputIsOpen = false
            } catch {
                unlinkat(parent.fd, temporary, 0)
                throw error
            }
            beforeReplace()
            replaced = try replace(
                diskName,
                with: temporary,
                in: parent,
                checked: info,
                requireUnchanged: !precondition.isEmpty,
                displayPath: file.displayPath,
                moveToTrash: moveToTrash
            )
        } else {
            guard precondition.isEmpty else {
                throw FilesError.changedSinceRead(
                    "\"\(file.displayPath)\" no longer exists, so it can't be replaced as you read it. Write it without expectedModified or expectedSha256 to create it."
                )
            }
            let output = try parent.openFile(
                name,
                flags: O_WRONLY | O_CREAT | O_EXCL,
                displayPath: file.displayPath
            )
            var outputIsOpen = true
            defer {
                if outputIsOpen { close(output) }
            }
            do {
                try writeAll(data, to: output, displayPath: file.displayPath)
                fsync(output)
                close(output)
                outputIsOpen = false
            } catch {
                unlinkat(parent.fd, name, 0)
                throw error
            }
        }
        return try changeResult(
            file,
            in: parent,
            extra: replaced.merging([
                "created": .bool(existing == nil),
                "bytesWritten": .int(data.count),
                "sha256": .string(FilesHash.sha256(of: data)),
            ]) { _, new in new }
        )
    }

    /// Throws unless the file is as the precondition says it was.
    static func check(
        _ precondition: Precondition,
        displayPath: String,
        modified actual: Date,
        hash: () throws -> String
    ) throws {
        if let expected = precondition.modified {
            guard FilesDate.sameMillisecond(expected, actual) else {
                throw FilesError.changedSinceRead(
                    "\"\(displayPath)\" changed since you read it: it was modified \(FilesDate.string(actual)), not \(FilesDate.string(expected)). Read it again before writing."
                )
            }
        }
        if let expected = precondition.sha256 {
            guard try hash() == expected.lowercased() else {
                throw FilesError.changedSinceRead(
                    "\"\(displayPath)\" changed since you read it: its content no longer has the SHA-256 that you passed. Read it again before writing."
                )
            }
        }
    }

    /// Puts the file named `temporary` at `name`, but only in place of the file that was checked,
    /// and sends the file that it replaces to the Trash.
    ///
    /// A rename over `name` would replace whatever is there by then, including a file that another
    /// process put in its place after the check. So the two are swapped (`RENAME_SWAP`), which is atomic,
    /// and the item that comes out must be the checked file (same device and inode, and with
    /// `requireUnchanged`, the same size and modification time). If it isn't, it is swapped back, the new
    /// content is removed, and the write is refused. If it is, it goes to the Trash (``setAsideReplaced``).
    ///
    /// A volume that can't swap (some network and FAT volumes) gets the same check, then the old file is moved
    /// aside and to the Trash, and only then is the new file renamed into place. That leaves a much smaller
    /// window, and the name is briefly empty.
    /// - Returns: Where the replaced file went, for the tool's result.
    static func replace(
        _ name: String,
        with temporary: String,
        in parent: FilesDirectory,
        checked: stat,
        requireUnchanged: Bool,
        displayPath: String,
        moveToTrash: TrashEntry = FilesOperations.trashEntry
    ) throws -> [String: Value] {
        func isChecked(_ other: stat) -> Bool {
            guard other.st_dev == checked.st_dev, other.st_ino == checked.st_ino else { return false }
            guard requireUnchanged else { return true }
            return other.st_size == checked.st_size
                && other.st_mtimespec.tv_sec == checked.st_mtimespec.tv_sec
                && other.st_mtimespec.tv_nsec == checked.st_mtimespec.tv_nsec
        }
        let changed = FilesError.changedSinceRead(
            "\"\(displayPath)\" was replaced or changed by something else while iMCP+ wrote it. Nothing was changed. Read it again before writing."
        )

        if renameatx_np(parent.fd, temporary, parent.fd, name, UInt32(RENAME_SWAP)) == 0 {
            // `temporary` now names what was at `name`, and `name` holds the new content.
            var swappedOut = Darwin.stat()
            if fstatat(parent.fd, temporary, &swappedOut, AT_SYMLINK_NOFOLLOW) == 0, isChecked(swappedOut) {
                return setAsideReplaced(
                    temporary,
                    in: parent,
                    originalName: name,
                    checked: checked,
                    displayPath: displayPath,
                    moveToTrash: moveToTrash
                )
            }
            // Something else was at the name. Put it back, and drop the new content.
            guard renameatx_np(parent.fd, temporary, parent.fd, name, UInt32(RENAME_SWAP)) == 0 else {
                throw FilesError.changedSinceRead(
                    "\"\(displayPath)\" was replaced by something else while iMCP+ wrote it, and putting that item back failed: \(String(cString: strerror(errno))). The new content is at \"\(displayPath)\" and the other item is named \"\(temporary)\" in the same folder."
                )
            }
            unlinkat(parent.fd, temporary, 0)
            throw changed
        }

        let code = errno
        guard code == ENOTSUP || code == EINVAL else {
            unlinkat(parent.fd, temporary, 0)
            // ENOENT: the file was removed after the check.
            throw code == ENOENT ? changed : FilesError.posix(code, displayPath)
        }
        var current = Darwin.stat()
        guard fstatat(parent.fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0, isChecked(current) else {
            unlinkat(parent.fd, temporary, 0)
            throw changed
        }
        // Without a swap, the old file is moved aside first, so the rename below can't replace it.
        guard let aside = moveAside(name, in: parent, originalName: name) else {
            let code = errno
            unlinkat(parent.fd, temporary, 0)
            throw FilesError.posix(code, displayPath)
        }
        var movedAside = Darwin.stat()
        guard fstatat(parent.fd, aside, &movedAside, AT_SYMLINK_NOFOLLOW) == 0, isChecked(movedAside) else {
            // Something else was put at the name after the check. Put it back.
            renameatx_np(parent.fd, aside, parent.fd, name, UInt32(RENAME_EXCL))
            unlinkat(parent.fd, temporary, 0)
            throw changed
        }
        let result = setAsideReplaced(
            aside,
            in: parent,
            originalName: name,
            checked: checked,
            displayPath: displayPath,
            moveToTrash: moveToTrash
        )
        var placed = renameatx_np(parent.fd, temporary, parent.fd, name, UInt32(RENAME_EXCL)) == 0
        if !placed, errno == ENOTSUP || errno == EINVAL, (try? parent.status(of: name, displayPath: displayPath)) == nil
        {
            placed = renameat(parent.fd, temporary, parent.fd, name) == 0
        }
        guard placed else {
            let reason = String(cString: strerror(errno))
            unlinkat(parent.fd, temporary, 0)
            let place =
                result["replacedItemInTrash"]?.stringValue.map { "is in the Trash at \"\($0)\"" }
                ?? result["replacedItemKeptAt"]?.stringValue.map { "is at \"\($0)\"" }
                ?? "may be in the Trash"
            throw FilesError.changedSinceRead(
                "\"\(displayPath)\" couldn't be written (\(reason)). The file that was there \(place). Nothing else was changed."
            )
        }
        return result
    }

    /// A name for a replaced file that says what it was and when: "notes (replaced 2026-12-02 10.15.30).txt".
    /// Colons are left out of the time because Finder shows them as slashes.
    static func replacedName(for name: String, at date: Date, attempt: Int = 1) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let suffix = " (replaced \(formatter.string(from: date))\(attempt > 1 ? " \(attempt)" : ""))"
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let tail = ext.isEmpty ? suffix : suffix + "." + ext
        // A name holds at most 255 bytes: shorten the base, by whole characters, to make room.
        var head = base
        while !head.isEmpty, head.utf8.count + tail.utf8.count > 255 { head.removeLast() }
        return head + tail
    }

    /// Renames `entry` to a free "replaced" name next to it, never over another item, and returns that name,
    /// or nil if it couldn't be renamed (errno says why).
    private static func moveAside(_ entry: String, in parent: FilesDirectory, originalName: String) -> String? {
        let now = Date()
        for attempt in 1 ... 20 {
            let candidate = replacedName(for: originalName, at: now, attempt: attempt)
            if renameatx_np(parent.fd, entry, parent.fd, candidate, UInt32(RENAME_EXCL)) == 0 { return candidate }
            if errno == EEXIST { continue }
            // A volume without RENAME_EXCL: rename only to a name that is free.
            guard errno == ENOTSUP || errno == EINVAL else { return nil }
            var info = Darwin.stat()
            if fstatat(parent.fd, candidate, &info, AT_SYMLINK_NOFOLLOW) == 0 { continue }
            return renameat(parent.fd, entry, parent.fd, candidate) == 0 ? candidate : nil
        }
        errno = EEXIST
        return nil
    }

    /// Sends the file that a write replaced, now named `entry` in `parent`, to the Trash, under a name that says
    /// what it was. If the Trash refuses it, it stays next to the file. It is never deleted.
    /// - Returns: `replacedItemInTrash` with its place in the Trash, or `replacedItemKeptAt` and a note.
    static func setAsideReplaced(
        _ entry: String,
        in parent: FilesDirectory,
        originalName: String,
        checked: stat,
        displayPath: String,
        moveToTrash: TrashEntry
    ) -> [String: Value] {
        let folder = (displayPath as NSString).deletingLastPathComponent
        // Give it a name that says what it is before it goes anywhere. The temporary name is the fallback.
        let named =
            entry.hasPrefix(".imcp-") ? (moveAside(entry, in: parent, originalName: originalName) ?? entry) : entry
        do {
            let trashed = try moveToTrash(named, parent, folder + "/" + named, checked)
            return ["replacedItemInTrash": .string(abbreviatingHome(trashed))]
        } catch {
            var info = Darwin.stat()
            let stillHere =
                fstatat(parent.fd, named, &info, AT_SYMLINK_NOFOLLOW) == 0
                && info.st_dev == checked.st_dev && info.st_ino == checked.st_ino
            guard stillHere else {
                return [
                    "replacedItemNote": .string(
                        "The file that was replaced was moved, but iMCP+ couldn't confirm that it reached the Trash: \(error.localizedDescription)"
                    )
                ]
            }
            return [
                "replacedItemKeptAt": .string(folder + "/" + named),
                "replacedItemNote": .string(
                    "The file that was replaced couldn't be moved to the Trash (\(error.localizedDescription)), so it was kept next to the file. Nothing was deleted."
                ),
            ]
        }
    }

    /// `path` with the account's home folder written as `~`.
    private static func abbreviatingHome(_ path: String) -> String {
        guard let pointer = getpwuid(getuid())?.pointee.pw_dir else { return path }
        let home = String(cString: pointer)
        for prefix in [FilesAccess.realPath(home) ?? home, home] where path.hasPrefix(prefix + "/") {
            return "~" + String(path.dropFirst(prefix.count))
        }
        return path
    }

    static func append(
        _ file: FilesAccess.Resolved,
        content: String,
        format: WriteFormat = .text,
        createIfMissing: Bool,
        expectedSize: Int? = nil
    ) throws -> Value {
        guard !file.isRoot, let name = file.canonicalComponents.last else {
            throw FilesError.notAFile(file.displayPath)
        }
        let data = try payload(content, format: format, tool: "append")
        if let expectedSize, expectedSize < 0 {
            throw FilesError.invalidArgument("expectedSize can't be negative")
        }
        let parent = try FilesDirectory.openParent(of: file)
        let existing = try parent.status(of: name, displayPath: file.displayPath)
        if existing == nil, !createIfMissing {
            throw FilesError.notFound(file.displayPath + " (pass createIfMissing to create it)")
        }
        if existing == nil, let expectedSize, expectedSize != 0 {
            throw FilesError.changedSinceRead(
                "\"\(file.displayPath)\" doesn't exist, so its size is 0, not \(expectedSize). Nothing was appended."
            )
        }
        let output = try parent.openFile(
            name,
            flags: O_WRONLY | O_APPEND | (createIfMissing ? O_CREAT : 0),
            displayPath: file.displayPath
        )
        defer { close(output) }
        var info = Darwin.stat()
        guard fstat(output, &info) == 0, info.isRegularFile else { throw FilesError.notAFile(file.displayPath) }
        guard info.st_nlink <= 1 else { throw FilesError.hardLinked(file.displayPath) }
        // Two appends to the same file must not interleave between the size check and the write.
        flock(output, LOCK_EX)
        defer { flock(output, LOCK_UN) }
        guard fstat(output, &info) == 0 else { throw FilesError.posix(errno, file.displayPath) }
        if let expectedSize, Int(info.st_size) != expectedSize {
            throw FilesError.changedSinceRead(
                "\"\(file.displayPath)\" is \(info.st_size) bytes, not the \(expectedSize) bytes that you expected. Nothing was appended. If your last append reported success for this piece, don't send it again."
            )
        }
        do {
            try writeAll(data, to: output, displayPath: file.displayPath)
        } catch {
            // Don't leave half a piece behind, so that the same piece can be sent again.
            ftruncate(output, info.st_size)
            throw error
        }
        fsync(output)
        return try changeResult(
            file,
            in: parent,
            extra: [
                "created": .bool(existing == nil),
                "bytesAppended": .int(data.count),
                "sha256OfAppended": .string(FilesHash.sha256(of: data)),
            ]
        )
    }

    static func makeDirectory(_ directory: FilesAccess.Resolved) throws -> Value {
        func open(create: Bool) throws -> FilesDirectory {
            try FilesDirectory.open(
                directory.root,
                components: directory.canonicalComponents,
                displayPath: directory.displayPath,
                create: create
            )
        }
        do {
            _ = try open(create: false)
            return ["path": .string(directory.displayPath), "created": false]
        } catch FilesError.notFound {
            _ = try open(create: true)
            return ["path": .string(directory.displayPath), "created": true]
        } catch FilesError.notADirectory {
            throw FilesError.alreadyExists(directory.displayPath + " (a file)")
        }
    }

    /// Moves or renames an item, never replacing one that is already there.
    static func move(_ source: FilesAccess.Resolved, to destination: FilesAccess.Resolved) throws -> Value {
        guard !source.isRoot, let sourceName = source.canonicalComponents.last else {
            throw FilesError.invalidPath("a shared folder can't be moved: remove it in iMCP+'s Files settings")
        }
        guard !destination.isRoot, let destinationName = destination.canonicalComponents.last else {
            throw FilesError.alreadyExists(destination.displayPath)
        }
        let sourceParent = try FilesDirectory.openParent(of: source)
        let destinationParent = try FilesDirectory.openParent(of: destination)
        guard let info = try sourceParent.status(of: sourceName, displayPath: source.displayPath) else {
            throw FilesError.notFound(source.displayPath)
        }
        // The final component is never opened as a folder, so check where it is on disk:
        // the client's spelling of a Photos library's name can differ from the file system's.
        let onDisk = try sourceParent.onDiskPath(of: sourceName, displayPath: source.displayPath)
        guard !FilesAccess.isInsidePhotosLibrary(URL(fileURLWithPath: onDisk)) else {
            throw FilesError.photosLibrary(source.displayPath)
        }
        if info.isDirectory, destination.url.pathComponents.starts(with: source.url.pathComponents) {
            throw FilesError.invalidPath("\"\(source.displayPath)\" can't be moved into itself")
        }
        // RENAME_EXCL fails, atomically, if the destination exists.
        guard
            renameatx_np(
                sourceParent.fd,
                sourceName,
                destinationParent.fd,
                destinationName,
                UInt32(RENAME_EXCL)
            ) == 0
        else { throw FilesError.posix(errno, destination.displayPath) }
        return [
            "from": .string(source.displayPath),
            "to": .string(destination.displayPath),
        ]
    }

    /// Copies a file inside the shared folders, without its bytes passing through the client.
    ///
    /// On APFS the copy is a clone: it is instant and takes no space until one of the two changes.
    /// Where a clone isn't possible, the content is copied in pieces by the system.
    /// The destination is created exclusively, so nothing is ever replaced, and a copy that fails is removed.
    /// A link at the source is followed, and its target must be inside a shared folder.
    /// A folder is copied with everything in it: see ``copyFolder(_:named:in:to:named:in:roots:allowClone:maximumEntries:space:beforeCopying:)``.
    ///
    /// A full copy (not a clone) is refused unless the destination volume keeps a margin free after it:
    /// see ``spaceMargin(total:)``.
    /// - Parameters:
    ///   - roots: The shared folders, which a link inside a copied folder must point into. Nil means the source's
    ///     and the destination's.
    ///   - allowClone: False skips the clone. Tests use it to reach the full copy on APFS.
    ///   - maximumEntries: The most items that a folder copy takes. Tests lower it.
    ///   - space: Reads the free and total space of the destination's volume. Tests replace it.
    ///   - beforeCopying: Called with an item's name after a folder copy checked what it is, just before it is copied.
    ///     Tests use it to swap items.
    static func copy(
        _ source: FilesAccess.Resolved,
        to destination: FilesAccess.Resolved,
        roots: [FilesRoot]? = nil,
        allowClone: Bool = true,
        maximumEntries: Int = FilesLimits.maximumCopyEntries,
        space: (FilesDirectory) -> VolumeSpace? = FilesOperations.volumeSpace(of:),
        beforeCopying: (String) -> Void = { _ in }
    ) throws -> Value {
        guard !source.isRoot, let sourceName = source.canonicalComponents.last else {
            throw FilesError.invalidPath(
                "\"\(source.displayPath)\" is a shared folder, which can't be copied as a whole. Copy a folder inside it."
            )
        }
        guard !destination.isRoot, let destinationName = destination.canonicalComponents.last else {
            throw FilesError.alreadyExists(destination.displayPath)
        }
        let sourceParent = try FilesDirectory.openParent(of: source)
        let destinationParent = try FilesDirectory.openParent(of: destination)
        if let found = try sourceParent.status(of: sourceName, displayPath: source.displayPath), found.isDirectory {
            return try copyFolder(
                source,
                named: sourceName,
                in: sourceParent,
                to: destination,
                named: destinationName,
                in: destinationParent,
                roots: roots ?? (source.root == destination.root ? [source.root] : [source.root, destination.root]),
                allowClone: allowClone,
                maximumEntries: maximumEntries,
                space: space,
                beforeCopying: beforeCopying
            )
        }
        let input = try sourceParent.openFile(sourceName, flags: O_RDONLY, displayPath: source.displayPath)
        defer { close(input) }
        var info = Darwin.stat()
        guard fstat(input, &info) == 0 else { throw FilesError.posix(errno, source.displayPath) }
        // The client's spelling of a Photos library's name can differ from the file system's.
        var opened = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(input, F_GETPATH, &opened) == 0 else { throw FilesError.changedWhileWorking(source.displayPath) }
        guard !FilesAccess.isInsidePhotosLibrary(URL(fileURLWithPath: String(cString: opened))) else {
            throw FilesError.photosLibrary(source.displayPath)
        }

        var cloned = allowClone
        if !allowClone || fclonefileat(input, destinationParent.fd, destinationName, 0) != 0 {
            if allowClone {
                let code = errno
                // EEXIST is final. Anything else (another volume, a file system without clones) falls back to a copy.
                if code == EEXIST { throw FilesError.alreadyExists(destination.displayPath) }
                guard code == ENOTSUP || code == EXDEV || code == EINVAL || code == ENOTTY else {
                    throw FilesError.posix(code, destination.displayPath)
                }
            }
            cloned = false
            // A clone takes no space, so only a full copy is checked. Space that can't be read isn't a reason to refuse.
            if let space = space(destinationParent) {
                let needed = Int64(info.st_size) + spaceMargin(total: space.total)
                guard space.available >= needed else {
                    throw FilesError.notEnoughSpace(
                        path: destination.displayPath,
                        needed: needed,
                        available: space.available
                    )
                }
            }
            let output = try destinationParent.openFile(
                destinationName,
                flags: O_WRONLY | O_CREAT | O_EXCL,
                mode: info.st_mode & 0o7777,
                displayPath: destination.displayPath
            )
            var outputIsOpen = true
            defer {
                if outputIsOpen { close(output) }
            }
            do {
                guard
                    fcopyfile(
                        input,
                        output,
                        nil,
                        copyfile_flags_t(COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_ACL)
                    ) == 0
                else { throw FilesError.posix(errno, destination.displayPath) }
                fchmod(output, info.st_mode & 0o7777)
                fsync(output)
                close(output)
                outputIsOpen = false
            } catch {
                unlinkat(destinationParent.fd, destinationName, 0)
                throw error
            }
        }
        return try changeResult(
            destination,
            in: destinationParent,
            extra: [
                "from": .string(source.displayPath),
                "to": .string(destination.displayPath),
                "cloned": .bool(cloned),
            ]
        )
    }

    // MARK: - Copying folders

    /// What a look through a folder found, before anything is copied.
    struct FolderSurvey: Equatable {
        var files = 0
        var folders = 0
        var bytes: Int64 = 0
        /// Symbolic links and items that are neither files nor folders. A tree with any can't be cloned whole.
        var others = 0
    }

    /// What a folder copy did.
    private struct FolderCopyState {
        var files = 0
        var folders = 0
        var links = 0
        var bytes: Int64 = 0
        var entries = 0
        var skipped: [(path: String, reason: String)] = []
        /// What the copy created, below the destination's parent, in the order it was created.
        var created: [(components: [String], device: dev_t, inode: ino_t, isDirectory: Bool)] = []
    }

    /// Copies a folder and everything in it, never replacing anything: the destination must not exist.
    ///
    /// First the folder is read through descriptors, without following links, to count its items and bytes.
    /// It is refused if it holds a Photos library or more than `maximumEntries` items.
    /// If it holds only files and folders, it is cloned whole (`clonefileat` with `CLONE_NOFOLLOW`, from the
    /// pinned folders) where the volume can, and the clone is read again: anything that differs from the first look
    /// (a link, a Photos library, other counts) means the folder changed while it was cloned, so the clone is
    /// removed and the copy refused.
    ///
    /// Otherwise the folder is copied item by item. Each folder is opened with `O_NOFOLLOW` from its parent's
    /// descriptor, each file is opened the same way and must be a regular file, and each new item is created
    /// exclusively. A symbolic link is copied as a link only if, from its place in the copy, it points into a shared
    /// folder. Other links, and items that are neither files, folders nor links (pipes, sockets, devices), are
    /// skipped and listed in the result. The full copy needs its bytes plus the margin of ``spaceMargin(total:)``
    /// free. If anything fails, the items the copy created are removed, newest first, and only if they are still
    /// the ones it created; nothing else is touched.
    static func copyFolder(
        _ source: FilesAccess.Resolved,
        named sourceName: String,
        in sourceParent: FilesDirectory,
        to destination: FilesAccess.Resolved,
        named destinationName: String,
        in destinationParent: FilesDirectory,
        roots: [FilesRoot],
        allowClone: Bool,
        maximumEntries: Int,
        space: (FilesDirectory) -> VolumeSpace?,
        beforeCopying: (String) -> Void
    ) throws -> Value {
        let folder = try sourceParent.child(sourceName, displayPath: source.displayPath)
        var pinned = Darwin.stat()
        guard fstat(folder.fd, &pinned) == 0 else { throw FilesError.posix(errno, source.displayPath) }
        // Where the folder and the destination are on disk, as the file system spells them.
        guard let sourcePath = descriptorPath(folder.fd),
            let destinationParentPath = descriptorPath(destinationParent.fd)
        else { throw FilesError.changedWhileWorking(source.displayPath) }
        guard !FilesAccess.isInsidePhotosLibrary(URL(fileURLWithPath: sourcePath)) else {
            throw FilesError.photosLibrary(source.displayPath)
        }
        if isSameOrInside(destinationParentPath, sourcePath) {
            throw FilesError.invalidPath("\"\(source.displayPath)\" can't be copied into itself")
        }
        guard try destinationParent.status(of: destinationName, displayPath: destination.displayPath) == nil else {
            throw FilesError.alreadyExists(destination.displayPath)
        }

        var survey = FolderSurvey()
        var entries = 0
        try surveyFolder(
            folder,
            displayPath: source.displayPath,
            maximumEntries: maximumEntries,
            entries: &entries,
            survey: &survey
        )

        func result(cloned: Bool, state: FolderCopyState?) throws -> Value {
            var extra: [String: Value] = [
                "from": .string(source.displayPath),
                "to": .string(destination.displayPath),
                "type": "directory",
                "cloned": .bool(cloned),
                "files": .int(state?.files ?? survey.files),
                "folders": .int(state?.folders ?? survey.folders),
                "links": .int(state?.links ?? 0),
                "bytes": .int(Int(state?.bytes ?? survey.bytes)),
            ]
            let skipped = state?.skipped ?? []
            extra["skippedCount"] = .int(skipped.count)
            extra["skipped"] = .array(
                skipped.prefix(FilesLimits.maximumReportedSkips).map {
                    ["path": .string($0.path), "reason": .string($0.reason)]
                }
            )
            // A folder's size on disk says nothing useful about what it holds: `bytes` does.
            guard case .object(var value) = try changeResult(destination, in: destinationParent, extra: extra) else {
                return .object(extra)
            }
            value["size"] = nil
            return .object(value)
        }

        // A clone of the whole tree, when it holds only files and folders.
        if allowClone && survey.others == 0 {
            let cloned = clonefileat(
                sourceParent.fd,
                sourceName,
                destinationParent.fd,
                destinationName,
                UInt32(CLONE_NOFOLLOW)
            )
            if cloned == 0 {
                do {
                    // The source must still be the folder that was looked at, and the clone what that folder held.
                    guard let now = try sourceParent.status(of: sourceName, displayPath: source.displayPath),
                        now.st_dev == pinned.st_dev, now.st_ino == pinned.st_ino
                    else { throw FilesError.changedWhileWorking(source.displayPath) }
                    let copy = try destinationParent.child(destinationName, displayPath: destination.displayPath)
                    var check = FolderSurvey()
                    var checkEntries = 0
                    try surveyFolder(
                        copy,
                        displayPath: destination.displayPath,
                        maximumEntries: maximumEntries,
                        entries: &checkEntries,
                        survey: &check
                    )
                    guard check == survey else { throw FilesError.changedWhileWorking(source.displayPath) }
                } catch {
                    removeTree(destinationName, in: destinationParent)
                    throw error
                }
                return try result(cloned: true, state: nil)
            }
            let code = errno
            if code == EEXIST { throw FilesError.alreadyExists(destination.displayPath) }
            // Another volume, or a file system without clones, falls back to a copy item by item.
            guard code == ENOTSUP || code == EXDEV || code == EINVAL || code == ENOTTY else {
                throw FilesError.posix(code, destination.displayPath)
            }
        }

        // A clone takes no space, so only a full copy is checked. Space that can't be read isn't a reason to refuse.
        if let space = space(destinationParent) {
            let needed = survey.bytes + spaceMargin(total: space.total)
            guard space.available >= needed else {
                throw FilesError.notEnoughSpace(
                    path: destination.displayPath,
                    needed: needed,
                    available: space.available
                )
            }
        }

        var state = FolderCopyState()
        // Made private to iMCP while it fills, and given the source's permissions at the end.
        guard mkdirat(destinationParent.fd, destinationName, 0o700) == 0 else {
            throw FilesError.posix(errno, destination.displayPath)
        }
        do {
            let target = try destinationParent.child(destinationName, displayPath: destination.displayPath)
            var made = Darwin.stat()
            guard fstat(target.fd, &made) == 0 else { throw FilesError.posix(errno, destination.displayPath) }
            state.created.append(([destinationName], made.st_dev, made.st_ino, true))
            try copyContents(
                of: folder,
                into: target,
                components: [destinationName],
                sourceDisplayPath: source.displayPath,
                destinationDisplayPath: destination.displayPath,
                roots: roots,
                maximumEntries: maximumEntries,
                beforeCopying: beforeCopying,
                state: &state
            )
            finishFolder(from: folder, to: target, mode: pinned.st_mode)
        } catch {
            removeCreated(state.created, from: destinationParent)
            // A folder that the copy couldn't record is still its own, and still empty if nothing else wrote to it.
            if state.created.isEmpty { unlinkat(destinationParent.fd, destinationName, AT_REMOVEDIR) }
            throw error
        }
        return try result(cloned: false, state: state)
    }

    /// Counts the items below `folder` without following links, and refuses a Photos library or too many items.
    private static func surveyFolder(
        _ folder: FilesDirectory,
        displayPath: String,
        maximumEntries: Int,
        entries: inout Int,
        survey: inout FolderSurvey
    ) throws {
        for name in try folder.entryNames(displayPath: displayPath).sorted() {
            if Task.isCancelled { throw CancellationError() }
            let itemPath = displayPath + "/" + name
            entries += 1
            guard entries <= maximumEntries else { throw tooManyEntries(maximumEntries) }
            if FilesAccess.isPhotosLibraryName(name) { throw FilesError.photosLibrary(itemPath) }
            // An item removed since the folder was read is not counted.
            guard let info = try folder.status(of: name, displayPath: itemPath) else { continue }
            if info.isDirectory {
                survey.folders += 1
                let child = try folder.child(name, displayPath: itemPath)
                try surveyFolder(
                    child,
                    displayPath: itemPath,
                    maximumEntries: maximumEntries,
                    entries: &entries,
                    survey: &survey
                )
            } else if info.isRegularFile {
                survey.files += 1
                survey.bytes += Int64(info.st_size)
            } else {
                survey.others += 1
            }
        }
    }

    private static func tooManyEntries(_ limit: Int) -> FilesError {
        .tooLarge(
            "The folder holds more than \(limit) items, the most that one files_copy takes. Nothing was copied. Copy its subfolders one at a time."
        )
    }

    /// Copies what is in `source` into the empty folder `destination`, one item at a time.
    private static func copyContents(
        of source: FilesDirectory,
        into destination: FilesDirectory,
        components: [String],
        sourceDisplayPath: String,
        destinationDisplayPath: String,
        roots: [FilesRoot],
        maximumEntries: Int,
        beforeCopying: (String) -> Void,
        state: inout FolderCopyState
    ) throws {
        // Where links in this folder of the copy start from, as the file system spells it.
        guard let destinationPath = descriptorPath(destination.fd) else {
            throw FilesError.changedWhileWorking(destinationDisplayPath)
        }
        for name in try source.entryNames(displayPath: sourceDisplayPath).sorted() {
            if Task.isCancelled { throw CancellationError() }
            let itemPath = sourceDisplayPath + "/" + name
            let copyPath = destinationDisplayPath + "/" + name
            state.entries += 1
            guard state.entries <= maximumEntries else { throw tooManyEntries(maximumEntries) }
            if FilesAccess.isPhotosLibraryName(name) { throw FilesError.photosLibrary(itemPath) }
            guard let info = try source.status(of: name, displayPath: itemPath) else { continue }
            beforeCopying(name)
            func record() throws {
                var made = Darwin.stat()
                guard fstatat(destination.fd, name, &made, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw FilesError.posix(errno, copyPath)
                }
                state.created.append((components + [name], made.st_dev, made.st_ino, made.isDirectory))
            }

            if info.isDirectory {
                // A folder swapped for a link since it was read fails to open here, and the copy stops.
                let child = try source.child(name, displayPath: itemPath)
                guard mkdirat(destination.fd, name, 0o700) == 0 else { throw FilesError.posix(errno, copyPath) }
                try record()
                let target = try destination.child(name, displayPath: copyPath)
                try copyContents(
                    of: child,
                    into: target,
                    components: components + [name],
                    sourceDisplayPath: itemPath,
                    destinationDisplayPath: copyPath,
                    roots: roots,
                    maximumEntries: maximumEntries,
                    beforeCopying: beforeCopying,
                    state: &state
                )
                var opened = Darwin.stat()
                guard fstat(child.fd, &opened) == 0 else { throw FilesError.posix(errno, itemPath) }
                finishFolder(from: child, to: target, mode: opened.st_mode)
                state.folders += 1
            } else if info.isRegularFile {
                // Opened without following a link, and refused unless it is still a regular file.
                let input = try source.openFile(name, flags: O_RDONLY, displayPath: itemPath)
                defer { close(input) }
                var opened = Darwin.stat()
                guard fstat(input, &opened) == 0 else { throw FilesError.posix(errno, itemPath) }
                let output = try destination.openFile(
                    name,
                    flags: O_WRONLY | O_CREAT | O_EXCL,
                    mode: 0o600,
                    displayPath: copyPath
                )
                defer { close(output) }
                try record()
                guard
                    fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_ACL)) == 0
                else { throw FilesError.posix(errno, copyPath) }
                fchmod(output, opened.st_mode & 0o7777)
                state.files += 1
                state.bytes += Int64(opened.st_size)
            } else if info.isSymbolicLink {
                guard let target = linkText(name, in: source) else {
                    state.skipped.append((itemPath, "the link couldn't be read"))
                    continue
                }
                guard linkPointsIntoSharedFolder(target, from: destinationPath, roots: roots) else {
                    state.skipped.append((itemPath, "a symbolic link that would point outside the shared folders"))
                    continue
                }
                guard symlinkat(target, destination.fd, name) == 0 else { throw FilesError.posix(errno, copyPath) }
                try record()
                state.links += 1
            } else {
                state.skipped.append((itemPath, "not a file, folder or symbolic link"))
            }
        }
    }

    /// Gives a copied folder its source's extended attributes and permissions, once its contents are in.
    private static func finishFolder(from source: FilesDirectory, to destination: FilesDirectory, mode: mode_t) {
        _ = fcopyfile(source.fd, destination.fd, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL))
        fchmod(destination.fd, mode & 0o7777)
    }

    /// The text of the link `name` in `folder`, or nil if it can't be read.
    private static func linkText(_ name: String, in folder: FilesDirectory) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
        let length = readlinkat(folder.fd, name, &buffer, Int(MAXPATHLEN))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Whether a link with this text, in the folder at `folderPath`, points into one of the shared folders.
    ///
    /// The part of the target that exists is resolved by the system, so links and `..` in it count as they will
    /// when the link is followed. A part that doesn't exist yet may not contain `..`, since what it would climb out of
    /// is unknown.
    static func linkPointsIntoSharedFolder(_ text: String, from folderPath: String, roots: [FilesRoot]) -> Bool {
        guard !text.isEmpty else { return false }
        var existing = text.hasPrefix("/") ? text : folderPath + "/" + text
        var missing: [String] = []
        while !FilesAccess.lexists(existing) {
            // NSString keeps a trailing ".." as a name, where URL would add another.
            let last = (existing as NSString).lastPathComponent
            guard !last.isEmpty, last != "/" else { return false }
            missing.insert(last, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard !missing.contains(".."), let resolved = FilesAccess.realPath(existing) else { return false }
        var target = URL(fileURLWithPath: resolved)
        for component in missing where component != "." { target.appendPathComponent(component) }
        guard !FilesAccess.isInsidePhotosLibrary(target) else { return false }
        return roots.contains { isSameOrInside(target.path, $0.url.path) }
    }

    /// Whether `path` is `folder` or inside it, comparing names without case, as APFS does by default.
    private static func isSameOrInside(_ path: String, _ folder: String) -> Bool {
        let components = URL(fileURLWithPath: path).pathComponents
        let prefix = URL(fileURLWithPath: folder).pathComponents
        return components.count >= prefix.count
            && zip(components, prefix).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
    }

    /// Where a descriptor points, as the file system spells it.
    private static func descriptorPath(_ descriptor: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    /// Removes what a failed folder copy created, newest first. Each item is reached from `parent` one folder at a
    /// time without following links, and removed only if it is still the item that was created (device and inode).
    /// A folder is removed only if it is empty, so nothing that another process put in it is lost.
    private static func removeCreated(
        _ created: [(components: [String], device: dev_t, inode: ino_t, isDirectory: Bool)],
        from parent: FilesDirectory
    ) {
        for item in created.reversed() {
            guard let name = item.components.last else { continue }
            var folder = parent
            var reachable = true
            for component in item.components.dropLast() {
                guard let next = try? folder.child(component, displayPath: component) else {
                    reachable = false
                    break
                }
                folder = next
            }
            guard reachable else { continue }
            var info = Darwin.stat()
            guard fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                info.st_dev == item.device, info.st_ino == item.inode
            else { continue }
            unlinkat(folder.fd, name, item.isDirectory ? AT_REMOVEDIR : 0)
        }
    }

    /// Removes a clone that iMCP just made and found wrong, without following links.
    private static func removeTree(_ name: String, in parent: FilesDirectory) {
        guard let info = try? parent.status(of: name, displayPath: name) else { return }
        if info.isDirectory, let folder = try? parent.child(name, displayPath: name) {
            for entry in (try? folder.entryNames(displayPath: name)) ?? [] { removeTree(entry, in: folder) }
            unlinkat(parent.fd, name, AT_REMOVEDIR)
        } else {
            unlinkat(parent.fd, name, 0)
        }
    }

    /// The free and total bytes of a volume.
    struct VolumeSpace: Equatable {
        var available: Int64
        var total: Int64
    }

    /// The space of the volume that holds `folder`. The space for important use counts purgeable space,
    /// as Finder does; `fstatfs` on the descriptor is the fallback.
    static func volumeSpace(of folder: FilesDirectory) -> VolumeSpace? {
        let values = try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
        ])
        if let available = values?.volumeAvailableCapacityForImportantUsage, available > 0,
            let total = values?.volumeTotalCapacity
        {
            return VolumeSpace(available: available, total: Int64(total))
        }
        var info = statfs()
        guard fstatfs(folder.fd, &info) == 0 else { return nil }
        let block = Int64(info.f_bsize)
        return VolumeSpace(available: Int64(info.f_bavail) * block, total: Int64(info.f_blocks) * block)
    }

    /// What a full copy must leave free on the destination volume: 1 GB, or 5 percent of the volume's
    /// capacity if that is smaller, so a small drive isn't held to a 1 GB margin.
    static func spaceMargin(total: Int64) -> Int64 {
        min(1_073_741_824, max(total, 0) / 20)
    }

    /// Moves an item to the Trash, from which the person can put it back.
    ///
    /// The Trash API takes a path, and a sandboxed app can't rename into the real Trash by descriptor:
    /// `~/.Trash` is outside the app's container and outside every folder that the person shared.
    /// So the item is pinned instead. A descriptor to the item is opened from its folder's descriptor,
    /// the path is built from where that folder points, and the item at the path must be the pinned one
    /// just before the move. After the move the pinned descriptor says where the item now is (`F_GETPATH` follows
    /// the file), and that must be the URL that `trashItem` returns; nothing in the Trash is examined by path, since
    /// the sandbox can't see it. If it isn't, something else was swapped in and trashed: iMCP puts it back where it
    /// was and reports it. The item must then be inside the real Trash for its volume, not merely under some folder
    /// named `.Trash`.
    /// - Parameters:
    ///   - beforeMove: Called before the second pin check. Tests use it to swap the item before trashing.
    ///   - afterCheck: Called after the pin check and just before `trashItem`. Tests use it to exercise post-trash recovery.
    static func trash(
        _ item: FilesAccess.Resolved,
        beforeMove: () -> Void = {},
        afterCheck: () -> Void = {}
    ) throws -> Value {
        guard !item.isRoot, let name = item.canonicalComponents.last else {
            throw FilesError.invalidPath("a shared folder can't be trashed: remove it in iMCP+'s Files settings")
        }
        let parent = try FilesDirectory.openParent(of: item)
        _ = try trashEntry(
            name,
            in: parent,
            displayPath: item.displayPath,
            expected: nil,
            beforeMove: beforeMove,
            afterCheck: afterCheck
        )
        return ["path": .string(item.displayPath), "trashed": true]
    }

    /// How an item is moved to the Trash, and which folders count as the Trash for an item in a given folder.
    struct SystemTrash: Sendable {
        /// Moves the item at a URL to the Trash and returns where it went.
        var move: @Sendable (URL) throws -> URL?
        /// The Trash folders that an item in a folder can go to, as canonical paths.
        var directories: @Sendable (URL) -> [String]

        static let user = SystemTrash(
            move: { url in
                var trashed: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                return trashed as URL?
            },
            directories: { FilesOperations.trashDirectories(forItemIn: $0) }
        )
    }

    /// The Trash that `files_trash` and `files_write` use. Tests point it at a temporary folder,
    /// so that running them never touches the person's Trash.
    nonisolated(unsafe) static var systemTrash = SystemTrash.user

    typealias TrashEntry = (_ name: String, _ parent: FilesDirectory, _ displayPath: String, _ expected: stat?) throws
        -> String

    static func trashEntry(_ name: String, in parent: FilesDirectory, displayPath: String, expected: stat?) throws
        -> String
    {
        try trashEntry(name, in: parent, displayPath: displayPath, expected: expected, beforeMove: {}, afterCheck: {})
    }

    /// The work of ``trash(_:beforeMove:afterCheck:)`` on an entry of an open folder.
    /// - Parameter expected: If given, the entry must be this item (device and inode).
    /// - Returns: Where the item is in the Trash.
    static func trashEntry(
        _ name: String,
        in parent: FilesDirectory,
        displayPath: String,
        expected: stat?,
        beforeMove: () -> Void,
        afterCheck: () -> Void
    ) throws -> String {
        guard let found = try parent.status(of: name, displayPath: displayPath) else {
            throw FilesError.notFound(displayPath)
        }
        // O_EVTONLY needs no read permission, and O_SYMLINK pins a link itself and not what it points to.
        let pin = openat(parent.fd, name, O_EVTONLY | O_SYMLINK | O_CLOEXEC)
        guard pin >= 0 else { throw FilesError.posix(errno, displayPath) }
        defer { close(pin) }
        func isPinned(_ other: stat) -> Bool {
            var pinned = Darwin.stat()
            return fstat(pin, &pinned) == 0 && pinned.st_dev == other.st_dev && pinned.st_ino == other.st_ino
        }
        guard isPinned(found), expected.map(isPinned) ?? true else {
            throw FilesError.changedWhileWorking(displayPath)
        }
        // The client's spelling of a Photos library's name can differ from the file system's.
        var pinnedPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(pin, F_GETPATH, &pinnedPath) == 0 else { throw FilesError.changedWhileWorking(displayPath) }
        guard !FilesAccess.isInsidePhotosLibrary(URL(fileURLWithPath: String(cString: pinnedPath))) else {
            throw FilesError.photosLibrary(displayPath)
        }

        beforeMove()
        guard let current = try parent.status(of: name, displayPath: displayPath), isPinned(current) else {
            throw FilesError.changedWhileWorking(displayPath)
        }
        afterCheck()
        let folderURL = URL(fileURLWithPath: parent.path)
        let url = folderURL.appendingPathComponent(name)
        // Worked out before the move, while the folder is certainly there.
        let trash = systemTrash
        let trashes = trash.directories(folderURL)
        let trashed = try trash.move(url)

        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard let trashedURL = trashed, fcntl(pin, F_GETPATH, &buffer) == 0 else {
            // The item was moved, but iMCP can't tell where it went. Don't
            // report success: the pinned item may or may not be in the Trash.
            throw FilesError.trashUnverified(displayPath)
        }
        // Where the pinned item is now, read from its descriptor. The sandbox gives iMCP no access to the Trash, so
        // nothing there is opened or examined by path: the pinned item must be the one the Trash API reports moving,
        // which it is exactly when it now sits at that path.
        let inTrash = String(cString: buffer)
        if !samePath(inTrash, trashedURL.path) {
            // Another item was trashed in its place. Put it back, and leave the pinned one where it is.
            if !FilesAccess.lexists(url.path) {
                do {
                    try FileManager.default.moveItem(at: trashedURL, to: url)
                } catch {
                    throw FilesError.trashRestoreFailed(path: displayPath, reason: error.localizedDescription)
                }
            }
            throw FilesError.changedWhileWorking(displayPath)
        }
        // And it must now be inside the real Trash for its volume.
        guard isInside(inTrash, anyOf: trashes) else { throw FilesError.trashUnverified(displayPath) }
        return inTrash
    }

    /// Whether two absolute paths name the same place, ignoring case as APFS and HFS+ volumes do by default.
    static func samePath(_ first: String, _ second: String) -> Bool {
        let a = URL(fileURLWithPath: first).standardizedFileURL.pathComponents
        let b = URL(fileURLWithPath: second).standardizedFileURL.pathComponents
        return a.count == b.count && zip(a, b).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
    }

    /// The Trash folders that an item in `folder` can go to: the user's `~/.Trash` (from the account's real home,
    /// since a sandboxed app's home is its container), iCloud Drive's `~/Library/Mobile Documents/.Trash` (where an
    /// item in iCloud Drive, Desktop and Documents included when they sync, goes), and the volume's
    /// `.Trashes/<uid>`. FileManager's own answer isn't used: in the sandbox it can name a `.Trash` inside the
    /// shared folder itself. The sandbox can't resolve these folders, so one that won't resolve is kept as written;
    /// the item's place is compared with them as its descriptor reports it, links resolved, so a Trash that is a
    /// link elsewhere still won't match.
    static func trashDirectories(forItemIn folder: URL) -> [String] {
        var candidates: [String] = []
        if let home = getpwuid(getuid())?.pointee.pw_dir {
            let home = String(cString: home)
            candidates += [home + "/.Trash", home + "/Library/Mobile Documents/.Trash"]
        }
        if let volume = try? folder.resourceValues(forKeys: [.volumeURLKey]).volume {
            candidates.append(volume.appendingPathComponent(".Trashes/\(getuid())").path)
        }
        var seen = Set<String>()
        return candidates.map { FilesAccess.realPath($0) ?? URL(fileURLWithPath: $0).standardizedFileURL.path }
            .filter { seen.insert($0).inserted }
    }

    /// Whether `path` is strictly inside one of `directories`. Both are canonical paths.
    static func isInside(_ path: String, anyOf directories: [String]) -> Bool {
        let components = URL(fileURLWithPath: path).pathComponents
        return directories.contains { directory in
            let prefix = URL(fileURLWithPath: directory).pathComponents
            return components.count > prefix.count
                && zip(components, prefix).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
        }
    }

    // MARK: -

    private static func writeAll(_ data: Data, to descriptor: Int32, displayPath: String) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw FilesError.posix(errno, displayPath)
                }
                offset += written
            }
        }
    }

    private static func changeResult(
        _ file: FilesAccess.Resolved,
        in parent: FilesDirectory,
        extra: [String: Value]
    ) throws -> Value {
        var value = extra
        value["path"] = .string(file.displayPath)
        if let name = file.canonicalComponents.last,
            let info = try parent.status(of: name, displayPath: file.displayPath)
        {
            value["size"] = .int(Int(info.st_size))
            value["modified"] = .string(FilesDate.string(info.modified))
        }
        return .object(value)
    }
}

/// Finds the lines that contain a text in a file that arrives in pieces.
///
/// Lines end at `\n`, `\r\n`, or `\r`, as `String.enumerateLines` counts them.
/// A piece can end inside a line, so the start of that line is kept until the rest arrives,
/// up to `FilesLimits.maximumSearchLineBytes`.
struct FilesLineScanner {
    let needle: String
    let encoding: String.Encoding
    private(set) var hits: [(line: Int, text: String)] = []
    private var lineNumber = 0
    private var carry = Data()
    private var afterCarriageReturn = false

    init(needle: String, encoding: String.Encoding) {
        self.needle = needle
        self.encoding = encoding
    }

    mutating func feed(_ data: Data) {
        // Most pieces of a large file hold no match. Checking the whole piece once, with the unfinished line carried
        // from the last piece, lets those pieces skip the per-line work and only count their line endings.
        if !mayMatch(data) {
            countLines(data)
            return
        }
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var lineStart = 0
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                if afterCarriageReturn {
                    afterCarriageReturn = false
                    if byte == 0x0A {
                        index += 1
                        lineStart = index
                        continue
                    }
                }
                if byte == 0x0A || byte == 0x0D {
                    keep(UnsafeBufferPointer(rebasing: bytes[lineStart ..< index]))
                    emitLine()
                    afterCarriageReturn = byte == 0x0D
                    index += 1
                    lineStart = index
                } else {
                    index += 1
                }
            }
            keep(UnsafeBufferPointer(rebasing: bytes[lineStart ..< bytes.count]))
        }
    }

    /// Whether the unfinished line and this piece together could hold the needle. Only UTF-8 is checked this way;
    /// other encodings always take the per-line path.
    private func mayMatch(_ data: Data) -> Bool {
        guard encoding == .utf8 else { return true }
        var joined = carry
        joined.append(data)
        return String(decoding: joined, as: UTF8.self).range(of: needle, options: .caseInsensitive) != nil
    }

    /// Counts the line endings in a piece that holds no match, keeping its unfinished last line.
    private mutating func countLines(_ data: Data) {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var lineStart = 0
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                if afterCarriageReturn {
                    afterCarriageReturn = false
                    if byte == 0x0A {
                        index += 1
                        lineStart = index
                        continue
                    }
                }
                if byte == 0x0A || byte == 0x0D {
                    lineNumber += 1
                    carry.removeAll(keepingCapacity: true)
                    afterCarriageReturn = byte == 0x0D
                    index += 1
                    lineStart = index
                } else {
                    index += 1
                }
            }
            keep(UnsafeBufferPointer(rebasing: bytes[lineStart ..< bytes.count]))
        }
    }

    /// Ends the file: the last line may have no line ending.
    mutating func finish() {
        if !carry.isEmpty { emitLine() }
    }

    private mutating func keep(_ bytes: UnsafeBufferPointer<UInt8>) {
        let room = FilesLimits.maximumSearchLineBytes - carry.count
        if room > 0, !bytes.isEmpty { carry.append(contentsOf: bytes.prefix(room)) }
    }

    private mutating func emitLine() {
        lineNumber += 1
        defer { carry.removeAll(keepingCapacity: true) }
        let text: String
        if encoding == .utf8 {
            text = String(decoding: carry, as: UTF8.self)
        } else {
            text = String(data: carry, encoding: encoding) ?? ""
        }
        guard text.range(of: needle, options: .caseInsensitive) != nil else { return }
        hits.append((lineNumber, String(text.prefix(FilesLimits.maximumSnippetCharacters))))
    }
}
