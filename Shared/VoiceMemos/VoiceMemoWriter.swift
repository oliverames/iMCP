import CoreData
import Foundation

/// A request to rename one voice memo.
///
/// The recording is named by the identifier that Voice Memos gives it on every device
/// (`uniqueID`), not by the local database key, so a request can't hit a different row.
struct VoiceMemoRenameRequest: Codable, Equatable, Sendable {
    /// The recording's `uniqueID`.
    var uniqueID: String
    /// The title the caller just read. The rename is refused if the recording shows another title now.
    var expectedTitle: String?
    /// The new title.
    var title: String
}

struct VoiceMemoRenameResponse: Codable, Equatable, Sendable {
    var ok: Bool
    /// The title before the change, when the recording was found.
    var before: String?
    /// The title after the change, as the store holds it.
    var after: String?
    /// The folder that holds the copies of the library made before the write.
    var backupPath: String?
    var error: String?

    static func failure(_ message: String) -> Self { Self(ok: false, error: message) }
}

/// Renames a voice memo through Core Data, the way Voice Memos keeps its own library.
///
/// The library is a Core Data store that Voice Memos mirrors to iCloud.
/// Voice Memos records every change in the store's persistent history and merges changes
/// that other authors make (`RCRemoteChangeMerger`), and Core Data's CloudKit mirroring
/// exports what the history says changed. So a write that goes through Core Data with history tracking on
/// is seen and synced, which a raw SQL write would not be. Nothing here uses SQL or touches the CloudKit tables.
///
/// Every write passes the same guards, in this order:
/// the OS model must be the version this code was checked against, and the store must have been made with it;
/// exactly one live recording must have the identifier, and show the expected title;
/// the library's files are copied to a new folder; and only then is the store opened to write.
/// A refused request changes nothing and makes no copy.
enum VoiceMemoWriter {
    /// The one model version whose attributes this code was checked against.
    /// A later OS ships a newer model, and writes stay off until someone checks it.
    /// The `flags` bit that Voice Memos sets when the person renames a recording.
    static let typedTitleFlag: Int64 = 8
    static let supportedModelVersion = "VoiceMemos14"
    /// The transaction author on every change made here, so Voice Memos can tell it from its own.
    static let transactionAuthor = "imcp"
    static let maximumTitleLength = 255

    static let osModelDirectory = URL(
        fileURLWithPath:
            "/System/iOSSupport/System/Library/PrivateFrameworks/VoiceMemos.framework/Versions/A/Resources/VoiceMemos.momd",
        isDirectory: true
    )

    struct Refusal: LocalizedError, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Runs one rename. Never throws: a refusal or failure is in the response.
    static func perform(
        _ request: VoiceMemoRenameRequest,
        recordingsDirectory: URL,
        backupsDirectory: URL,
        modelDirectory: URL = osModelDirectory,
        now: Date = Date()
    ) -> VoiceMemoRenameResponse {
        do {
            return try rename(
                request,
                recordingsDirectory: recordingsDirectory,
                backupsDirectory: backupsDirectory,
                modelDirectory: modelDirectory,
                now: now
            )
        } catch {
            return .failure((error as? Refusal)?.message ?? error.localizedDescription)
        }
    }

    static func validated(title: String) throws -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Refusal("The title is empty.") }
        guard trimmed.count <= maximumTitleLength else {
            throw Refusal("The title is longer than \(maximumTitleLength) characters.")
        }
        guard !trimmed.contains(where: \.isNewline) else { throw Refusal("The title can't have line breaks.") }
        return trimmed
    }

    // MARK: - Model

    /// The OS's own model, at the version that Voice Memos currently uses, with plain managed objects
    /// in place of Voice Memos' private classes. Refuses any version this code wasn't checked against.
    static func loadModel(from directory: URL) throws -> NSManagedObjectModel {
        let info = directory.appendingPathComponent("VersionInfo.plist")
        guard let data = try? Data(contentsOf: info),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let current = plist["NSManagedObjectModel_CurrentVersionName"] as? String
        else { throw Refusal("This Mac's Voice Memos model can't be read, so nothing was changed.") }
        guard current == supportedModelVersion else {
            throw Refusal(
                "This Mac's Voice Memos uses model \(current), and iMCP+ was checked only against \(supportedModelVersion), so nothing was changed."
            )
        }
        guard
            let model = NSManagedObjectModel(contentsOf: directory.appendingPathComponent("\(current).mom"))?
                .copy() as? NSManagedObjectModel
        else { throw Refusal("This Mac's Voice Memos model can't be loaded, so nothing was changed.") }
        for entity in model.entities { entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self) }
        applyRuntimeAdjustments(to: model)
        return model
    }

    /// The model file is not quite the model that Voice Memos opens its library with.
    /// Compared with the library's stored entity hashes (checked on a copy of a real library,
    /// macOS 27.3, Voice Memos 1454.2), every entity matches `VoiceMemos14` except `CloudRecording`,
    /// and `CloudRecording` matches once its `audioFuture` attribute is stored externally,
    /// which is what CloudKit mirroring wants of a binary attribute. Voice Memos therefore changes the model
    /// in code before it opens the library. This applies the same change, and nothing else;
    /// `openStore` still demands that every entity hash and the model checksum equal the library's,
    /// so a library or OS that differs in any other way is refused.
    /// The write never touches `audioFuture`.
    static func applyRuntimeAdjustments(to model: NSManagedObjectModel) {
        let audioFuture =
            model.entitiesByName["CloudRecording"]?.propertiesByName["audioFuture"] as? NSAttributeDescription
        audioFuture?.allowsExternalBinaryDataStorage = true
    }

    // MARK: - Store

    private static func storeURL(in directory: URL) -> URL {
        directory.appendingPathComponent("CloudRecordings.db")
    }

    /// Opens the store with the model's own version, history tracking on, and migration off.
    private static func openStore(
        model: NSManagedObjectModel,
        directory: URL,
        readOnly: Bool
    ) throws -> NSPersistentStoreCoordinator {
        let url = storeURL(in: directory)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw Refusal("The Voice Memos library isn't at \(url.path).")
        }
        let metadata: [String: Any]
        do {
            metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
                ofType: NSSQLiteStoreType,
                at: url
            )
        } catch {
            throw Refusal("The Voice Memos library can't be read: \(error.localizedDescription)")
        }
        guard model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) else {
            throw Refusal(
                "The Voice Memos library wasn't made with model \(supportedModelVersion), as Voice Memos opens it, so nothing was changed."
            )
        }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let options: [String: Any] = [
            NSPersistentHistoryTrackingKey: true,
            NSPersistentStoreRemoteChangeNotificationPostOptionKey: true,
            NSMigratePersistentStoresAutomaticallyOption: false,
            NSInferMappingModelAutomaticallyOption: false,
            NSReadOnlyPersistentStoreOption: readOnly,
        ]
        do {
            try coordinator.addPersistentStore(
                ofType: NSSQLiteStoreType,
                configurationName: nil,
                at: url,
                options: options
            )
        } catch {
            throw Refusal("The Voice Memos library can't be opened: \(error.localizedDescription)")
        }
        return coordinator
    }

    private static func close(_ coordinator: NSPersistentStoreCoordinator) {
        for store in coordinator.persistentStores { try? coordinator.remove(store) }
    }

    /// The one live recording with the identifier, or a refusal.
    private static func recording(
        uniqueID: String,
        expectedTitle: String?,
        in context: NSManagedObjectContext
    ) throws -> NSManagedObject {
        let fetch = NSFetchRequest<NSManagedObject>(entityName: "CloudRecording")
        fetch.predicate = NSPredicate(format: "uniqueID == %@", uniqueID)
        fetch.fetchLimit = 3
        let matches = try context.fetch(fetch)
        guard !matches.isEmpty else { throw Refusal("No recording has that identifier, so nothing was changed.") }
        guard matches.count == 1, let match = matches.first else {
            throw Refusal("More than one recording has that identifier, so nothing was changed.")
        }
        guard match.value(forKey: "evictionDate") == nil else {
            throw Refusal("That recording is in Recently Deleted, so nothing was changed.")
        }
        if let expectedTitle, title(of: match) != expectedTitle {
            throw Refusal("The recording's title is no longer \"\(expectedTitle)\", so nothing was changed.")
        }
        return match
    }

    /// The title that Voice Memos shows: `encryptedTitle`, which is plain text in the local store,
    /// and `customLabel` when that is empty.
    static func title(of recording: NSManagedObject) -> String? {
        for key in ["encryptedTitle", "customLabel"] {
            if let value = recording.value(forKey: key) as? String, !value.isEmpty { return value }
        }
        return nil
    }

    /// The text that Voice Memos sorts a title by. In a real library it equals the title exactly.
    static func sortingLabel(for title: String) -> String { title }

    // MARK: - Backup

    /// Copies the database and its write-ahead log files into a new folder of their own under `backups`.
    static func backUpLibrary(from directory: URL, into backups: URL, now: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let folder = backups.appendingPathComponent(
            "\(formatter.string(from: now))-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            let database = storeURL(in: directory)
            for suffix in ["", "-wal", "-shm"] {
                let source = URL(fileURLWithPath: database.path + suffix)
                guard fileManager.fileExists(atPath: source.path) else { continue }
                try fileManager.copyItem(at: source, to: folder.appendingPathComponent(source.lastPathComponent))
            }
            guard fileManager.fileExists(atPath: folder.appendingPathComponent("CloudRecordings.db").path) else {
                throw Refusal("The backup has no database.")
            }
        } catch {
            try? fileManager.removeItem(at: folder)
            throw Refusal("The library couldn't be backed up, so nothing was changed: \(error.localizedDescription)")
        }
        return folder
    }

    // MARK: - Rename

    private static func rename(
        _ request: VoiceMemoRenameRequest,
        recordingsDirectory: URL,
        backupsDirectory: URL,
        modelDirectory: URL,
        now: Date
    ) throws -> VoiceMemoRenameResponse {
        let newTitle = try validated(title: request.title)
        let model = try loadModel(from: modelDirectory)

        // First look, read-only: every guard runs before anything is copied or written.
        let before: String? = try {
            let coordinator = try openStore(model: model, directory: recordingsDirectory, readOnly: true)
            defer { close(coordinator) }
            let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
            return try context.performAndWait {
                title(of: try recording(uniqueID: request.uniqueID, expectedTitle: request.expectedTitle, in: context))
            }
        }()

        let backup = try backUpLibrary(from: recordingsDirectory, into: backupsDirectory, now: now)

        let coordinator = try openStore(model: model, directory: recordingsDirectory, readOnly: false)
        defer { close(coordinator) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.transactionAuthor = transactionAuthor
        let after: String? = try context.performAndWait {
            // The same guards again, now that the store is open for writing.
            let object = try recording(uniqueID: request.uniqueID, expectedTitle: request.expectedTitle, in: context)
            object.setValue(newTitle, forKey: "encryptedTitle")
            // `customLabel` is left alone: in a real library it holds the recording's creation time, not its title.
            object.setValue(sortingLabel(for: newTitle), forKey: "customLabelForSorting")
            // Voice Memos marks a title the person typed with a bit in `flags` (a rename in the app turned 516
            // into 524), so the app doesn't replace it with a title of its own later.
            let flags = (object.value(forKey: "flags") as? NSNumber)?.int64Value ?? 0
            if flags & Self.typedTitleFlag == 0 {
                object.setValue(NSNumber(value: flags | Self.typedTitleFlag), forKey: "flags")
            }
            try context.save()
            return title(of: object)
        }
        return VoiceMemoRenameResponse(ok: true, before: before, after: after, backupPath: backup.path, error: nil)
    }
}
