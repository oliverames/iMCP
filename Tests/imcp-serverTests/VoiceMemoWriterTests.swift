import CoreData
import XCTest

/// These tests build a Voice Memos library of their own from the OS's model, in a temporary folder.
/// They never open the real library.
final class VoiceMemoWriterTests: XCTestCase {
    private var root: URL!
    private var recordings: URL { root.appendingPathComponent("Recordings", isDirectory: true) }
    private var backups: URL { root.appendingPathComponent("Backups", isDirectory: true) }
    private var databaseURL: URL { recordings.appendingPathComponent("CloudRecordings.db") }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: VoiceMemoWriter.osModelDirectory.path),
            "This Mac has no Voice Memos model."
        )
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "VoiceMemoWriterTests-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try super.tearDownWithError()
    }

    /// The OS model as a Voice Memos library is made with it: `adjusted` applies what Voice Memos changes in code.
    private func model(version: String, adjusted: Bool = true) -> NSManagedObjectModel {
        let url = VoiceMemoWriter.osModelDirectory.appendingPathComponent("\(version).mom")
        let model = NSManagedObjectModel(contentsOf: url)!.copy() as! NSManagedObjectModel
        for entity in model.entities { entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self) }
        if adjusted && version == VoiceMemoWriter.supportedModelVersion {
            VoiceMemoWriter.applyRuntimeAdjustments(to: model)
        }
        return model
    }

    /// Makes a library with the given recordings: (uniqueID, title, deleted).
    private func makeLibrary(
        version: String = VoiceMemoWriter.supportedModelVersion,
        adjusted: Bool = true,
        _ rows: [(id: String, title: String, deleted: Bool)]
    ) throws {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model(version: version, adjusted: adjusted))
        try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: databaseURL,
            options: [NSPersistentHistoryTrackingKey: true]
        )
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.transactionAuthor = "VoiceMemos"
        try context.performAndWait {
            for row in rows {
                let object = NSEntityDescription.insertNewObject(forEntityName: "CloudRecording", into: context)
                object.setValue(row.id, forKey: "uniqueID")
                object.setValue(row.title, forKey: "encryptedTitle")
                object.setValue("2026-12-02T01:52:28Z", forKey: "customLabel")
                object.setValue(row.title, forKey: "customLabelForSorting")
                object.setValue(516, forKey: "flags")
                object.setValue(Date(), forKey: "date")
                object.setValue(row.deleted ? Date() : nil, forKey: "evictionDate")
            }
            try context.save()
        }
        for store in coordinator.persistentStores { try coordinator.remove(store) }
    }

    private func rename(_ id: String, expected: String? = nil, to title: String = "New name") -> VoiceMemoRenameResponse
    {
        VoiceMemoWriter.perform(
            VoiceMemoRenameRequest(uniqueID: id, expectedTitle: expected, title: title),
            recordingsDirectory: recordings,
            backupsDirectory: backups
        )
    }

    private var backupFolders: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)) ?? []
    }

    /// The titles and history authors in the library, read the way Voice Memos would.
    private func readLibrary() throws -> (
        titles: [String: String], flags: [String: Int64], authors: [String], updated: [String]
    ) {
        let coordinator = NSPersistentStoreCoordinator(
            managedObjectModel: model(version: VoiceMemoWriter.supportedModelVersion)
        )
        try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: databaseURL,
            options: [NSPersistentHistoryTrackingKey: true, NSReadOnlyPersistentStoreOption: true]
        )
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return try context.performAndWait {
            var titles: [String: String] = [:]
            var flags: [String: Int64] = [:]
            for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "CloudRecording")) {
                let id = object.value(forKey: "uniqueID") as! String
                titles[id] = object.value(forKey: "encryptedTitle") as? String
                flags[id] = (object.value(forKey: "flags") as? NSNumber)?.int64Value
            }
            let history = try context.execute(
                NSPersistentHistoryChangeRequest.fetchHistory(after: nil as NSPersistentHistoryToken?)
            )
            let transactions = (history as! NSPersistentHistoryResult).result as! [NSPersistentHistoryTransaction]
            let updated = transactions.filter { $0.author == "imcp" }
                .flatMap { $0.changes ?? [] }
                .flatMap { ($0.updatedProperties ?? []).map(\.name) }
            return (titles, flags, transactions.compactMap(\.author), updated.sorted())
        }
    }

    // MARK: -

    func testRenameWritesTitleAndHistoryAfterABackupOfTheOldLibrary() throws {
        try makeLibrary([("A", "Old A", false), ("B", "Old B", false)])
        let before = try Data(contentsOf: databaseURL)

        let response = rename("A", expected: "Old A", to: "  Shiny new title ")
        XCTAssertTrue(response.ok, response.error ?? "")
        XCTAssertEqual(response.before, "Old A")
        XCTAssertEqual(response.after, "Shiny new title")

        let folders = backupFolders
        XCTAssertEqual(folders.count, 1)
        XCTAssertEqual(
            response.backupPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
            folders.first?.resolvingSymlinksInPath().path
        )
        // The copy holds the library as it was before the write.
        XCTAssertEqual(try Data(contentsOf: folders[0].appendingPathComponent("CloudRecordings.db")), before)

        let library = try readLibrary()
        XCTAssertEqual(library.titles["A"], "Shiny new title")
        XCTAssertEqual(library.titles["B"], "Old B")
        XCTAssertEqual(library.authors, ["VoiceMemos", "imcp"])
        XCTAssertEqual(library.updated, ["customLabelForSorting", "encryptedTitle", "flags"])
        XCTAssertEqual(library.flags["A"], 524)
        XCTAssertEqual(library.flags["B"], 516)
    }

    func testRefusesAnotherModelVersionBeforeAnyCopyOrWrite() throws {
        // The OS now claims a model version that this code wasn't checked against.
        let momd = root.appendingPathComponent("Fake.momd")
        try FileManager.default.copyItem(at: VoiceMemoWriter.osModelDirectory, to: momd)
        let plistURL = momd.appendingPathComponent("VersionInfo.plist")
        var plist =
            try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as! [String: Any]
        plist["NSManagedObjectModel_CurrentVersionName"] = "VoiceMemos15"
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: plistURL)
        try makeLibrary([("A", "Old A", false)])

        let response = VoiceMemoWriter.perform(
            VoiceMemoRenameRequest(uniqueID: "A", expectedTitle: nil, title: "x"),
            recordingsDirectory: recordings,
            backupsDirectory: backups,
            modelDirectory: momd
        )
        XCTAssertFalse(response.ok)
        XCTAssertTrue(response.error?.contains("VoiceMemos15") == true, response.error ?? "")
        XCTAssertTrue(backupFolders.isEmpty)
    }

    func testRefusesALibraryMadeWithAnOlderModel() throws {
        try makeLibrary(version: "VoiceMemos13", [("A", "Old A", false)])
        let before = try Data(contentsOf: databaseURL)
        let response = rename("A")
        XCTAssertFalse(response.ok)
        XCTAssertTrue(response.error?.contains("wasn't made with model") == true, response.error ?? "")
        XCTAssertTrue(backupFolders.isEmpty)
        XCTAssertEqual(try Data(contentsOf: databaseURL), before)
    }

    /// A library whose `CloudRecording` entity is the file's, unadjusted, is not the one Voice Memos makes: refuse it.
    func testRefusesALibraryThatMatchesTheModelFileButNotWhatVoiceMemosOpens() throws {
        try makeLibrary(adjusted: false, [("A", "Old A", false)])
        let response = rename("A")
        XCTAssertFalse(response.ok)
        XCTAssertTrue(response.error?.contains("as Voice Memos opens it") == true, response.error ?? "")
        XCTAssertTrue(backupFolders.isEmpty)
    }

    func testRefusesNoMatchManyMatchesStaleTitleAndRecentlyDeleted() throws {
        try makeLibrary([("A", "Old A", false), ("D", "Twin", false), ("D", "Twin", false), ("X", "Gone", true)])
        let before = try Data(contentsOf: databaseURL)

        XCTAssertEqual(rename("nope").error, "No recording has that identifier, so nothing was changed.")
        XCTAssertEqual(rename("D").error, "More than one recording has that identifier, so nothing was changed.")
        XCTAssertEqual(
            rename("A", expected: "Something else").error,
            "The recording's title is no longer \"Something else\", so nothing was changed."
        )
        XCTAssertEqual(rename("X").error, "That recording is in Recently Deleted, so nothing was changed.")

        XCTAssertTrue(backupFolders.isEmpty)
        XCTAssertEqual(try Data(contentsOf: databaseURL), before)
    }

    func testTitleChecks() throws {
        XCTAssertThrowsError(try VoiceMemoWriter.validated(title: "   "))
        XCTAssertThrowsError(try VoiceMemoWriter.validated(title: "two\nlines"))
        XCTAssertThrowsError(try VoiceMemoWriter.validated(title: String(repeating: "a", count: 256)))
        XCTAssertEqual(try VoiceMemoWriter.validated(title: " ok "), "ok")
    }
}
