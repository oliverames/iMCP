import XCTest

final class NotesFolderResolverTests: XCTestCase {
    private typealias Entry = NotesFolderResolver.Entry

    private let entries = [
        Entry(id: "1", name: "📒 Personal", parentID: ""),
        Entry(id: "2", name: "Tattoos", parentID: "1"),
        Entry(id: "3", name: "🔖 Links", parentID: ""),
        Entry(id: "4", name: "💻 Tech", parentID: ""),
        Entry(id: "5", name: "Links", parentID: "4"),
        Entry(id: "6", name: "Work", parentID: ""),
        Entry(id: "7", name: "Archive", parentID: "6"),
        Entry(id: "8", name: "Archive", parentID: "1"),
        Entry(id: "9", name: "Résumé", parentID: ""),
    ]

    private func path(_ text: String, missing: Bool = false) throws -> [String] {
        try NotesFolderResolver.resolvedPath(
            NotesFolderPath.parse(text),
            in: entries,
            allowMissingLeaves: missing
        ).components
    }

    func testANestedFolderIsFoundByPlainNameAndByPath() throws {
        XCTAssertEqual(try path("Tattoos"), ["📒 Personal", "Tattoos"])
        XCTAssertEqual(try path("📒 Personal/Tattoos"), ["📒 Personal", "Tattoos"])
        XCTAssertEqual(try path("Personal/Tattoos"), ["📒 Personal", "Tattoos"])
    }

    func testALeadingEmojiIsIgnoredWhenThereIsNoExactMatch() throws {
        XCTAssertEqual(try path("personal"), ["📒 Personal"])
        XCTAssertEqual(try path("resume"), ["Résumé"])
        XCTAssertEqual(try path("Tech/Links"), ["💻 Tech", "Links"])
    }

    func testAnExactNameBeatsALooseOne() throws {
        // "🔖 Links" and the nested "Links" both match "Links" loosely; the exact one is only nested.
        XCTAssertEqual(try path("Links"), ["💻 Tech", "Links"])
        XCTAssertEqual(try path("🔖 Links"), ["🔖 Links"])
    }

    func testATopLevelNameKeepsWorkingWhenANestedFolderSharesIt() throws {
        let shared = entries + [Entry(id: "10", name: "Work", parentID: "1")]
        let found = try NotesFolderResolver.resolve(["work"], in: shared)
        XCTAssertEqual(found.id, "6")
    }

    func testSeveralMatchesAreRefusedWithTheirPaths() {
        XCTAssertThrowsError(try path("Archive")) { error in
            let message = (error as? NotesWriteError)?.errorDescription ?? ""
            XCTAssertTrue(message.contains("Work/Archive"), message)
            XCTAssertTrue(message.contains("📒 Personal/Archive"), message)
        }
        XCTAssertEqual(try path("Work/Archive"), ["Work", "Archive"])
    }

    func testAnUnknownFolderIsLeftForTheScriptToReport() throws {
        XCTAssertEqual(try path("Nope"), ["Nope"])
        XCTAssertEqual(try path("Work/Nope"), ["Work", "Nope"])
    }

    func testMissingLeavesKeepTheRealNamesOfTheFoldersThatExist() throws {
        XCTAssertEqual(try path("Personal/New/Deeper", missing: true), ["📒 Personal", "New", "Deeper"])
    }
}
