import Foundation
import XCTest

final class RemindersJournalTests: XCTestCase {
    private var directory: URL!
    private var originalOverride: URL?

    override func setUpWithError() throws {
        try super.setUpWithError()
        originalOverride = RemindersJournal.directoryOverride
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemindersJournalTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        RemindersJournal.directoryOverride = directory
    }

    override func tearDownWithError() throws {
        RemindersJournal.directoryOverride = originalOverride
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        try super.tearDownWithError()
    }

    func testOperationIDValidity() {
        XCTAssertFalse(RemindersJournal.operationIDValid(String(repeating: "a", count: 11)))
        XCTAssertTrue(RemindersJournal.operationIDValid(String(repeating: "a", count: 12)))
        XCTAssertTrue(RemindersJournal.operationIDValid(String(repeating: "a", count: 128)))
        XCTAssertFalse(RemindersJournal.operationIDValid(String(repeating: "a", count: 129)))
        XCTAssertFalse(RemindersJournal.operationIDValid(""))
        XCTAssertFalse(RemindersJournal.operationIDValid("has space in it"))
        XCTAssertFalse(RemindersJournal.operationIDValid("bad!chars!bad!"))
        XCTAssertFalse(RemindersJournal.operationIDValid("dots........"))
        XCTAssertTrue(RemindersJournal.operationIDValid("abc-def_1234"))
        XCTAssertTrue(RemindersJournal.operationIDValid("ABCDEF0123456789"))
    }

    func testDigestIsStableAcrossKeyOrder() {
        let first = RemindersJournal.digest(
            tool: "reminders_add",
            arguments: ["title": "Milk", "list": "Groceries"]
        )
        let reordered = RemindersJournal.digest(
            tool: "reminders_add",
            arguments: ["list": "Groceries", "title": "Milk"]
        )
        XCTAssertEqual(first, reordered)
        XCTAssertEqual(first.count, 64)
        XCTAssertTrue(first.allSatisfy { $0.isHexDigit && !$0.isUppercase })

        let differentArguments = RemindersJournal.digest(
            tool: "reminders_add",
            arguments: ["title": "Eggs", "list": "Groceries"]
        )
        XCTAssertNotEqual(first, differentArguments)

        let differentTool = RemindersJournal.digest(
            tool: "reminders_update",
            arguments: ["title": "Milk", "list": "Groceries"]
        )
        XCTAssertNotEqual(first, differentTool)
    }

    func testReserveStoreAndLookupLifecycle() throws {
        let operationID = "operation-0001"
        let arguments: [String: Any] = ["title": "Milk"]
        let digest = RemindersJournal.digest(tool: "reminders_add", arguments: arguments)
        let otherDigest = RemindersJournal.digest(
            tool: "reminders_add",
            arguments: ["title": "Eggs"]
        )

        XCTAssertEqual(
            try RemindersJournal.lookup(operationID: operationID, digest: digest),
            .miss
        )

        try RemindersJournal.reserve(operationID: operationID, digest: digest)
        XCTAssertEqual(
            try RemindersJournal.lookup(operationID: operationID, digest: digest),
            .uncertain
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("operations.json").path
            ),
            "the journal lives in the override directory"
        )

        let result: [String: Any] = ["identifier": "reminder-1", "status": "completed", "count": 1]
        try RemindersJournal.store(operationID: operationID, result: result)
        XCTAssertEqual(
            try RemindersJournal.lookup(operationID: operationID, digest: digest),
            .replay(result: result)
        )
        XCTAssertEqual(
            try RemindersJournal.lookup(operationID: operationID, digest: otherDigest),
            .conflict
        )
    }

    func testStoreWithoutReserveIsNoOp() throws {
        let operationID = "operation-0002"
        let digest = RemindersJournal.digest(tool: "reminders_add", arguments: ["title": "Milk"])

        try RemindersJournal.store(operationID: operationID, result: ["identifier": "reminder-1"])

        XCTAssertEqual(
            try RemindersJournal.lookup(operationID: operationID, digest: digest),
            .miss
        )
    }

    func testCorruptFileReadsAsMissAndReserveOverwrites() throws {
        let operationID = "operation-0003"
        let digest = RemindersJournal.digest(tool: "reminders_add", arguments: ["title": "Milk"])
        try Data("not json".utf8).write(to: directory.appendingPathComponent("operations.json"))

        XCTAssertEqual(
            try RemindersJournal.lookup(operationID: operationID, digest: digest),
            .miss
        )

        try RemindersJournal.reserve(operationID: operationID, digest: digest)
        XCTAssertEqual(
            try RemindersJournal.lookup(operationID: operationID, digest: digest),
            .uncertain
        )
    }

    func testReservePrunesToFiveHundredEntries() throws {
        var entries: [String: Any] = [:]
        for index in 0 ..< 501 {
            entries["seed-\(index)"] = ["digest": "d", "storedAt": Double(index)]
        }
        let data = try JSONSerialization.data(withJSONObject: entries)
        try data.write(to: directory.appendingPathComponent("operations.json"))

        try RemindersJournal.reserve(operationID: "operation-new", digest: "d")

        let stored =
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: directory.appendingPathComponent("operations.json"))
            ) as? [String: Any]
        XCTAssertEqual(stored?.count, 500)
        XCTAssertNil(stored?["seed-0"], "the oldest entry is pruned")
        XCTAssertNotNil(stored?["seed-500"])
        XCTAssertNotNil(stored?["operation-new"])
    }

    func testReserveIfAbsentDetectsConcurrentReservationAndConflict() throws {
        let operationID = "operation-0004"
        let digestA = RemindersJournal.digest(tool: "reminders_add", arguments: ["title": "A"])
        let digestB = RemindersJournal.digest(tool: "reminders_add", arguments: ["title": "B"])

        XCTAssertEqual(try RemindersJournal.reserveIfAbsent(operationID: operationID, digest: digestA), .miss)
        XCTAssertEqual(try RemindersJournal.reserveIfAbsent(operationID: operationID, digest: digestA), .uncertain)
        XCTAssertEqual(try RemindersJournal.reserveIfAbsent(operationID: operationID, digest: digestB), .conflict)
    }
}
