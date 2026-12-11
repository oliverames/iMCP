import CryptoKit
import Darwin
import Foundation

/// Shared file-storage and ID-validation utilities for operation-ID journals and private local stores.
enum JournalStorage {
    static let defaultMaximumFileBytes = 16 * 1024 * 1024

    /// Operation IDs are 12 to 128 ASCII letters, digits, `-`, or `_`.
    static func isValidOperationID(_ id: String) -> Bool {
        guard (12 ... 128).contains(id.count) else { return false }
        return id.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
        }
    }

    /// Returns the file's byte size, or `nil` when it cannot be stat'ed.
    static func fileSize(at url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
    }

    /// Reads a file only if its size does not exceed `maximumBytes`, returning `nil` otherwise.
    static func readBounded(at url: URL, maximumBytes: Int = defaultMaximumFileBytes) -> Data? {
        guard let size = fileSize(at: url), size <= maximumBytes,
            let data = try? Data(contentsOf: url),
            data.count <= maximumBytes
        else { return nil }
        return data
    }

    /// Writes `data` atomically inside a 0700 directory as a 0600 file before renaming into place.
    static func writeAtomicallyPrivate(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            guard rename(temporary.path, url.path) == 0 else {
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileWriteUnknownError,
                    userInfo: [NSLocalizedDescriptionKey: "could not replace \(url.lastPathComponent)"]
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}

/// An at-most-once journal for reminder writes, keyed by a caller-supplied
/// operation id. The write path reserves the id (with a digest of the tool
/// and its arguments) before executing, then stores the result afterwards;
/// a retry with the same id and digest replays the stored result, a retry
/// with a different digest conflicts, and an id reserved but never stored
/// is uncertain because the write may have happened.
enum RemindersJournal {
    /// Where operations.json lives; tests point this at a temp directory.
    static var directoryOverride: URL?

    /// The journal directory: the override, or Application
    /// Support/iMCP/RemindersJournal. Created on write, not here.
    static func directoryURL() -> URL {
        if let directoryOverride { return directoryOverride }
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("iMCP/RemindersJournal", isDirectory: true)
    }

    /// Operation ids are 12 to 128 characters of letters, digits, `-`, `_`.
    static func operationIDValid(_ id: String) -> Bool {
        JournalStorage.isValidOperationID(id)
    }

    /// SHA-256 hex (lowercase) of the canonical JSON (sorted keys) of
    /// `{"tool": tool, "arguments": arguments}`. When the arguments cannot
    /// be serialized as JSON, falls back to the digest of the tool string
    /// alone, so the digest stays stable rather than failing the write.
    static func digest(tool: String, arguments: [String: Any]) -> String {
        let object: [String: Any] = ["tool": tool, "arguments": arguments]
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return hex(SHA256.hash(data: data))
        } catch {
            return hex(SHA256.hash(data: Data(tool.utf8)))
        }
    }

    enum Lookup: Equatable {
        /// No entry for the operation id.
        case miss
        /// The operation completed; replay this result instead of rerunning.
        case replay(result: [String: Any])
        /// Reserved but no result stored: the write may have happened.
        case uncertain
        /// The operation id was used with different arguments.
        case conflict

        static func == (lhs: Lookup, rhs: Lookup) -> Bool {
            switch (lhs, rhs) {
            case (.miss, .miss), (.uncertain, .uncertain), (.conflict, .conflict):
                return true
            case (.replay(let left), .replay(let right)):
                let leftData = try? JSONSerialization.data(withJSONObject: left, options: [.sortedKeys])
                let rightData = try? JSONSerialization.data(withJSONObject: right, options: [.sortedKeys])
                return leftData != nil && leftData == rightData
            default:
                return false
            }
        }
    }

    /// File shape: `{id: {"digest": hex, "result"?: object, "storedAt": Double}}`.
    private static var fileURL: URL {
        directoryURL().appendingPathComponent("operations.json")
    }

    private static let queue = DispatchQueue(label: "amesconsulting.imcp.reminders-journal")
    private static let maximumEntries = 500
    private static let maximumFileBytes = 16 * 1024 * 1024

    static func lookup(operationID: String, digest: String) throws -> Lookup {
        queue.sync {
            let entries = load()
            guard let entry = entries[operationID] else { return .miss }
            let storedDigest = entry["digest"] as? String ?? ""
            guard storedDigest == digest else { return .conflict }
            if let result = entry["result"] as? [String: Any] {
                return .replay(result: result)
            }
            return .uncertain
        }
    }

    /// Writes `{digest, storedAt}` for the id before executing, replacing
    /// any entry (callers reach this only after a miss).
    static func reserve(operationID: String, digest: String) throws {
        try queue.sync {
            var entries = load()
            entries[operationID] = ["digest": digest, "storedAt": Date().timeIntervalSince1970]
            try save(pruned(entries))
        }
    }

    /// Atomically checks for an existing entry and reserves `operationID` if absent.
    /// Returns `.miss` when the reservation succeeded, or the existing state if another caller raced ahead.
    static func reserveIfAbsent(operationID: String, digest: String) throws -> Lookup {
        try queue.sync {
            var entries = load()
            if let entry = entries[operationID] {
                let storedDigest = entry["digest"] as? String ?? ""
                guard storedDigest == digest else { return .conflict }
                if let result = entry["result"] as? [String: Any] {
                    return .replay(result: result)
                }
                return .uncertain
            }
            entries[operationID] = ["digest": digest, "storedAt": Date().timeIntervalSince1970]
            try save(pruned(entries))
            return .miss
        }
    }

    /// Attaches the result to a reserved entry, keeping its digest. With no
    /// entry there is nothing to attach to (for example when an older build
    /// skipped the reserve), so this is a no-op rather than inventing one.
    static func store(operationID: String, result: [String: Any]) throws {
        try queue.sync {
            var entries = load()
            guard var entry = entries[operationID] else { return }
            entry["result"] = result
            entry["storedAt"] = Date().timeIntervalSince1970
            entries[operationID] = entry
            try save(pruned(entries))
        }
    }

    private static func hex(_ hash: SHA256Digest) -> String {
        hash.map { String(format: "%02x", $0) }.joined()
    }

    /// A missing, unreadable, or corrupt file reads as an empty store:
    /// lookup misses (the write runs again) and reserve overwrites it. The
    /// digest check on a later retry still catches a changed payload once a
    /// readable entry exists.
    private static func load() -> [String: [String: Any]] {
        let url = fileURL
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
            size > maximumFileBytes
        {
            return [:]
        }
        guard let data = JournalStorage.readBounded(at: url, maximumBytes: maximumFileBytes),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var entries: [String: [String: Any]] = [:]
        for (id, value) in object {
            if let entry = value as? [String: Any] {
                entries[id] = entry
            }
        }
        return entries
    }

    private static func save(_ entries: [String: [String: Any]]) throws {
        let data = try JSONSerialization.data(
            withJSONObject: entries,
            options: [.sortedKeys, .prettyPrinted]
        )
        try JournalStorage.writeAtomicallyPrivate(data, to: fileURL)
    }

    /// Drops the oldest entries by `storedAt` (missing counts as oldest)
    /// down to `maximumEntries` once the journal grows past it.
    private static func pruned(_ entries: [String: [String: Any]]) -> [String: [String: Any]] {
        guard entries.count > maximumEntries else { return entries }
        let excess = entries.count - maximumEntries
        let oldest =
            entries
            .sorted { lhs, rhs in
                let left = lhs.value["storedAt"] as? Double ?? 0
                let right = rhs.value["storedAt"] as? Double ?? 0
                return left < right
            }
            .prefix(excess)
        var kept = entries
        for (id, _) in oldest {
            kept.removeValue(forKey: id)
        }
        return kept
    }
}
