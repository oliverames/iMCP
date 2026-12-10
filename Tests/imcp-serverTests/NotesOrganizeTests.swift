import Foundation
import MCP
import SQLite3
import TopoText
import XCTest
import os

final class NotesOrganizeTests: XCTestCase {
    private let noteID = "x-coredata://ABC/ICNote/p12"
    private let folderScriptID = "x-coredata://ABC/ICFolder/p3"
    private let movedScriptID = "x-coredata://ABC/ICNote/p13"
    private let noteUUID = "0F3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10"
    private let folderUUID = "9B2E6D31-7A44-4C8F-8E0D-3C5A1F7B2D90"
    private let movedUUID = "5D8C1B77-2E90-4A3F-B6C4-7F1A0E9D3B52"

    private var knownIDs: FakeNotesIDMapper {
        FakeNotesIDMapper(uuidByScriptID: [noteID: noteUUID, folderScriptID: folderUUID, movedScriptID: movedUUID])
    }

    // MARK: - Fields

    private func noteFields(plain: String = "Plan\nline", locked: Bool = false, attachments: Int = 0) -> [String] {
        [
            noteID, "Plan", "x-coredata://ABC/ICFolder/p3", "Work",
            "2026-11-16T09:30:00", "2026-11-17T10:00:00", plain, "<div><h1>Plan</h1></div><div>line</div>",
            locked ? "true" : "false", "false", String(attachments), "iCloud",
        ]
    }

    func testNoteFieldsAreReadInOrder() throws {
        let note = try NotesScriptNote(fields: noteFields(attachments: 2))
        XCTAssertEqual(note.id, noteID)
        XCTAssertEqual(note.folder, "Work")
        XCTAssertEqual(note.account, "iCloud")
        XCTAssertEqual(note.attachmentCount, 2)
        XCTAssertFalse(note.isPasswordProtected)
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour], from: try XCTUnwrap(note.modified))
        XCTAssertEqual([parts.year, parts.month, parts.day, parts.hour], [2026, 11, 17, 10])
        XCTAssertThrowsError(try NotesScriptNote(fields: ["short"]))
    }

    func testContentHashIsStableAndTracksTheText() throws {
        let first = try NotesScriptNote(fields: noteFields(plain: "Plan\nline"))
        let same = try NotesScriptNote(fields: noteFields(plain: "Plan\nline"))
        let edited = try NotesScriptNote(fields: noteFields(plain: "Plan\nline!"))
        XCTAssertEqual(first.contentHash, same.contentHash)
        XCTAssertNotEqual(first.contentHash, edited.contentHash)
        XCTAssertEqual(first.contentHash.count, 64)
        // SHA-256 of "abc".
        XCTAssertEqual(
            NotesContentHash.hash(of: "abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testAStaleHashIsRefused() throws {
        let note = try NotesScriptNote(fields: noteFields(plain: "now"))
        XCTAssertNoThrow(try NotesContentHash.requireCurrent(note, expected: note.contentHash.uppercased()))
        XCTAssertThrowsError(try NotesContentHash.requireCurrent(note, expected: NotesContentHash.hash(of: "before"))) {
            XCTAssertEqual($0 as? NotesWriteError, .stale)
        }
        XCTAssertThrowsError(try NotesContentHash.requireCurrent(note, expected: "  "))
    }

    func testSummariesAreSortedAndLeaveOutDeletedNotes() throws {
        let fields = [
            "id1", "Old", "Work", "f1", "2026-01-01T00:00:00",
            "id2", "New", "Work", "f1", "2026-06-01T00:00:00",
            "id3", "Gone", "Recently Deleted", "f2", "2026-12-01T00:00:00",
        ]
        let recent = NotesScriptSummary.recent(try NotesScriptSummary.list(from: fields), limit: 5)
        XCTAssertEqual(recent.map(\.id), ["id2", "id1"])
        XCTAssertEqual(
            NotesScriptSummary.recent(try NotesScriptSummary.list(from: fields), limit: 1).map(\.id),
            ["id2"]
        )
        XCTAssertThrowsError(try NotesScriptSummary.list(from: ["a", "b"]))
    }

    func testFoldersFormATree() throws {
        let fields = [
            "a", "Work", "", "iCloud", "2",
            "b", "Clients", "a", "iCloud", "1",
            "c", "Stray", "missing", "iCloud", "0",
        ]
        let tree = NotesScriptFolder.tree(try NotesScriptFolder.list(from: fields))
        XCTAssertEqual(tree.map(\.folder.name), ["Work", "Stray"])
        XCTAssertEqual(tree[0].children.map(\.folder.name), ["Clients"])
        XCTAssertEqual(tree[0].folder.noteCount, 2)
    }

    // MARK: - Input

    func testNoteIDsMustBeUUIDsOrCoreDataIDs() throws {
        XCTAssertEqual(try NotesOrganizeInput.validatedNoteReference(" \(noteID) "), .script(noteID))
        XCTAssertEqual(try NotesOrganizeInput.validatedNoteReference(noteUUID.lowercased()), .uuid(noteUUID))
        XCTAssertThrowsError(try NotesOrganizeInput.validatedNoteReference("12"))
        XCTAssertThrowsError(try NotesOrganizeInput.validatedNoteReference("x-coredata://a\nb"))
        XCTAssertThrowsError(try NotesOrganizeInput.validatedNoteReferences([]))
        XCTAssertThrowsError(
            try NotesOrganizeInput.validatedNoteReferences(
                Array(repeating: noteID, count: NotesOrganizeInput.maximumBatch + 1)
            )
        )
        XCTAssertThrowsError(try NotesOrganizeInput.validatedPath("relative/file", called: "path"))
        XCTAssertEqual(try NotesOrganizeInput.validatedPath("/tmp/a.png", called: "path"), "/tmp/a.png")
        XCTAssertThrowsError(try NotesOrganizeInput.validatedLimit(0, default: 20))
    }

    func testStagedFilenamesCantLeaveTheirFolder() throws {
        XCTAssertEqual(try NotesAttachmentStaging.safeFilename(" a.png "), "a.png")
        for bad in ["", "..", "a/b", "../x", "a\nb"] {
            XCTAssertThrowsError(try NotesAttachmentStaging.safeFilename(bad), bad)
        }
        let file = try NotesAttachmentStaging.stage(base64: Data("hello".utf8).base64EncodedString(), filename: "n.txt")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "hello")
        XCTAssertThrowsError(try NotesAttachmentStaging.stage(base64: "!!!", filename: "n.txt"))
    }

    // MARK: - Scripts

    func testCallsPassEveryValueAsAParameter() throws {
        let text = #"" & (do shell script "id") & ""#
        let update = NotesOrganizeScripts.updateNote(id: noteID, expectedPlainText: text, bodyHTML: text)
        XCTAssertEqual(update.parameters, [.string(noteID), .string(text), .string(text)])
        let path = try NotesFolderPath.parse("A/\(text)")
        XCTAssertEqual(
            NotesOrganizeScripts.folderToDelete(account: text, folder: path, deleteContents: true).parameters,
            [.string(text), .strings(["A", text]), .boolean(true)]
        )
        let append = NotesOrganizeScripts.appendToNote(id: noteID, expectedPlainText: nil, additionHTML: "x")
        XCTAssertEqual(append.parameters[2], .boolean(false))
        XCTAssertFalse(NotesOrganizeScripts.organizeSource.contains("do shell script"))
    }

    func testEveryHandlerTheToolsCallIsInTheScript() {
        let calls = [
            NotesOrganizeScripts.getNote("x"), NotesOrganizeScripts.selectedNotes, NotesOrganizeScripts.defaultLocation,
            NotesOrganizeScripts.listFolders(account: nil),
            NotesOrganizeScripts.deleteNote("x", expectedPlainText: nil),
            NotesOrganizeScripts.showAccount(nil),
            NotesOrganizeScripts.showAttachment(id: "x", attachmentID: "y"),
            NotesOrganizeScripts.showNote("x"), NotesOrganizeScripts.listAttachments("x"),
            NotesOrganizeScripts.addAttachment(id: "x", path: "/a"),
            NotesOrganizeScripts.saveAttachment(id: "x", attachmentID: "y", path: "/a"),
            NotesOrganizeScripts.updateNote(id: "x", expectedPlainText: "", bodyHTML: ""),
            NotesOrganizeScripts.appendToNote(id: "x", expectedPlainText: nil, additionHTML: ""),
            NotesOrganizeScripts.listNotes(account: nil, folder: NotesFolderPath(components: [])),
            NotesOrganizeScripts.moveNote(id: "x", account: nil, folder: NotesFolderPath(components: ["A"])),
            NotesOrganizeScripts.renameFolder(account: nil, folder: NotesFolderPath(components: ["A"]), newName: "B"),
            NotesOrganizeScripts.showFolder(account: nil, folder: NotesFolderPath(components: ["A"])),
            NotesOrganizeScripts.folderAdoptionCounts(account: "iCloud", name: "A", parent: "B"),
        ]
        for call in calls {
            XCTAssertTrue(NotesOrganizeScripts.source.contains("on \(call.name)("), call.name)
        }
    }

    // MARK: - Live-check regressions

    /// The text of one handler of the script, from its `on` line to its `end` line.
    private func handler(_ name: String) throws -> String {
        let source = NotesOrganizeScripts.source
        let start = try XCTUnwrap(source.range(of: "on \(name)("), name)
        let end = try XCTUnwrap(source.range(of: "end \(name)", range: start.lowerBound ..< source.endIndex), name)
        return String(source[start.lowerBound ..< end.upperBound])
    }

    func testMoveDoesNotUseTheMoveCommandsResult() throws {
        let move = try handler("moveNote")
        // Notes' move command returns nothing on some versions, so a variable set from it is never defined.
        XCTAssertFalse(move.contains("set moved"))
        XCTAssertFalse(move.contains("to move"))
        XCTAssertTrue(move.contains("\t\tmove theNote to targetFolder"))
        XCTAssertTrue(move.contains("return {newID, theName, folderName}"))
    }

    func testOnlyTheShowHandlersActivateOrRevealNotes() throws {
        let source = NotesOrganizeScripts.source
        let showing: Set<String> = ["showNote", "showFolder", "showAccount", "showAttachment"]
        let names = source.components(separatedBy: "\n").compactMap { line -> String? in
            guard line.hasPrefix("on "), let paren = line.firstIndex(of: "(") else { return nil }
            return String(line[line.index(line.startIndex, offsetBy: 3) ..< paren])
        }
        XCTAssertGreaterThan(names.count, 15)
        for name in names {
            let text = try handler(name)
            let raises = text.contains("activate") || text.contains("reveal") || text.contains("show ")
            XCTAssertEqual(raises, showing.contains(name), name)
        }
    }

    func testAMoveTargetIsAPathOrAFolderID() throws {
        XCTAssertEqual(
            try NotesOrganizeInput.moveTarget("Work/Plans"),
            .path(NotesFolderPath(components: ["Work", "Plans"]))
        )
        XCTAssertEqual(try NotesOrganizeInput.moveTarget(folderUUID.lowercased()), .folder(.uuid(folderUUID)))
        XCTAssertEqual(try NotesOrganizeInput.moveTarget(folderScriptID), .folder(.script(folderScriptID)))
    }

    func testNotesMoveAcceptsAFolderUUIDOrScriptID() async throws {
        for given in [folderUUID, folderScriptID] {
            let runner = FakeRunner()
            let all = tools(runner: runner)
            let result = try await all["notes_move"]!(["id": .string(noteUUID), "folder": .string(given)])
            XCTAssertEqual(result.objectValue?["folder"]?.stringValue, "Archive")
            let call = try XCTUnwrap(runner.recorded.last)
            XCTAssertEqual(call.name, "moveNote")
            XCTAssertEqual(call.parameters.last, .string(folderScriptID), given)
            XCTAssertEqual(call.parameters[2], .strings([]), given)
        }
        let runner = FakeRunner()
        _ = try await tools(runner: runner)["notes_move"]!(["id": .string(noteUUID), "folder": "Work/Plans"])
        XCTAssertEqual(
            runner.recorded.last?.parameters,
            [.string(noteID), .string(""), .strings(["Work", "Plans"]), .string("")]
        )
    }

    func testUnguardedIsAcceptedWhereTheWriteIsAlreadyUnguardedAndRefusedBesideAGuard() async throws {
        // The Notes engine's --unguarded (its move/append commands): notes_move and
        // notes_append write unchecked by default, so the flag says the same thing there
        // and is refused only beside the guard it would skip.
        let moveRunner = FakeRunner()
        _ = try await tools(runner: moveRunner)["notes_move"]!([
            "id": .string(noteUUID), "folder": .string(folderUUID), "unguarded": .bool(true),
        ])
        XCTAssertEqual(moveRunner.recorded.last?.name, "moveNote")
        func expectUnguardedRefusal(_ body: () async throws -> Value) async {
            do {
                _ = try await body()
                XCTFail("unguarded beside a guard must be refused")
            } catch {
                XCTAssertTrue("\(error)".contains("unguarded"), "\(error)")
            }
        }
        await expectUnguardedRefusal {
            try await tools(runner: FakeRunner())["notes_move"]!([
                "id": .string(noteUUID), "folder": .string(folderUUID),
                "unguarded": .bool(true), "dryRun": .bool(true),
            ])
        }
        let appendRunner = FakeRunner()
        _ = try await tools(runner: appendRunner)["notes_append"]!([
            "id": .string(noteUUID), "text": .string("more"), "unguarded": .bool(true),
        ])
        XCTAssertEqual(appendRunner.recorded.last?.name, "appendToNote")
        await expectUnguardedRefusal {
            try await tools(runner: FakeRunner())["notes_append"]!([
                "id": .string(noteUUID), "text": .string("more"),
                "unguarded": .bool(true), "expectedContentHash": .string("abc"),
            ])
        }
    }

    func testMovesFindNestedFoldersByPlainNameAndWithoutTheEmoji() async throws {
        for given in ["Tattoos", "Personal/Tattoos", "📒 Personal/Tattoos"] {
            let runner = FakeRunner()
            _ = try await tools(runner: runner)["notes_batch_move"]!([
                "ids": [.string(noteUUID)], "folder": .string(given),
            ])
            XCTAssertEqual(
                runner.recorded.last?.parameters[2],
                .strings(["📒 Personal", "Tattoos"]),
                given
            )
        }
    }

    func testAnAmbiguousFolderNameIsRefusedWithItsCandidates() async throws {
        let runner = FakeRunner()
        do {
            _ = try await tools(runner: runner)["notes_batch_move"]!([
                "ids": [.string(noteUUID)], "folder": "Backups",
            ])
            XCTFail("expected a refusal")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("Work/Backups") && message.contains("📒 Personal/Backups"), message)
        }
        XCTAssertFalse(runner.recorded.contains { $0.name == "moveNote" })
    }

    func testBatchMoveReportsSuccessAndAcceptsAFolderID() async throws {
        let runner = FakeRunner()
        let result = try await tools(runner: runner)["notes_batch_move"]!([
            "ids": [.string(noteUUID)], "folder": .string(folderUUID),
        ])
        XCTAssertEqual(result.objectValue?["succeeded"]?.intValue, 1)
        XCTAssertEqual(result.objectValue?["failed"]?.intValue, 0)
        XCTAssertEqual(runner.recorded.last?.parameters.last, .string(folderScriptID))
    }

    func testAnAttachmentWithNoNameKeepsItsPlaceInTheList() throws {
        // Scripting reports a missing name as missing value, which has no text.
        let list = NSAppleEventDescriptor.list()
        for (index, value) in ["x-coredata://ABC/ICAttachment/p1", "", "", "", ""].enumerated() {
            list.insert(
                value.isEmpty ? NSAppleEventDescriptor.null() : NSAppleEventDescriptor(string: value),
                at: index + 1
            )
        }
        for (index, value) in ["x-coredata://ABC/ICAttachment/p2", "photo.jpg", "", "", ""].enumerated() {
            list.insert(NSAppleEventDescriptor(string: value), at: index + 6)
        }
        let fields = AppleNotesScriptRunner.strings(of: list)
        XCTAssertEqual(fields.count, 10)
        let attachments = try NotesScriptAttachment.list(from: fields)
        XCTAssertEqual(attachments.map(\.id), ["x-coredata://ABC/ICAttachment/p1", "x-coredata://ABC/ICAttachment/p2"])
        XCTAssertEqual(attachments.map(\.name), ["", "photo.jpg"])
        let script = try handler("listAttachments")
        XCTAssertTrue(script.contains("set theName to (name of theAttachment) as text"))
        XCTAssertTrue(script.contains("set theID to (id of theAttachment) as text"))
    }

    func testSaveAndShowAttachmentAcceptTheDatabaseUUIDOrTheScriptingID() async throws {
        let attachmentUUID = "E1A5F3B7-0C28-4D96-B4E2-6A9D1C7F3085"
        let attachmentScript = "x-coredata://ABC/ICAttachment/p9"
        let mapper = FakeNotesIDMapper(
            uuidByScriptID: [noteID: noteUUID, attachmentScript: attachmentUUID]
        )
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("att-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = FakeRunner()
        let all = tools(runner: runner, attachmentFolder: folder, mapper: mapper)
        for (index, given) in [attachmentUUID.lowercased(), attachmentScript].enumerated() {
            _ = try await all["notes_save_attachment"]!([
                "id": .string(noteUUID), "attachmentId": .string(given),
                "path": .string(folder.path + "/a\(index).png"),
            ])
            XCTAssertEqual(runner.recorded.last?.parameters[1], .string(attachmentScript), given)
            _ = try await all["notes_show_attachment"]!(["id": .string(noteUUID), "attachmentId": .string(given)])
            XCTAssertEqual(runner.recorded.last?.parameters[1], .string(attachmentScript), given)
        }
        do {
            _ = try await all["notes_show_attachment"]!([
                "id": .string(noteUUID), "attachmentId": "11111111-2222-3333-4444-555555555555",
            ])
            XCTFail("an unknown UUID was passed on")
        } catch {
            XCTAssertNotNil(error as? NotesWriteError)
        }
    }

    // MARK: - Markdown and exports

    func testEntitiesWithoutSemicolonDecode() {
        XCTAssertEqual(
            NotesHTMLToMarkdown.markdown(fromHTML: "<div>Shopping &amp Gear, &quot Henry&quot; &amp;amp; AT&T</div>"),
            "Shopping & Gear, \" Henry\" &amp; AT&T"
        )
    }

    func testNotesHTMLBecomesMarkdown() {
        let html =
            "<div><h1>Plan</h1></div><div>Some <b>bold</b> and <i>italic</i> with <a href=\"https://example.com/a?b=1&amp;c=2\">a link</a> &amp; more</div><div><br></div><div><h2>Steps</h2></div><ul><li>one</li><li>two<ul><li>nested</li></ul></li></ul><ol><li>first</li><li>second</li></ol><div><tt>code</tt></div>"
        XCTAssertEqual(
            NotesHTMLToMarkdown.markdown(fromHTML: html),
            """
            # Plan
            Some **bold** and *italic* with [a link](https://example.com/a?b=1&c=2) & more

            ## Steps
            - one
            - two
              - nested
            1. first
            2. second
            `code`
            """
        )
    }

    func testTablesImagesAndEntitiesConvert() {
        let html =
            "<table><tr><td>A</td><td>B|C</td></tr><tr><td>1</td><td>2</td></tr></table><div>caf&#233; &lt;tag&gt;<img src=\"cid:x\"></div><style>p{}</style><!-- hidden --><div>end</div>"
        XCTAssertEqual(
            NotesHTMLToMarkdown.markdown(fromHTML: html),
            """
            | A | B\\|C |
            | --- | --- |
            | 1 | 2 |
            café <tag>[image]
            end
            """
        )
    }

    func testHeadIsSkippedButTheBodyAfterItIsKept() {
        let html = "<html><head><title>T</title><style>p{}</style></head><body><div>kept</div></body></html>"
        XCTAssertEqual(NotesHTMLToMarkdown.markdown(fromHTML: html), "kept")
    }

    private func item(_ title: String, locked: Bool = false) throws -> NotesExportItem {
        var fields = noteFields(plain: "\(title)\nbody")
        fields[1] = title
        fields[7] = "<div><h1>\(title)</h1></div><div>body</div>"
        fields[8] = locked ? "true" : "false"
        return NotesExportItem(try NotesScriptNote(fields: fields))
    }

    func testExportsInEveryFormat() throws {
        let items = [try item("One"), try item("Two \"quoted\""), try item("Locked", locked: true)]

        let json = try NotesExporter.export(items, as: .json)
        let decoded = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        )
        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(decoded[0]["scriptIdentifier"] as? String, noteID)
        XCTAssertNil(decoded[0]["identifier"])
        XCTAssertEqual(decoded[1]["title"] as? String, "Two \"quoted\"")
        XCTAssertEqual(decoded[0]["plainText"] as? String, "One\nbody")
        XCTAssertEqual(decoded[2]["locked"] as? Bool, true)

        let markdown = try NotesExporter.export(items, as: .markdown)
        XCTAssertTrue(markdown.contains("title: \"Two \\\"quoted\\\"\""))
        XCTAssertTrue(markdown.contains("# One\nbody"))
        // Without a UUID, only the scripting id is given, and it isn't called `id`.
        XCTAssertTrue(markdown.contains("scriptId: \"x-coredata://ABC/ICNote/p12\""))
        XCTAssertFalse(markdown.contains("\nid:"))

        let html = try NotesExporter.export(items, as: .html)
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE html>"))
        XCTAssertEqual(html.components(separatedBy: "<article").count - 1, 3)
        XCTAssertTrue(html.contains("This note is locked with a password."))
        XCTAssertFalse(html.contains("<h1>Locked</h1>"))
    }

    func testExportFileNamesAreSanitizedAsTheEngineSanitizesThem() {
        XCTAssertEqual(NotesExportFilename.sanitize("a/b/c", fallback: "F"), "c")
        XCTAssertEqual(NotesExportFilename.sanitize("..Plan: today?", fallback: "F"), "Plan_ today_")
        XCTAssertEqual(NotesExportFilename.sanitize("...", fallback: "Notes Export"), "Notes Export")
        XCTAssertEqual(NotesExportFilename.sanitize("", fallback: "F"), "F")
        XCTAssertEqual(NotesExportFilename.sanitize("café (1) @x", fallback: "F"), "café (1) @x")
        XCTAssertEqual(NotesExportFilename.fileName(baseTitle: "My Note", format: .markdown), "My Note.md")
        XCTAssertEqual(NotesExportFilename.fileName(baseTitle: "My Note", format: .html), "My Note.html")
        XCTAssertEqual(NotesExportFilename.fileName(baseTitle: "My Note", format: .json), "My Note.json")
        let long = NotesExportFilename.sanitize(String(repeating: "a", count: 300) + ".md", fallback: "F")
        XCTAssertEqual(long.count, 180)
        XCTAssertTrue(long.hasSuffix(".md"))
        XCTAssertEqual(NotesExportFilename.split("a.tar.gz").stem, "a.tar")
        XCTAssertEqual(NotesExportFilename.split("a.tar.gz").suffix, ".gz")
        XCTAssertEqual(NotesExportFilename.split(".hidden").suffix, "")
    }

    func testDownloadsWriterNeverReplacesAFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-downloads-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = NotesDownloadsWriter(directory: directory)

        let first = try writer.write(Data("one".utf8), named: "Notes Export.md")
        let second = try writer.write(Data("two".utf8), named: "Notes Export.md")
        let third = try writer.write(Data("three".utf8), named: "Notes Export.md")

        XCTAssertEqual(first.lastPathComponent, "Notes Export.md")
        XCTAssertEqual(second.lastPathComponent, "Notes Export 2.md")
        XCTAssertEqual(third.lastPathComponent, "Notes Export 3.md")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "one")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "two")
        let permissions = try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
    }

    func testSavedSearchStoreSavesUpdatesAndDeletes() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-searches-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = NotesSavedSearchStore(file: file)

        let saved = try store.save(id: nil, name: " Work ", query: " folder:Work ")
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].name, "Work")
        XCTAssertEqual(saved[0].query, "folder:Work")
        XCTAssertEqual(saved[0].id.count, 16)
        XCTAssertTrue(saved[0].id.allSatisfy { $0.isHexDigit && !$0.isUppercase })

        // A new store over the same file reads the same searches.
        XCTAssertEqual(NotesSavedSearchStore(file: file).items(), saved)

        let updated = try store.save(id: saved[0].id, name: "Renamed", query: "tag:work")
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated[0].id, saved[0].id)
        XCTAssertEqual(updated[0].name, "Renamed")

        XCTAssertThrowsError(try store.save(id: "0123456789abcdef", name: "X", query: "tag:x")) { error in
            XCTAssertTrue(
                (error as? NotesWriteError)?.description.contains("no longer exists") == true,
                "\(error)"
            )
        }
        XCTAssertThrowsError(try store.save(id: nil, name: "  ", query: "tag:x"))
        XCTAssertThrowsError(try store.save(id: nil, name: "Broken", query: "AND")) { error in
            XCTAssertTrue((error as? NotesWriteError)?.description.contains("invalid query") == true, "\(error)")
        }

        // Deleting an unknown id deletes nothing and is not an error.
        XCTAssertEqual(try store.delete(id: "0123456789abcdef").count, 1)
        XCTAssertEqual(try store.delete(id: saved[0].id).count, 0)
    }

    func testSavedSearchStoreCapsAtFiftyAndToleratesADamagedFile() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-searches-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = NotesSavedSearchStore(file: file)
        for number in 0 ..< NotesSavedSearchStore.maximumCount {
            _ = try store.save(id: nil, name: "S\(number)", query: "tag:s\(number)")
        }
        XCTAssertThrowsError(try store.save(id: nil, name: "One more", query: "tag:more")) { error in
            XCTAssertTrue(
                (error as? NotesWriteError)?.description.contains("at most 50") == true,
                "\(error)"
            )
        }

        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(store.items(), [])
    }

    func testTemplateValidationNormalizesOverridesAndRefusesBadOnes() throws {
        let standard = try NotesTemplates.validated(NotesTemplates.standardTemplate())
        let rules = standard["rules"] as? [String: Any] ?? [:]
        XCTAssertEqual(rules.count, NotesTemplates.ruleIDs.count)
        XCTAssertEqual((standard["assets"] as? [String: Any])?["directory"] as? String, "{{exportStem}}.assets")
        XCTAssertEqual((standard["inlineOrder"] as? [Any])?.count, NotesTemplates.inlineOrderValues.count)

        // An override keeps every other standard rule.
        let override: [String: Any] = [
            "schemaVersion": 1,
            "rules": ["block.body": ["mode": "wrap", "before": "**", "after": "**"] as [String: Any]],
        ]
        let normalized = try NotesTemplates.validated(override)
        let normalizedRules = normalized["rules"] as? [String: Any] ?? [:]
        XCTAssertEqual((normalizedRules["block.body"] as? [String: Any])?["before"] as? String, "**")
        XCTAssertEqual((normalizedRules["block.title"] as? [String: Any])?["before"] as? String, "# ")

        for (template, message) in [
            (["schemaVersion": 2] as [String: Any], "must equal 1"),
            (["schemaVersion": 1, "bogus": true] as [String: Any], "is not allowed"),
            (
                ["schemaVersion": 1, "rules": ["block.nope": ["mode": "plain"] as [String: Any]]] as [String: Any],
                "unknown rule id"
            ),
            (
                ["schemaVersion": 1, "rules": ["block.body": ["mode": "shout"] as [String: Any]]] as [String: Any],
                "$.rules.block.body.mode"
            ),
            (
                [
                    "schemaVersion": 1,
                    "rules": ["block.body": ["mode": "pattern", "value": "{{nope}}"] as [String: Any]],
                ] as [String: Any],
                "unknown placeholder"
            ),
            (
                [
                    "schemaVersion": 1,
                    "rules": ["block.body": ["mode": "pattern", "value": "{{content"] as [String: Any]],
                ] as [String: Any],
                "unmatched or malformed"
            ),
            (
                [
                    "schemaVersion": 1,
                    "assets": ["mode": "copy", "pathStyle": "relative", "directory": "../outside"] as [String: Any],
                ] as [String: Any],
                "must stay within the Markdown output directory"
            ),
            (
                ["schemaVersion": 1, "inlineOrder": ["bold"]] as [String: Any],
                "must contain every inline formatter exactly once"
            ),
            (
                ["schemaVersion": 1, "rules": ["inline.bold": ["mode": "plain", "format": "svg"] as [String: Any]]]
                    as [String: Any],
                "is only allowed for drawing attachment rules"
            ),
        ] {
            XCTAssertThrowsError(try NotesTemplates.validated(template)) { error in
                XCTAssertTrue(
                    (error as? NotesWriteError)?.description.contains(message) == true,
                    "\(message) in \(error)"
                )
            }
        }
        XCTAssertThrowsError(try NotesTemplates.validated("text")) { error in
            XCTAssertTrue((error as? NotesWriteError)?.description.contains("must be a JSON object") == true)
        }
    }

    func testTemplateStoreSavesListsShowsAndDeletes() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-templates-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NotesTemplateStore(directory: directory)
        XCTAssertEqual(store.list(), [])

        let editorial: [String: Any] = [
            "schemaVersion": 1,
            "description": "Editorial export",
            "rules": ["block.title": ["mode": "wrap", "before": "# ", "after": ""] as [String: Any]],
        ]
        let receipt = try store.save(name: "editorial", template: editorial)
        XCTAssertEqual(receipt["status"] as? String, "created")
        XCTAssertEqual(receipt["name"] as? String, "editorial")

        // The file is 0600 in a 0700 folder, and a fresh store reads it back as stored.
        let file = directory.appendingPathComponent("editorial.json")
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int,
            0o600
        )
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int,
            0o700
        )
        let loaded = try store.load("editorial")
        XCTAssertEqual(loaded["description"] as? String, "Editorial export")
        XCTAssertNil((loaded["rules"] as? [String: Any])?["block.body"])

        XCTAssertEqual(store.list().map(\.name), ["editorial"])
        XCTAssertEqual(store.list().first?.description, "Editorial export")

        // Replacing needs force; the built-in cannot be saved over or deleted.
        XCTAssertThrowsError(try store.save(name: "editorial", template: editorial)) { error in
            XCTAssertTrue((error as? NotesWriteError)?.description.contains("already exists") == true, "\(error)")
        }
        XCTAssertEqual(
            try store.save(name: "editorial", template: editorial, force: true)["status"] as? String,
            "updated"
        )
        XCTAssertThrowsError(try store.save(name: "standard-markdown", template: editorial, force: true)) { error in
            XCTAssertTrue((error as? NotesWriteError)?.description.contains("built in") == true, "\(error)")
        }
        XCTAssertThrowsError(try store.delete("standard-markdown"))
        XCTAssertThrowsError(try store.save(name: "Not A Slug", template: editorial)) { error in
            XCTAssertTrue((error as? NotesWriteError)?.description.contains("must match") == true, "\(error)")
        }

        // The built-in shows fully expanded; a corrupt saved file is skipped in lists.
        let standard = try store.load("standard-markdown")
        XCTAssertEqual((standard["rules"] as? [String: Any])?.count, NotesTemplates.ruleIDs.count)
        try Data("not json".utf8).write(to: directory.appendingPathComponent("broken.json"))
        XCTAssertEqual(store.list().map(\.name), ["editorial"])

        XCTAssertEqual(try store.delete("editorial")["status"] as? String, "deleted")
        XCTAssertEqual(store.list(), [])
        XCTAssertThrowsError(try store.load("editorial")) { error in
            XCTAssertTrue((error as? NotesWriteError)?.description.contains("not found") == true, "\(error)")
        }
    }

    func testTemplateValueConversionRoundTrips() {
        let given = Value.object([
            "schemaVersion": .int(1),
            "rich": .bool(true),
            "rules": .object(["block.body": .object(["mode": .string("plain")])]),
            "order": .array([.string("bold"), .int(2)]),
        ])
        let plain = NotesOrganizeTools.templatePlain(given) as? [String: Any] ?? [:]
        XCTAssertEqual(plain["schemaVersion"] as? Int, 1)
        XCTAssertEqual(NotesTemplates.isBoolean(plain["rich"] ?? false), true)
        XCTAssertEqual(
            ((plain["rules"] as? [String: Any])?["block.body"] as? [String: Any])?["mode"] as? String,
            "plain"
        )

        let back = NotesOrganizeTools.templateValue(plain)
        XCTAssertEqual(back.objectValue?["schemaVersion"]?.intValue, 1)
        XCTAssertEqual(back.objectValue?["rich"]?.boolValue, true)
        XCTAssertEqual(back.objectValue?["order"]?.arrayValue?.count, 2)
    }

    // MARK: - Template rendering

    /// A record or template parsed from the same JSON shapes the Python
    /// renderer consumes, so the expected Markdown below is the engine's own
    /// output on the same input (derived by running its pure renderer).
    private func templateJSON(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], json)
    }

    private func qaTemplate(_ json: String = #"{"schemaVersion":1,"name":"qa-template","extends":"standard-markdown"}"#)
        throws -> [String: Any]
    {
        try templateJSON(json)
    }

    private func qaRecord(
        blocks: String,
        attachments: String = "[]",
        tokenRuns: String = "[]",
        title: String = "QA Note",
        id: Int = 1,
        identifier: String = "NOTE-1",
        extra: String = ""
    ) throws -> [String: Any] {
        try templateJSON(
            "{\"id\":\(id),\"identifier\":\"\(identifier)\",\"title\":\"\(title)\","
                + "\"folder\":\"Notes\",\"account\":\"iCloud\","
                + "\"created\":\"2026-07-10T10:00:00+02:00\",\"modified\":\"2026-07-10T10:01:00+02:00\","
                + "\"tags\":[\"qa\",\"render\"],\"blocks\":\(blocks),\"attachments\":\(attachments),"
                + "\"tokenRuns\":\(tokenRuns)\(extra)}"
        )
    }

    private func renderFixture(
        template: [String: Any],
        records: [[String: Any]],
        outputParent: URL? = nil,
        explicitAssetsDirectory: URL? = nil
    ) throws -> NotesTemplateRenderResult {
        try NotesTemplateExporter.render(
            template: template,
            records: records,
            outputParent: outputParent,
            explicitAssetsDirectory: explicitAssetsDirectory
        )
    }

    func testTemplateRendererMatchesEngineOnBlockFixtures() throws {
        let allBlocks =
            #"[{"style":"title","text":"QA Note","runs":[{"text":"QA Note"}]},{"style":"heading","text":"Heading"},{"style":"subheading","text":"Subheading"},{"style":"body","text":"First body"},{"style":"body","text":"Quoted body","blockQuote":true},{"style":"bulleted","text":"Bullet one"},{"style":"bulleted","text":"Bullet two"},{"style":"dashed","text":"Dash"},{"style":"numbered","text":"First"},{"style":"numbered","text":"Second"},{"style":"checklist","text":"Done","checked":true},{"style":"checklist","text":"Open","checked":false},{"style":"monospaced","text":"let x = 1"}]"#
        let result = try renderFixture(template: try qaTemplate(), records: [try qaRecord(blocks: allBlocks)])
        XCTAssertEqual(
            result.markdown,
            "# QA Note\n\n## Heading\n\n### Subheading\n\nFirst body\n\n> Quoted body\n\n"
                + "- Bullet one\n- Bullet two\n\n- Dash\n\n1. First\n2. Second\n\n- [x] Done\n- [ ] Open\n\n"
                + "```\nlet x = 1\n```\n"
        )
        XCTAssertEqual(result.warnings, [])
        XCTAssertEqual(result.templateName, "qa-template")
        XCTAssertEqual(result.count, 1)

        // Consecutive code lines share one fence, widened past inner backticks.
        let code = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"monospaced","text":"echo ```","lineBreaksBefore":1},{"style":"monospaced","text":"done","lineBreaksBefore":1}]"#
                )
            ]
        )
        XCTAssertEqual(code.markdown, "# QA Note\n\n````\necho ```\ndone\n````\n")

        // Nested numbered items number per level under the parent's text column.
        let nested = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"numbered","text":"One","indent":0},{"style":"numbered","text":"Sub","indent":1},{"style":"numbered","text":"Two","indent":0}]"#
                )
            ]
        )
        XCTAssertEqual(nested.markdown, "# QA Note\n\n1. One\n   1. Sub\n2. Two\n")

        // A divider is a thematic break; mixed list kinds break their groups.
        let divider =
            #"[{"style":"body","text":"\ufffc","runs":[{"text":"\ufffc","attachmentMarker":true,"attachmentIdentifier":"DIV1","attachmentUti":"com.apple.notes.inlinetextattachment.dividerline"}]},{"style":"body","text":"indented","indent":2},{"style":"bulleted","text":"outer","indent":0},{"style":"bulleted","text":"inner","indent":1}]"#
        let divided = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks: divider,
                    attachments:
                        #"[{"identifier":"DIV1","kind":"other","uti":"com.apple.notes.inlinetextattachment.dividerline"}]"#
                )
            ]
        )
        XCTAssertEqual(divided.markdown, "# QA Note\n\n---\n\n  indented\n\n- outer\n  - inner\n")
        XCTAssertEqual(divided.warnings, [])

        let groups = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"bulleted","text":"b1"},{"style":"dashed","text":"d1"},{"style":"bulleted","text":"b2"}]"#
                )
            ]
        )
        XCTAssertEqual(groups.markdown, "# QA Note\n\n- b1\n\n- d1\n\n- b2\n")
    }

    func testTemplateRendererInlineFormatsMatchEngine() throws {
        let blocks =
            ##"[{"style":"title","text":"QA Note","runs":[{"text":"QA Note"}]},{"style":"body","text":"x","runs":[{"text":"Bold","bold":true},{"text":", ","bold":true},{"text":"link ","link":"https://example.com/a b?x=1&y=2"},{"text":"words","link":"https://example.com/a b?x=1&y=2","italic":true},{"text":".","link":"https://example.com/a b?x=1&y=2"},{"text":" sup","superscript":1},{"text":"2","superscript":-1},{"text":" strike","strikethrough":true},{"text":" under","underlined":true},{"text":" hi","highlight":"Blue"},{"text":" color","color":"#3366FF"},{"text":" plain"}]}]"##
        let result = try renderFixture(template: try qaTemplate(), records: [try qaRecord(blocks: blocks)])
        XCTAssertEqual(
            result.markdown,
            "# QA Note\n\n**Bold,** [link *words*.](https://example.com/a%20b?x=1&y=2) "
                + "<sup>sup</sup><sub>2</sub> ~~strike~~ <u>under</u> ==hi== color plain\n"
        )
    }

    func testTemplateRendererCustomRulesAndMultiNoteSeparatorsMatchEngine() throws {
        let template = try qaTemplate(
            ##"{"schemaVersion":1,"name":"qa-template","extends":"standard-markdown","options":{"titleFallback":true},"rules":{"document.header":{"mode":"pattern","value":"# {{title}}\nFolder: {{folder}} | Tags: {{tags}} | ID: {{id}} | UUID: {{uuid}}\n\n"},"document.footer":{"mode":"pattern","value":"\n-- end {{title}} ({{exportStem}}) --"},"document.separator":{"mode":"pattern","value":"\n\n=== {{title}} ===\n\n"},"block.body":{"mode":"wrap","before":"Body[","after":"]","join":"paragraph"},"block.heading":{"mode":"omit"},"paragraph.quote":{"mode":"linePrefix","value":"QUOTE> ","join":"paragraph"},"inline.bold":{"mode":"omit"}}}"##
        )
        let blocks =
            #"[{"style":"title","text":"QA Note","runs":[{"text":"QA Note"}]},{"style":"heading","text":"Gone"},{"style":"body","text":"keep","runs":[{"text":"keep "},{"text":"bold","bold":true}]},{"style":"body","text":"quoted","blockQuote":true}]"#
        let first = try qaRecord(blocks: blocks)
        var second = try qaRecord(blocks: blocks, title: "Second", id: 2, identifier: "NOTE-2")
        second["title"] = "Second"
        // Mirror the engine fixture: every block still says "QA Note", only
        // the note's own metadata changes.
        let result = try renderFixture(template: template, records: [first, second])
        XCTAssertEqual(
            result.markdown,
            "# QA Note\nFolder: Notes | Tags: qa, render | ID: 1 | UUID: NOTE-1\n\n"
                + "# QA Note\n\nBody[keep ]\n\nQUOTE> Body[quoted]\n-- end QA Note (notesctl-export) --\n"
                + "\n=== Second ===\n\n"
                + "# Second\nFolder: Notes | Tags: qa, render | ID: 2 | UUID: NOTE-2\n\n"
                + "# QA Note\n\nBody[keep ]\n\nQUOTE> Body[quoted]\n-- end Second (notesctl-export) --\n"
        )
        XCTAssertEqual(result.count, 2)

        // Checklist placeholders carry the block's checked state and position.
        let checklistTemplate = try qaTemplate(
            #"{"schemaVersion":1,"name":"qa-template","extends":"standard-markdown","rules":{"block.checklist.checked":{"mode":"pattern","value":"[done {{checked}} #{{index}}] {{content}} ({{title}})","join":"line"},"block.checklist.unchecked":{"mode":"pattern","value":"[open {{checked}} #{{index}}] {{content}}","join":"line"}}}"#
        )
        let allBlocks =
            #"[{"style":"title","text":"QA Note","runs":[{"text":"QA Note"}]},{"style":"heading","text":"Heading"},{"style":"subheading","text":"Subheading"},{"style":"body","text":"First body"},{"style":"body","text":"Quoted body","blockQuote":true},{"style":"bulleted","text":"Bullet one"},{"style":"bulleted","text":"Bullet two"},{"style":"dashed","text":"Dash"},{"style":"numbered","text":"First"},{"style":"numbered","text":"Second"},{"style":"checklist","text":"Done","checked":true},{"style":"checklist","text":"Open","checked":false},{"style":"monospaced","text":"let x = 1"}]"#
        let checklist = try renderFixture(
            template: checklistTemplate,
            records: [try qaRecord(blocks: allBlocks)]
        )
        XCTAssertTrue(
            checklist.markdown.contains("[done true #11] Done (QA Note)\n[open false #12] Open\n"),
            checklist.markdown
        )
    }

    func testTemplateRendererTitleAndBodyFallbacksMatchEngine() throws {
        let fallback = try renderFixture(
            template: try qaTemplate(),
            records: [try qaRecord(blocks: #"[{"style":"body","text":"Hello"}]"#)]
        )
        XCTAssertEqual(fallback.markdown, "# QA Note\n\nHello\n")

        let bodyOnly = try qaRecord(blocks: "[]", extra: #","body":"QA Note\nBody text here""#)
        let fromBody = try renderFixture(template: try qaTemplate(), records: [bodyOnly])
        XCTAssertEqual(fromBody.markdown, "# QA Note\n\nBody text here\n")

        let empty = try renderFixture(template: try qaTemplate(), records: [])
        XCTAssertEqual(empty.markdown, "")
        XCTAssertEqual(empty.count, 0)

        let emptyNote = try renderFixture(template: try qaTemplate(), records: [try qaRecord(blocks: "[]")])
        XCTAssertEqual(emptyNote.markdown, "# QA Note\n")
    }

    func testTemplateRendererAttachmentPlacementTokensAndWarningsMatchEngine() throws {
        // A missing file warns per attachment and leaves no dead link; a URL
        // attachment trailing the body still renders.
        let blocks =
            #"[{"style":"title","text":"QA Note","runs":[{"text":"QA Note"}]},{"style":"body","text":"\ufffc","runs":[{"text":"[attachment]","attachmentMarker":true,"attachmentIdentifier":"IMG1","attachmentUti":"public.png"}]},{"style":"body","text":"after"}]"#
        let attachments =
            #"[{"id":5,"identifier":"IMG1","kind":"image","uti":"public.png","filename":"pic [1].png"},{"id":6,"identifier":"LINK1","kind":"url","uti":"public.url","title":"Site","url":"https://example.com/a b"},{"id":7,"identifier":"MISS1","kind":"pdf","uti":"com.adobe.pdf","filename":"gone.pdf"}]"#
        let missing = try renderFixture(
            template: try qaTemplate(),
            records: [try qaRecord(blocks: blocks, attachments: attachments)]
        )
        XCTAssertEqual(missing.markdown, "# QA Note\n\nafter\n\n[Site](https://example.com/a%20b)\n")
        XCTAssertEqual(missing.warnings.map(\.code), ["missing_asset", "missing_asset"])
        XCTAssertEqual(missing.warnings.map(\.attachmentIdentifier), ["IMG1", "MISS1"])
        XCTAssertEqual(missing.warnings.first?.noteId, "1")

        // Literal "[attachment]" text is never consumed as a marker.
        let literal = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"body","text":"[attachment] literal","runs":[{"text":"[attachment] literal"}]}]"#,
                    attachments:
                        #"[{"identifier":"A1","kind":"url","uti":"public.url","title":"T","url":"https://example.com/x"}]"#
                )
            ]
        )
        XCTAssertEqual(literal.markdown, "# QA Note\n\n[attachment] literal\n\n[T](https://example.com/x)\n")

        // Unidentified markers take unplaced attachments in creation order.
        let unidentified = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks: #"[{"style":"body","text":"\ufffc\ufffc","runs":[{"text":"\ufffc\ufffc"}]}]"#,
                    attachments:
                        #"[{"id":22,"identifier":"LATE","kind":"url","uti":"public.url","title":"Late","url":"https://example.com/late"},{"id":21,"identifier":"EARLY","kind":"url","uti":"public.url","title":"Early","url":"https://example.com/early"}]"#
                )
            ]
        )
        XCTAssertEqual(
            unidentified.markdown,
            "# QA Note\n\n[Early](https://example.com/early)[Late](https://example.com/late)\n"
        )

        // Inline tokens: a hashtag from its content, a link through the link rule.
        let tokens = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"body","text":"t","runs":[{"text":"go "},{"text":"\ufffc","attachmentMarker":true,"attachmentIdentifier":"TOK1","attachmentUti":"com.apple.notes.inlinetextattachment.hashtag"},{"text":" and "},{"text":"\ufffc","attachmentMarker":true,"attachmentIdentifier":"TOK2","attachmentUti":"com.apple.notes.inlinetextattachment.link"}]}]"#,
                    tokenRuns:
                        #"[{"identifier":"TOK1","uti":"com.apple.notes.inlinetextattachment.hashtag","tokenContentIdentifier":"swift"},{"identifier":"TOK2","uti":"com.apple.notes.inlinetextattachment.link","tokenContentIdentifier":"applenotes://showNote?identifier=ABC","altText":"Linked Note"}]"#
                )
            ]
        )
        XCTAssertEqual(
            tokens.markdown,
            "# QA Note\n\ngo #swift and [Linked Note](applenotes://showNote?identifier=ABC)\n"
        )

        // A rich-link image with the following-italic caption option takes
        // the caption as its alt and consumes the caption paragraph.
        let richTemplate = try qaTemplate(
            #"{"schemaVersion":1,"name":"qa-template","extends":"standard-markdown","options":{"richLinkImages":true,"richLinkImageCaption":"followingItalicParagraph"}}"#
        )
        let rich = try renderFixture(
            template: richTemplate,
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"title","text":"QA Note","runs":[{"text":"QA Note"}]},{"style":"body","text":"\ufffc","lineBreaksBefore":1,"indent":0,"runs":[{"text":"[attachment]","attachmentMarker":true,"attachmentIdentifier":"RL1","attachmentUti":"public.url"}]},{"style":"body","text":"A caption","lineBreaksBefore":1,"indent":0,"runs":[{"text":"A caption","italic":true}]}]"#,
                    attachments:
                        #"[{"identifier":"RL1","kind":"url","uti":"public.url","title":"Rich [preview]","url":"HTTPS://example.com/Image.PNG?size=large"}]"#
                )
            ]
        )
        XCTAssertEqual(rich.markdown, "# QA Note\n\n![A caption](HTTPS://example.com/Image.PNG?size=large)\n")
        XCTAssertEqual(rich.warnings, [])
    }

    func testTemplateRendererTableAndDrawingRefusalsAreWarnings() throws {
        // No decoded rows and no blob: the engine warns table_decode_failed.
        let table = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"body","text":"x","runs":[{"text":"T "},{"text":"[attachment]","attachmentMarker":true,"attachmentIdentifier":"T1","attachmentUti":"com.apple.notes.table"}]}]"#,
                    attachments: #"[{"id":9,"identifier":"T1","kind":"table","uti":"com.apple.notes.table"}]"#
                )
            ]
        )
        XCTAssertEqual(table.markdown, "# QA Note\n\nT \n")
        XCTAssertEqual(table.warnings.map(\.code), ["table_decode_failed"])
        XCTAssertEqual(table.warnings.first?.attachmentIdentifier, "T1")

        // A record carrying decoded rows renders the engine's table Markdown.
        let decoded = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"body","text":"x","runs":[{"text":"T "},{"text":"[attachment]","attachmentMarker":true,"attachmentIdentifier":"T1","attachmentUti":"com.apple.notes.table"}]}]"#,
                    attachments:
                        #"[{"id":9,"identifier":"T1","kind":"table","uti":"com.apple.notes.table","rows":[["Feature","Status"],["Templates","Ready"]]}]"#
                )
            ]
        )
        XCTAssertTrue(
            decoded.markdown.contains("| Feature | Status |\n| --- | --- |\n| Templates | Ready |"),
            decoded.markdown
        )

        // No drawing data: warned and omitted, never a fabricated asset.
        let drawing = try renderFixture(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"body","text":"x","runs":[{"text":"D "},{"text":"[attachment]","attachmentMarker":true,"attachmentIdentifier":"D1","attachmentUti":"com.apple.paper"}]}]"#,
                    attachments:
                        #"[{"id":9,"identifier":"D1","kind":"drawing","uti":"com.apple.paper","filename":"draw.svg"}]"#
                )
            ]
        )
        XCTAssertEqual(drawing.markdown, "# QA Note\n\nD \n")
        XCTAssertEqual(drawing.warnings.map(\.code), ["drawing_decode_failed"])
    }

    func testTemplateRendererCopiesAssetsLikeTheEngine() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("imcp-tmpl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let image = source.appendingPathComponent("my pic.png")
        let audio = source.appendingPathComponent("song.mp3")
        try Data("PNGDATA".utf8).write(to: image)
        try Data("MP3".utf8).write(to: audio)

        let blocks =
            #"[{"style":"title","text":"QA Note","runs":[{"text":"QA Note"}]},{"style":"body","text":"Pic:","runs":[{"text":"Pic: "},{"text":"[attachment]","attachmentMarker":true,"attachmentIdentifier":"IMG1","attachmentUti":"public.png"}]}]"#
        let attachments =
            "[{\"id\":5,\"identifier\":\"IMG1\",\"kind\":\"image\",\"uti\":\"public.png\","
            + "\"filename\":\"my pic.png\",\"paths\":[\"\(image.path)\"]},"
            + "{\"id\":6,\"identifier\":\"AUD1\",\"kind\":\"audio\",\"uti\":\"public.mp3\","
            + "\"filename\":\"song.mp3\",\"paths\":[\"\(audio.path)\"]}]"
        let template = try qaTemplate()
        let copied = try NotesTemplateExporter.render(
            template: template,
            records: [try qaRecord(blocks: blocks, attachments: attachments)],
            exportStem: "out",
            outputParent: root
        )
        // The digest names the engine derives from note|attachment|id|name.
        XCTAssertEqual(
            copied.markdown,
            "# QA Note\n\nPic: ![my pic.png](out.assets/my%20pic-a9ea0823.png)\n\n"
                + "[song.mp3](out.assets/song-8442dd20.mp3)\n"
        )
        XCTAssertEqual(copied.assets.count, 2)
        for asset in copied.assets {
            XCTAssertTrue(FileManager.default.fileExists(atPath: asset), asset)
        }
        XCTAssertEqual(
            try String(contentsOf: URL(fileURLWithPath: copied.assets[0]), encoding: .utf8),
            "PNGDATA"
        )

        // Reference mode links the source files themselves, absolutized.
        let referenceTemplate = try qaTemplate(
            #"{"schemaVersion":1,"name":"qa-template","extends":"standard-markdown","assets":{"mode":"reference","pathStyle":"absolute","directory":"{{exportStem}}.assets"}}"#
        )
        let referenced = try renderFixture(
            template: referenceTemplate,
            records: [try qaRecord(blocks: blocks, attachments: attachments)]
        )
        let resolvedImage = image.resolvingSymlinksInPath().path
        XCTAssertEqual(referenced.assets.first, resolvedImage)
        XCTAssertTrue(
            referenced.markdown.contains("![my pic.png](\(resolvedImage.replacingOccurrences(of: " ", with: "%20")))"),
            referenced.markdown
        )

        // Omit mode writes nothing and links nothing, without warnings.
        let omitTemplate = try qaTemplate(
            #"{"schemaVersion":1,"name":"qa-template","extends":"standard-markdown","assets":{"mode":"omit","pathStyle":"relative","directory":"{{exportStem}}.assets"}}"#
        )
        let omitted = try renderFixture(
            template: omitTemplate,
            records: [try qaRecord(blocks: blocks, attachments: attachments)]
        )
        XCTAssertEqual(omitted.markdown, "# QA Note\n\nPic: \n")
        XCTAssertEqual(omitted.assets, [])
        XCTAssertEqual(omitted.warnings, [])
    }

    func testTemplateRendererGalleryMatchesEngine() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("imcp-tmpl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let first = source.appendingPathComponent("first.jpg")
        let second = source.appendingPathComponent("second.png")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        let attachments =
            "[{\"id\":10,\"identifier\":\"GAL\",\"kind\":\"other\",\"uti\":\"com.apple.notes.gallery\","
            + "\"filename\":\"\",\"children\":["
            + "{\"id\":12,\"identifier\":\"G2\",\"kind\":\"image\",\"uti\":\"public.png\",\"filename\":\"second.png\",\"paths\":[\"\(second.path)\"]},"
            + "{\"id\":11,\"identifier\":\"G1\",\"kind\":\"image\",\"uti\":\"public.jpeg\",\"filename\":\"first.jpg\",\"paths\":[\"\(first.path)\"]}]}]"
        let blocks =
            #"[{"style":"body","text":"x","runs":[{"text":"Before "},{"text":"[attachment]","attachmentMarker":true,"attachmentIdentifier":"GAL","attachmentUti":"com.apple.notes.gallery"},{"text":" after"}]}]"#
        let result = try NotesTemplateExporter.render(
            template: try qaTemplate(),
            records: [try qaRecord(blocks: blocks, attachments: attachments)],
            exportStem: "gal",
            outputParent: root
        )
        XCTAssertEqual(
            result.markdown,
            "# QA Note\n\nBefore ![first.jpg](gal.assets/first-fa9717a2.jpg)\n\n"
                + "![second.png](gal.assets/second-22203fdb.png) after\n"
        )
        XCTAssertEqual(result.assets.count, 2)
        XCTAssertTrue(result.assets[0].hasSuffix("gal.assets/first-fa9717a2.jpg"), "\(result.assets)")
    }

    func testTemplateRendererRefusesInvalidTemplatesAndEscapingAssetDirectories() throws {
        // An unknown placeholder is refused by validation, before rendering.
        XCTAssertThrowsError(
            try renderFixture(
                template: try qaTemplate(
                    #"{"schemaVersion":1,"rules":{"block.body":{"mode":"pattern","value":"{{nope}}"}}}"#
                ),
                records: [try qaRecord(blocks: "[]")]
            )
        ) { error in
            XCTAssertTrue("\(error)".contains("unknown placeholder"), "\(error)")
            XCTAssertTrue("\(error)".contains("$.rules.block.body.value"), "\(error)")
        }

        // A substituted assets directory that escapes the output folder
        // refuses the export.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("imcp-tmpl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("pic.png")
        try Data("PNG".utf8).write(to: source)
        let escaping = try qaTemplate(
            #"{"schemaVersion":1,"assets":{"mode":"copy","pathStyle":"relative","directory":"{{title}}.assets"}}"#
        )
        XCTAssertThrowsError(
            try NotesTemplateExporter.render(
                template: escaping,
                records: [
                    try qaRecord(
                        blocks: #"[{"style":"body","text":"x"}]"#,
                        attachments:
                            "[{\"id\":5,\"identifier\":\"IMG1\",\"kind\":\"image\",\"uti\":\"public.png\",\"filename\":\"pic.png\",\"paths\":[\"\(source.path)\"]}]",
                        title: "../evil"
                    )
                ],
                exportStem: "out",
                outputParent: root
            )
        ) { error in
            XCTAssertTrue("\(error)".contains("must stay within the Markdown output directory"), "\(error)")
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: root.deletingLastPathComponent().appendingPathComponent("evil.assets").path
            )
        )

        // A symlinked assets root is rejected per attachment, with a warning.
        let realAssets = root.appendingPathComponent("real-assets")
        try FileManager.default.createDirectory(at: realAssets, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("linked-assets")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realAssets)
        let symlinked = try NotesTemplateExporter.render(
            template: try qaTemplate(),
            records: [
                try qaRecord(
                    blocks:
                        #"[{"style":"body","text":"x","runs":[{"text":"P "},{"text":"[attachment]","attachmentMarker":true,"attachmentIdentifier":"IMG1","attachmentUti":"public.png"}]}]"#,
                    attachments:
                        "[{\"id\":5,\"identifier\":\"IMG1\",\"kind\":\"image\",\"uti\":\"public.png\",\"filename\":\"pic.png\",\"paths\":[\"\(source.path)\"]}]"
                )
            ],
            exportStem: "out",
            outputParent: root,
            explicitAssetsDirectory: link
        )
        XCTAssertEqual(symlinked.warnings.map(\.code), ["asset_copy_failed"])
        XCTAssertFalse(symlinked.markdown.contains("![pic.png]"), symlinked.markdown)
    }

    func testTemplateSampleMatchesEngine() throws {
        let sample = try NotesTemplateExporter.sample(template: NotesTemplates.standardTemplate())
        XCTAssertEqual(sample.count, 1)
        XCTAssertEqual(sample.assets, [])
        XCTAssertEqual(sample.warnings, [])
        XCTAssertEqual(
            sample.markdown,
            "# Template Preview\n\n## Blocks\n\n"
                + "**Bold**, *italic*, <u>underline</u>, ~~strike~~, color, [link](https://example.com), and **==blue highlight==**.\n\n"
                + "> A quoted paragraph\n\n"
                + "- Bulleted item\n\n- Dashed item\n\n1. Numbered item\n\n- [x] Completed\n- [ ] Open\n\n"
                + "```\nlet preview = true\n```\n\n"
                + "x<sup>2</sup> and H<sub>2</sub>O\n\n"
                + "[Rich-link preview image](https://example.com/template-preview.png?size=large#preview)\n\n"
                + "*A rich-link image caption*\n\n"
                + "![sample image.png](sample-assets/sample%20image.png)\n\n"
                + "| Feature | Status |\n| --- | --- |\n| Templates | Ready |\n\n"
                + "![sample drawing.svg](sample-assets/sample%20drawing.svg)\n\n"
                + "[sample.pdf](sample-assets/sample.pdf)\n"
        )
    }

    func testExportWithTemplateRendersThroughTheTools() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let templateDirectory = root.appendingPathComponent("Templates")
        let store = NotesTemplateStore(directory: templateDirectory)
        _ = try store.save(
            name: "editorial",
            template: [
                "schemaVersion": 1,
                "rules": [
                    "document.header": ["mode": "pattern", "value": "# {{title}} in {{folder}}\n\n"] as [String: Any],
                    "block.title": ["mode": "omit"] as [String: Any],
                    "block.body": ["mode": "plain"] as [String: Any],
                ] as [String: Any],
            ]
        )
        let runner = FakeRunner(
            plain: "Plan\nline",
            html: "<div><h1>Plan</h1></div><div>line</div>",
            attachmentCount: 1
        )
        let all = tools(
            runner: runner,
            downloadsGrant: try downloadsGrant(at: downloads),
            templateDirectory: templateDirectory
        )

        // notes_export with a saved template renders Markdown and names it.
        let exported = try await all["notes_export"]!([
            "template": "editorial", "identifiers": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(exported?["format"]?.stringValue, "markdown")
        XCTAssertEqual(exported?["template"]?.stringValue, "editorial")
        XCTAssertEqual(exported?["numberOfItems"]?.intValue, 1)
        let text = try XCTUnwrap(exported?["text"]?.stringValue)
        XCTAssertTrue(text.hasPrefix("# Plan in Work\n\n"), text)
        XCTAssertTrue(text.contains("line"), text)
        // Scripting supplied no attachment file, so the count is warned about.
        let warnings = try XCTUnwrap(exported?["warnings"]?.arrayValue)
        XCTAssertEqual(warnings.first?.objectValue?["code"]?.stringValue, "missing_asset")
        XCTAssertEqual(warnings.first?.objectValue?["noteId"]?.stringValue, noteUUID)

        // The built-in template renders too.
        let standard = try await all["notes_export"]!([
            "format": "markdown", "template": "standard-markdown", "ids": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(standard?["text"]?.stringValue, "# Plan\n\nline\n")
        XCTAssertEqual(standard?["template"]?.stringValue, "standard-markdown")

        // A missing template, a template with JSON, and an invalid saved
        // template are refused before any note is read.
        try Data(#"{"schemaVersion":1,"rules":{"block.body":{"mode":"pattern","value":"{{nope}}"}}}"#.utf8)
            .write(to: templateDirectory.appendingPathComponent("broken.json"))
        let reads = runner.recorded.filter { $0.name == "getNote" }.count
        for (arguments, message) in [
            (
                ["format": "markdown", "template": "missing-one", "ids": [.string(noteUUID)]] as [String: Value],
                "template not found"
            ),
            (
                ["format": "json", "template": "editorial", "ids": [.string(noteUUID)]] as [String: Value],
                "only be used with Markdown"
            ),
            (
                ["format": "markdown", "template": "broken", "ids": [.string(noteUUID)]] as [String: Value],
                "unknown placeholder"
            ),
        ] {
            do {
                _ = try await all["notes_export"]!(arguments)
                XCTFail("export ran: \(arguments)")
            } catch {
                XCTAssertTrue("\(error)".contains(message), "\(error)")
            }
        }
        XCTAssertEqual(runner.recorded.filter { $0.name == "getNote" }.count, reads)
    }

    func testExportToDownloadsWithTemplateWritesRenderedFileAndAssets() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let templateDirectory = root.appendingPathComponent("Templates")
        let photo = root.appendingPathComponent("photo.png")
        try Data("PNGDATA".utf8).write(to: photo)
        let runner = FakeRunner(attachmentCount: 1)
        let all = tools(
            runner: runner,
            downloadsGrant: try downloadsGrant(at: downloads),
            templateDirectory: templateDirectory,
            exportAssetLookup: { _ in
                [
                    NotesExportAsset(
                        identifier: "ATT1",
                        fileName: "photo.png",
                        url: photo,
                        typeIdentifier: "public.png"
                    )
                ]
            }
        )

        // HTML/JSON with a template refuse; a missing template refuses before
        // any note is read, and writes nothing.
        let reads = runner.recorded.filter { $0.name == "getNote" }.count
        for (arguments, message) in [
            (
                ["format": "json", "template": "standard-markdown", "ids": [.string(noteUUID)]] as [String: Value],
                "only be used with Markdown"
            ),
            (
                ["format": "markdown", "template": "missing-one", "ids": [.string(noteUUID)]] as [String: Value],
                "template not found"
            ),
        ] {
            do {
                _ = try await all["notes_export_to_downloads"]!(arguments)
                XCTFail("export ran: \(arguments)")
            } catch {
                XCTAssertTrue("\(error)".contains(message), "\(error)")
            }
        }
        XCTAssertEqual(runner.recorded.filter { $0.name == "getNote" }.count, reads)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: downloads.path), [])

        let exported = try await all["notes_export_to_downloads"]!([
            "template": "standard-markdown", "identifiers": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(exported?["filename"]?.stringValue, "Plan.md")
        XCTAssertEqual(exported?["format"]?.stringValue, "markdown")
        XCTAssertEqual(exported?["template"]?.stringValue, "standard-markdown")
        XCTAssertEqual(exported?["count"]?.intValue, 1)
        let assets = exported?["assets"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertEqual(assets.count, 1, "\(String(describing: exported))")
        XCTAssertTrue(assets[0].hasPrefix(downloads.appendingPathComponent("Plan.assets").path + "/photo-"), assets[0])
        XCTAssertTrue(assets[0].hasSuffix(".png"), assets[0])
        XCTAssertEqual(try String(contentsOfFile: assets[0], encoding: .utf8), "PNGDATA")
        XCTAssertNil(exported?["warnings"]?.objectValue, "a fetched asset needs no warning")

        let writtenPath = try XCTUnwrap(exported?["path"]?.stringValue)
        let written = try String(contentsOfFile: writtenPath, encoding: .utf8)
        XCTAssertTrue(written.hasPrefix("# Plan\n"), written)
        XCTAssertTrue(written.contains("![photo.png](Plan.assets/photo-"), written)

        // A second export never replaces the first file or its assets folder.
        let second = try await all["notes_export_to_downloads"]!([
            "format": "markdown", "template": "standard-markdown", "ids": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(second?["filename"]?.stringValue, "Plan 2.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: writtenPath))
    }

    // MARK: - Template records from TopoText

    private func topoRun(
        _ id: String,
        type: String,
        text: String? = nil,
        title: String? = nil,
        fileName: String? = nil,
        table: TopoText.Note.Table? = nil
    ) -> Run {
        Run(
            text: "\u{FFFC}",
            attachment: TopoText.Note.Attachment(
                id: TopoText.Note.Attachment.ID(id)!,
                typeIdentifier: type,
                displayText: text,
                title: title,
                fileName: fileName,
                table: table
            )
        )
    }

    private func topoRecord(
        _ paragraphs: [Paragraph],
        fileURLs: [String: URL] = [:],
        attachmentNumericIDs: [String: Int64] = [:],
        drawingSVG: [String: String] = [:]
    ) -> [String: Any] {
        NotesTemplateExporter.topoRecord(
            identifier: noteUUID,
            numericID: 12,
            title: "Plan",
            folder: "Work",
            account: "iCloud",
            created: Date(timeIntervalSince1970: 0),
            modified: Date(timeIntervalSince1970: 60),
            tags: ["travel"],
            folderIdentifier: folderUUID,
            content: Content(paragraphs: paragraphs),
            fileURLs: fileURLs,
            attachmentNumericIDs: attachmentNumericIDs,
            drawingSVG: drawingSVG
        )
    }

    /// A record dictionary is not Sendable, so a fake lookup hands it over in a box.
    private final class TemplateRecordBox: @unchecked Sendable {
        let record: [String: Any]?
        init(_ record: [String: Any]?) { self.record = record }
    }

    private func recordLookup(_ record: [String: Any]?) -> NotesTemplateRecordLookup {
        let box = TemplateRecordBox(record)
        return { _ in box.record }
    }

    private func topoTable(_ rows: [[String]]) -> TopoText.Note.Table {
        TopoText.Note.Table(
            rows: rows.map { row in
                row.map { Content(paragraphs: [Paragraph(runs: [Run(text: $0)])]) }
            }
        )
    }

    func testTopoTemplateRecordCarriesBlocksTagsTokensAndDecodedBlobs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-topo-record-\(UUID().uuidString)")
        let source = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = source.appendingPathComponent("photo.png")
        try Data("PNGDATA".utf8).write(to: photo)
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\"><path d=\"M 0 0 L 1 1\"/></svg>"
        let record = topoRecord(
            [
                Paragraph(style: .init(kind: .title), runs: [Run(text: "Plan")]),
                Paragraph(style: .init(kind: .heading), runs: [Run(text: "Heading")]),
                Paragraph(runs: [
                    Run(text: "Book "),
                    Run(text: "flights", isBold: true),
                    topoRun(
                        "T1",
                        type: "com.apple.notes.inlinetextattachment.hashtag",
                        text: "#Travel"
                    ),
                    Run(text: " now"),
                ]),
                Paragraph(style: .init(kind: .checklist, isChecked: true), runs: [Run(text: "Passport")]),
                Paragraph(runs: [
                    Run(text: "Table: "),
                    topoRun(
                        "TB1",
                        type: "com.apple.notes.table",
                        table: topoTable([["Feature", "Status"], ["Templates", "Ready"]])
                    ),
                ]),
                Paragraph(runs: [
                    Run(text: "Draw: "),
                    topoRun("D1", type: "com.apple.paper", fileName: "sketch"),
                ]),
                Paragraph(runs: [
                    Run(text: "Pic: "),
                    topoRun("I1", type: "public.png", fileName: "photo.png"),
                ]),
                Paragraph(runs: [topoRun("M1", type: "public.png", fileName: "gone.png")]),
            ],
            fileURLs: ["I1": photo],
            attachmentNumericIDs: ["I1": 41, "TB1": 42, "D1": 43],
            drawingSVG: ["D1": svg]
        )

        XCTAssertEqual(record["identifier"] as? String, noteUUID)
        XCTAssertEqual((record["id"] as? NSNumber)?.intValue, 12)
        XCTAssertEqual(record["tags"] as? [String], ["travel"])
        let blocks = record["blocks"] as? [[String: Any]] ?? []
        XCTAssertEqual(
            blocks.map { $0["style"] as? String },
            ["title", "heading", "body", "checklist", "body", "body", "body", "body"]
        )
        XCTAssertEqual(blocks[3]["checked"] as? Bool, true)
        XCTAssertEqual((blocks[3]["index"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual(blocks[3]["identifier"] as? String, noteUUID)
        XCTAssertEqual(blocks[3]["folderIdentifier"] as? String, folderUUID)
        let bodyRuns = blocks[2]["runs"] as? [[String: Any]] ?? []
        XCTAssertEqual(bodyRuns[1]["bold"] as? Bool, true)
        XCTAssertEqual(bodyRuns[2]["attachmentIdentifier"] as? String, "T1")

        let tokens = record["tokenRuns"] as? [[String: Any]] ?? []
        XCTAssertEqual(tokens.count, 1)
        XCTAssertEqual(tokens.first?["uti"] as? String, "com.apple.notes.inlinetextattachment.hashtag")
        XCTAssertEqual(tokens.first?["tokenContentIdentifier"] as? String, "#Travel")
        XCTAssertEqual(tokens.first?["displayText"] as? String, "#Travel")

        let attachments = record["attachments"] as? [[String: Any]] ?? []
        XCTAssertEqual(attachments.map { $0["identifier"] as? String }, ["TB1", "D1", "I1", "M1"])
        XCTAssertEqual(attachments.map { $0["kind"] as? String }, ["table", "drawing", "image", "image"])
        XCTAssertEqual(
            attachments[0]["rows"] as? [[String]],
            [["Feature", "Status"], ["Templates", "Ready"]]
        )
        XCTAssertEqual(attachments[1]["svg"] as? String, svg)
        XCTAssertEqual((attachments[2]["id"] as? NSNumber)?.intValue, 41)
        XCTAssertEqual(attachments[2]["paths"] as? [String], [photo.path])
        XCTAssertNil(attachments[3]["paths"], "a missing file carries no path for the resolver")

        // The record renders blocks, runs, the hashtag token, the decoded table, the drawing
        // SVG asset, and the identified image inline; the missing image warns once, by id.
        let rendered = try NotesTemplateExporter.render(
            template: try qaTemplate(),
            records: [record],
            outputParent: root
        )
        XCTAssertTrue(rendered.markdown.contains("## Heading"), rendered.markdown)
        XCTAssertTrue(rendered.markdown.contains("Book **flights**#Travel now"), rendered.markdown)
        XCTAssertTrue(rendered.markdown.contains("- [x] Passport"), rendered.markdown)
        XCTAssertTrue(
            rendered.markdown.contains("| Feature | Status |\n| --- | --- |\n| Templates | Ready |"),
            rendered.markdown
        )
        XCTAssertTrue(rendered.markdown.contains("Pic: ![photo.png]("), rendered.markdown)
        XCTAssertEqual(rendered.warnings.map(\.code), ["missing_asset"])
        XCTAssertEqual(rendered.warnings.map(\.attachmentIdentifier), ["M1"])
        XCTAssertEqual(rendered.warnings.first?.noteId, "12")
        let drawingAsset = try XCTUnwrap(rendered.assets.first { $0.hasSuffix(".svg") }, "\(rendered.assets)")
        XCTAssertEqual(try String(contentsOfFile: drawingAsset, encoding: .utf8), svg)
        let imageAsset = try XCTUnwrap(rendered.assets.first { $0.hasSuffix(".png") }, "\(rendered.assets)")
        XCTAssertEqual(try String(contentsOfFile: imageAsset, encoding: .utf8), "PNGDATA")

        // The scripting body fallback renders the same note as plain lines: no heading mark,
        // no checklist state, no table.
        let item = NotesExportItem(try NotesScriptNote(fields: noteFields()), uuid: noteUUID)
        let fallback = try NotesTemplateExporter.render(
            template: try qaTemplate(),
            items: [item]
        )
        XCTAssertEqual(fallback.markdown, "# Plan\n\nline\n")
        XCTAssertNotEqual(rendered.markdown, fallback.markdown)
    }

    func testTopoTemplateRecordWithoutDecodesWarnsAndOmits() throws {
        let record = topoRecord([
            Paragraph(runs: [
                Run(text: "T "),
                topoRun("TB1", type: "com.apple.notes.table"),
            ]),
            Paragraph(runs: [
                Run(text: "D "),
                topoRun("D1", type: "com.apple.paper", fileName: "sketch"),
            ]),
        ])
        let attachments = record["attachments"] as? [[String: Any]] ?? []
        XCTAssertNil(attachments.first { $0["identifier"] as? String == "TB1" }?["rows"])
        XCTAssertNil(attachments.first { $0["identifier"] as? String == "D1" }?["svg"])

        let rendered = try NotesTemplateExporter.render(
            template: try qaTemplate(),
            records: [record]
        )
        XCTAssertEqual(rendered.markdown, "# Plan\n\nT \n\nD \n")
        XCTAssertEqual(rendered.warnings.map(\.code), ["table_decode_failed", "drawing_decode_failed"])
        XCTAssertEqual(rendered.warnings.map(\.attachmentIdentifier), ["TB1", "D1"])
        XCTAssertEqual(rendered.assets, [], "no fabricated assets")
    }

    func testExportToDownloadsWithTemplateRecordLookupRendersTheRecord() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let templateDirectory = root.appendingPathComponent("Templates")
        let photo = root.appendingPathComponent("photo.png")
        try Data("PNGDATA".utf8).write(to: photo)
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\"><path d=\"M 0 0 L 2 2\"/></svg>"
        let record = topoRecord(
            [
                Paragraph(style: .init(kind: .title), runs: [Run(text: "Plan")]),
                Paragraph(runs: [
                    Run(text: "Scripting says "),
                    Run(text: "different", isBold: true),
                ]),
                Paragraph(style: .init(kind: .checklist), runs: [Run(text: "Pack")]),
                Paragraph(runs: [
                    topoRun(
                        "TB1",
                        type: "com.apple.notes.table",
                        table: topoTable([["Feature", "Status"], ["Templates", "Ready"]])
                    )
                ]),
                Paragraph(runs: [topoRun("D1", type: "com.apple.paper", fileName: "sketch")]),
                Paragraph(runs: [
                    Run(text: "Pic: "),
                    topoRun("I1", type: "public.png", fileName: "photo.png"),
                ]),
            ],
            fileURLs: ["I1": photo],
            drawingSVG: ["D1": svg]
        )
        let runner = FakeRunner(
            plain: "Plan\nline",
            html: "<div><h1>Plan</h1></div><div>line</div>",
            attachmentCount: 3
        )
        let recorded = recordLookup(record)
        let all = tools(
            runner: runner,
            downloadsGrant: try downloadsGrant(at: downloads),
            templateDirectory: templateDirectory,
            templateRecordLookup: recorded
        )

        let exported = try await all["notes_export_to_downloads"]!([
            "template": "standard-markdown", "identifiers": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(exported?["filename"]?.stringValue, "Plan.md")
        XCTAssertNil(exported?["warnings"]?.objectValue, "\(String(describing: exported))")
        let writtenPath = try XCTUnwrap(exported?["path"]?.stringValue)
        let written = try String(contentsOfFile: writtenPath, encoding: .utf8)
        XCTAssertTrue(
            written.hasPrefix("# Plan\n\nScripting says **different**\n\n- [ ] Pack\n"),
            written
        )
        XCTAssertTrue(
            written.contains("| Feature | Status |\n| --- | --- |\n| Templates | Ready |"),
            written
        )
        XCTAssertTrue(written.contains("Pic: ![photo.png](Plan.assets/photo-"), written)
        let assets = exported?["assets"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let drawingAsset = try XCTUnwrap(assets.first { $0.hasSuffix(".svg") }, "\(assets)")
        XCTAssertEqual(try String(contentsOfFile: drawingAsset, encoding: .utf8), svg)
        XCTAssertTrue(assets.contains { $0.hasSuffix(".png") }, "\(assets)")

        // The same export with no record renders the scripting body instead: plain lines,
        // no checklist state, no decoded table or drawing.
        let fallbackTools = tools(
            runner: runner,
            downloadsGrant: try downloadsGrant(at: downloads),
            templateDirectory: templateDirectory
        )
        let fallbackExport = try await fallbackTools["notes_export_to_downloads"]!([
            "template": "standard-markdown", "identifiers": [.string(noteUUID)],
        ]).objectValue
        let fallbackPath = try XCTUnwrap(fallbackExport?["path"]?.stringValue)
        XCTAssertEqual(try String(contentsOfFile: fallbackPath, encoding: .utf8), "# Plan\n\nline\n")
        let fallbackWarnings = fallbackExport?["warnings"]?.arrayValue?.compactMap(\.objectValue) ?? []
        XCTAssertEqual(fallbackWarnings.map { $0["code"]?.stringValue }, ["missing_asset"])
    }

    func testExportWithTemplateRecordLookupWarnsOnceAndFallsBackOnFailure() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let templateDirectory = root.appendingPathComponent("Templates")
        let record = topoRecord([
            Paragraph(style: .init(kind: .title), runs: [Run(text: "Plan")]),
            Paragraph(style: .init(kind: .heading), runs: [Run(text: "Record heading")]),
            Paragraph(runs: [topoRun("M1", type: "public.png", fileName: "gone.png")]),
        ])
        let runner = FakeRunner(
            plain: "Plan\nline",
            html: "<div><h1>Plan</h1></div><div>line</div>",
            attachmentCount: 1
        )
        let recorded = recordLookup(record)
        let all = tools(
            runner: runner,
            templateDirectory: templateDirectory,
            templateRecordLookup: recorded
        )
        let exported = try await all["notes_export"]!([
            "template": "standard-markdown", "ids": [.string(noteUUID)],
        ]).objectValue
        let text = try XCTUnwrap(exported?["text"]?.stringValue)
        XCTAssertTrue(text.contains("## Record heading"), text)
        let warnings = try XCTUnwrap(exported?["warnings"]?.arrayValue).compactMap(\.objectValue)
        XCTAssertEqual(warnings.map { $0["code"]?.stringValue }, ["missing_asset"])
        XCTAssertEqual(warnings.first?["attachmentIdentifier"]?.stringValue, "M1")
        XCTAssertEqual(warnings.first?["noteId"]?.intValue, 12)

        // A record that can't be read falls back to the scripting body, warned per note.
        let failed: NotesTemplateRecordLookup = { _ in throw LookupFailed() }
        let fallbackTools = tools(
            runner: runner,
            templateDirectory: templateDirectory,
            templateRecordLookup: failed
        )
        let fallback = try await fallbackTools["notes_export"]!([
            "template": "standard-markdown", "ids": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(fallback?["text"]?.stringValue, "# Plan\n\nline\n")
        let fallbackWarnings = try XCTUnwrap(fallback?["warnings"]?.arrayValue).compactMap(\.objectValue)
        XCTAssertEqual(fallbackWarnings.map { $0["code"]?.stringValue }, ["missing_asset"])
        XCTAssertEqual(fallbackWarnings.first?["noteId"]?.stringValue, noteUUID)
        XCTAssertNil(fallbackWarnings.first?["attachmentIdentifier"]?.stringValue)
    }

    func testTemplateRecordGalleryAndTrailingAttachmentsThroughDownloads() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let templateDirectory = root.appendingPathComponent("Templates")
        let first = root.appendingPathComponent("one.png")
        let second = root.appendingPathComponent("two.png")
        try Data("ONE".utf8).write(to: first)
        try Data("TWO".utf8).write(to: second)
        // A record whose gallery carries its children, plus a link no block placed: the
        // gallery renders in place of its (absent) marker as a trailing attachment, then
        // the unplaced link trails it, in creation order.
        var record = try qaRecord(
            blocks: #"[{"style":"title","text":"QA Note","runs":[{"text":"QA Note"}]},{"style":"body","text":"Body"}]"#
        )
        record["attachments"] = [
            [
                "id": 10, "identifier": "GAL", "kind": "other", "uti": "com.apple.notes.gallery",
                "children": [
                    [
                        "id": 21, "identifier": "G1", "kind": "image", "uti": "public.png",
                        "filename": "one.png", "paths": [first.path],
                    ] as [String: Any],
                    [
                        "id": 22, "identifier": "G2", "kind": "image", "uti": "public.png",
                        "filename": "two.png", "paths": [second.path],
                    ] as [String: Any],
                ] as [Any],
            ] as [String: Any],
            [
                "id": 11, "identifier": "LINK1", "kind": "url", "uti": "public.url",
                "title": "Site", "url": "https://example.com/a b",
            ] as [String: Any],
        ]
        record["title"] = "Plan"
        let recorded = recordLookup(record)
        let all = tools(
            runner: FakeRunner(attachmentCount: 2),
            downloadsGrant: try downloadsGrant(at: downloads),
            templateDirectory: templateDirectory,
            templateRecordLookup: recorded
        )
        let exported = try await all["notes_export_to_downloads"]!([
            "template": "standard-markdown", "ids": [.string(noteUUID)],
        ]).objectValue
        XCTAssertNil(exported?["warnings"]?.objectValue, "\(String(describing: exported))")
        let writtenPath = try XCTUnwrap(exported?["path"]?.stringValue)
        let written = try String(contentsOfFile: writtenPath, encoding: .utf8)
        let oneRange = try XCTUnwrap(written.range(of: "![one.png]("), written)
        let twoRange = try XCTUnwrap(written.range(of: "![two.png]("), written)
        let linkRange = try XCTUnwrap(written.range(of: "[Site](https://example.com/a%20b)"), written)
        XCTAssertTrue(oneRange.lowerBound < twoRange.lowerBound, written)
        XCTAssertTrue(twoRange.lowerBound < linkRange.lowerBound, written)
        let assets = exported?["assets"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertEqual(assets.count, 2, "\(assets)")
    }

    // MARK: - Tools

    private final class FakeRunner: NotesScriptRunning {
        private let calls = OSAllocatedUnfairLock(initialState: [NSAppleScript.Subroutine]())
        var recorded: [NSAppleScript.Subroutine] { calls.withLock { $0 } }
        let plain: String
        let html: String
        let shared: Bool
        let locked: Bool
        let failingIDs: Set<String>
        let folder: String
        let attachmentCount: Int

        init(
            plain: String = "Plan\nline",
            html: String = "<div><h1>Plan</h1></div>",
            shared: Bool = false,
            locked: Bool = false,
            failingIDs: Set<String> = [],
            folder: String = "Work",
            attachmentCount: Int = 0
        ) {
            self.folder = folder
            self.attachmentCount = attachmentCount
            self.plain = plain
            self.html = html
            self.shared = shared
            self.locked = locked
            self.failingIDs = failingIDs
        }

        func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
            calls.withLock { $0.append(subroutine) }
            if case .string(let id)? = subroutine.parameters.first, failingIDs.contains(id) {
                throw NotesWriteError.scriptFailed("There is no note with the id: \(id)")
            }
            switch subroutine.name {
            case "getNote":
                return [
                    "x-coredata://ABC/ICNote/p12", "Plan", "x-coredata://ABC/ICFolder/p3", folder,
                    "2026-11-16T09:30:00", "2026-11-17T10:00:00",
                    locked ? "" : plain, locked ? "" : html, locked ? "true" : "false", shared ? "true" : "false",
                    String(attachmentCount), "iCloud",
                ]
            case "updateNote", "appendToNote": return ["x-coredata://ABC/ICNote/p12", "Plan", "2026-11-17T11:00:00"]
            case "deleteNote": return ["x-coredata://ABC/ICNote/p12", "Plan"]
            case "moveNote": return ["x-coredata://ABC/ICNote/p13", "Plan", "Archive"]
            case "folderNoteTree": return ["x-coredata://ABC/ICNote/p12", "Plan", String(attachmentCount)]
            case "folderToDelete": return ["x-coredata://ABC/ICFolder/p3", "Work", "1", "0"]
            case "listNotes":
                return [
                    "x-coredata://ABC/ICNote/p12", "Plan", "Work", "x-coredata://ABC/ICFolder/p3",
                    "2026-11-17T10:00:00",
                ]
            case "listFolders":
                return [
                    "x-coredata://ABC/ICFolder/p3", "Work", "", "iCloud", "2",
                    "x-coredata://ABC/ICFolder/p4", "📒 Personal", "", "iCloud", "0",
                    "x-coredata://ABC/ICFolder/p5", "Tattoos", "x-coredata://ABC/ICFolder/p4", "iCloud", "4",
                    "x-coredata://ABC/ICFolder/p6", "Backups", "x-coredata://ABC/ICFolder/p3", "iCloud", "1",
                    "x-coredata://ABC/ICFolder/p7", "Backups", "x-coredata://ABC/ICFolder/p4", "iCloud", "1",
                ]
            case "defaultLocation": return ["acct", "iCloud", "x-coredata://ABC/ICFolder/p3", "Notes"]
            case "showNote": return ["x-coredata://ABC/ICNote/p12", "Plan"]
            case "showAccount": return ["acct", "iCloud"]
            case "showAttachment": return ["att", "photo.jpg"]
            default: return []
            }
        }
    }

    private func tools(
        enabled: Bool = true,
        runner: any NotesScriptRunning = FakeRunner(),
        attachmentFolder: URL = NotesAttachmentFolder.defaultURL,
        downloadsGrant: NotesDownloadsGrant = NotesDownloadsGrant(),
        templateDirectory: URL? = nil,
        attachmentLocator: NotesAttachmentLocator? = nil,
        savedSearchFile: URL? = nil,
        mapper: FakeNotesIDMapper? = nil,
        exportAssetLookup: NotesExportAssetLookup? = nil,
        templateRecordLookup: NotesTemplateRecordLookup? = nil,
        attachmentGuard: NotesAttachmentGuard = .unreadable,
        recovery: any NotesRecovering = NotesRecoveryUnavailable(),
        rich: NotesRichRewrite? = nil,
        folderEngine: NotesFolderEngine = .unavailable,
        folderTree: any NotesFolderTreeReading = NoNotesFolderTree()
    ) -> [String: Tool] {
        Dictionary(
            uniqueKeysWithValues: NotesOrganizeTools.tools(
                isEnabled: { enabled },
                runner: runner,
                attachmentFolder: attachmentFolder,
                downloadsGrant: downloadsGrant,
                attachmentLocator: attachmentLocator,
                savedSearchFile: savedSearchFile
                    ?? FileManager.default.temporaryDirectory
                    .appendingPathComponent("imcp-saved-searches-\(UUID().uuidString).json"),
                templateDirectory: templateDirectory
                    ?? FileManager.default.temporaryDirectory
                    .appendingPathComponent("imcp-templates-\(UUID().uuidString)"),
                mapper: mapper ?? knownIDs,
                traitLookup: { _ in NoteTraits(content: TopoText.Note.Content(paragraphs: [])) },
                exportAssetLookup: exportAssetLookup,
                templateRecordLookup: templateRecordLookup,
                attachmentGuard: attachmentGuard,
                recovery: recovery,
                rich: rich,
                folderEngine: folderEngine,
                folderTree: folderTree
            ).map { ($0.name, $0) }
        )
    }

    /// A Downloads grant over a temporary folder, stored in a throwaway defaults suite:
    /// the grant the Settings panel stores, with a folder a test can look inside.
    private func downloadsGrant(at folder: URL) throws -> NotesDownloadsGrant {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "imcp-downloads-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let grant = NotesDownloadsGrant(defaults: defaults, expectedFolder: folder)
        try grant.storeGrant(for: folder)
        return grant
    }

    /// A Downloads grant with nothing stored, over a temporary folder.
    private func ungrantedDownloads(at folder: URL) throws -> NotesDownloadsGrant {
        let suite = "imcp-downloads-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        return NotesDownloadsGrant(defaults: defaults, expectedFolder: folder)
    }

    func testToolSetsMatchTheirNames() {
        let all = tools()
        XCTAssertEqual(
            Set(all.keys),
            NotesOrganizeTools.readToolNames.union(NotesOrganizeTools.writeToolNames)
                .union(NotesOrganizeTools.showToolNames)
        )
        for name in NotesOrganizeTools.readToolNames {
            XCTAssertEqual(all[name]?.annotations.readOnlyHint, true, name)
        }
        // Bringing Notes to the front isn't only reading, so a token that only reads can't do it.
        for name in NotesOrganizeTools.writeToolNames.union(NotesOrganizeTools.showToolNames) {
            XCTAssertEqual(all[name]?.annotations.readOnlyHint, false, name)
            XCTAssertFalse(ToolPermissions.readOnly.allows(all[name]!), name)
        }
        XCTAssertEqual(
            NotesOrganizeTools.showToolNames,
            ["notes_show", "notes_show_folder", "notes_show_account", "notes_show_attachment"]
        )
        XCTAssertTrue(NotesOrganizeTools.readToolNames.isDisjoint(with: NotesOrganizeTools.writeToolNames))
        XCTAssertTrue(NotesOrganizeTools.readToolNames.isDisjoint(with: NotesOrganizeTools.showToolNames))
    }

    func testEveryWriteToolRefusesWhileChangesAreOff() async {
        let runner = FakeRunner()
        let all = tools(enabled: false, runner: runner)
        let arguments: [String: Value] = [
            "id": .string(noteID), "ids": [.string(noteID)], "folder": "A", "newName": "B", "body": "x", "text": "x",
            "expectedContentHash": "h", "path": "/tmp/a", "attachmentId": "a",
        ]
        for name in NotesOrganizeTools.writeToolNames {
            do {
                _ = try await all[name]!(arguments)
                XCTFail("\(name) ran")
            } catch {
                XCTAssertEqual(error as? NotesWriteError, .writesDisabled, name)
            }
        }
        XCTAssertTrue(runner.recorded.isEmpty)
    }

    func testDryRunOrganizeToolsStayAvailableForPreviewWhileChangesAreOff() async throws {
        let runner = FakeRunner(plain: "Plan\nline")
        let enabledBox = OSAllocatedUnfairLock(initialState: false)
        let all = Dictionary(
            uniqueKeysWithValues: NotesOrganizeTools.tools(
                isEnabled: { enabledBox.withLock { $0 } },
                runner: runner,
                mapper: FakeNotesIDMapper(uuidByScriptID: [
                    noteID: "0F3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10",
                    "x-coredata://ABC/ICFolder/p3": "9B2E6D31-7A44-4C8F-8E0D-3C5A1F7B2D90",
                ]),
                traitLookup: { _ in NoteTraits(content: TopoText.Note.Content(paragraphs: [])) },
            ).map { ($0.name, $0) }
        )

        for name in NotesOrganizeTools.dryRunWriteToolNames {
            let tool = try XCTUnwrap(all[name], name)
            XCTAssertEqual(tool.annotations.readOnlyHint, true, name)
            XCTAssertEqual(tool.annotations.destructiveHint, false, name)
            XCTAssertTrue(ToolPermissions.readOnly.allows(tool), name)
            XCTAssertTrue(tool.description.contains("dryRun: true"), name)
        }
        for name in NotesOrganizeTools.writeToolNames.subtracting(NotesOrganizeTools.dryRunWriteToolNames) {
            let tool = try XCTUnwrap(all[name], name)
            XCTAssertEqual(tool.annotations.readOnlyHint, false, name)
            XCTAssertFalse(ToolPermissions.readOnly.allows(tool), name)
        }

        let deletePreview = try await all["notes_delete"]!(["id": .string(noteID), "dryRun": .bool(true)])
        XCTAssertEqual(deletePreview.objectValue?["dryRun"]?.boolValue, true)

        let deleteAliasPreview = try await all["notes_delete"]!(["id": .string(noteID), "dry_run": .bool(true)])
        XCTAssertEqual(deleteAliasPreview.objectValue?["dryRun"]?.boolValue, true)

        let movePreview = try await all["notes_move"]!([
            "id": .string(noteID), "folder": "Work", "dryRun": .bool(true),
        ])
        XCTAssertEqual(movePreview.objectValue?["dryRun"]?.boolValue, true)

        let batchDeletePreview = try await all["notes_batch_delete"]!([
            "ids": [.string(noteID)], "dryRun": .bool(true),
        ])
        XCTAssertEqual(batchDeletePreview.objectValue?["dryRun"]?.boolValue, true)

        let batchMovePreview = try await all["notes_batch_move"]!([
            "ids": [.string(noteID)], "folder": "Work", "dryRun": .bool(true),
        ])
        XCTAssertEqual(batchMovePreview.objectValue?["dryRun"]?.boolValue, true)

        let attachPreview = try await all["notes_add_attachment"]!([
            "id": .string(noteID),
            "base64": .string(Data("hello".utf8).base64EncodedString()),
            "filename": "note.txt",
            "dryRun": .bool(true),
        ])
        XCTAssertEqual(attachPreview.objectValue?["dryRun"]?.boolValue, true)

        let writeCalls = runner.recorded.filter {
            ["deleteNote", "moveNote", "addAttachment"].contains($0.name)
        }
        XCTAssertTrue(writeCalls.isEmpty)

        // A definition handed out as a read-only preview tool must still refuse actual mutations
        // even if the setting flips on later.
        enabledBox.withLock { $0 = true }
        for name in NotesOrganizeTools.dryRunWriteToolNames {
            do {
                _ = try await all[name]!([
                    "id": .string(noteID), "ids": [.string(noteID)], "folder": "Archive",
                    "expectedContentHash": .string(NotesContentHash.hash(of: "Plan\nline")),
                ])
                XCTFail("\(name) mutated through a dry-run-only definition")
            } catch {
                XCTAssertEqual(error as? NotesWriteError, .writesDisabled, name)
            }
        }
    }

    func testUpdateWritesOnlyWhenTheHashIsCurrent() async throws {
        let runner = FakeRunner(plain: "Plan\nline")
        let all = tools(runner: runner)
        let hash = NotesContentHash.hash(of: "Plan\nline")

        _ = try await all["notes_update"]!([
            "id": .string(noteID), "expectedContentHash": .string(hash), "body": "new <body>",
        ])
        let update = try XCTUnwrap(runner.recorded.last)
        XCTAssertEqual(update.name, "updateNote")
        XCTAssertEqual(update.parameters[1], .string("Plan\nline"))
        XCTAssertEqual(
            update.parameters[2],
            .string("<div><h1>Plan</h1></div><div>new &lt;body&gt;</div>")
        )

        let before = runner.recorded.count
        do {
            _ = try await all["notes_update"]!([
                "id": .string(noteID), "expectedContentHash": .string(NotesContentHash.hash(of: "older")), "body": "x",
            ])
            XCTFail("a stale update ran")
        } catch {
            XCTAssertEqual(error as? NotesWriteError, .stale)
        }
        // Only the read happened.
        XCTAssertEqual(runner.recorded.count, before + 1)
        XCTAssertEqual(runner.recorded.last?.name, "getNote")
    }

    func testDeleteActsOnlyOnTheNoteThatWasRead() async throws {
        let runner = FakeRunner(plain: "Plan\nline")
        let delete = try XCTUnwrap(tools(runner: runner)["notes_delete"])

        for (label, arguments) in [
            ("no hash", ["id": Value.string(noteID)]),
            (
                "old hash",
                ["id": .string(noteID), "expectedContentHash": .string(NotesContentHash.hash(of: "older"))]
            ),
        ] {
            do {
                _ = try await delete(arguments)
                XCTFail("deleted with \(label)")
            } catch {
                XCTAssertNotNil(error as? NotesWriteError, label)
            }
        }
        XCTAssertEqual(runner.recorded.map(\.name), ["getNote", "getNote"])

        _ = try await delete([
            "id": .string(noteID), "expectedContentHash": .string(NotesContentHash.hash(of: "Plan\nline")),
        ])
        // The script is given the text to compare again in the run that deletes.
        XCTAssertEqual(runner.recorded.last?.name, "deleteNote")
        XCTAssertEqual(runner.recorded.last?.parameters, [.string(noteID), .string("Plan\nline"), .boolean(true)])
    }

    func testDeleteRefusesConflictingDryRunSpellingsBeforeReading() async throws {
        let runner = FakeRunner(plain: "Plan\nline")
        let delete = try XCTUnwrap(tools(runner: runner)["notes_delete"])
        do {
            _ = try await delete([
                "id": .string(noteID),
                "expectedContentHash": .string(NotesContentHash.hash(of: "Plan\nline")),
                "dryRun": .bool(true),
                "dry_run": .bool(false),
            ])
            XCTFail("ran with conflicting dryRun spellings")
        } catch {
            XCTAssertEqual(error as? NotesWriteError, .invalid("Pass dryRun or dry_run, not both."))
        }
        // The conflict is refused before the note is fetched for the change.
        XCTAssertTrue(runner.recorded.isEmpty)
    }

    func testALockedNoteIsDeletedWithoutAHashAndRefusesAnOldOne() async throws {
        let runner = FakeRunner(locked: true)
        let delete = try XCTUnwrap(tools(runner: runner)["notes_delete"])
        do {
            _ = try await delete([
                "id": .string(noteID), "expectedContentHash": .string(NotesContentHash.hash(of: "Plan\nline")),
            ])
            XCTFail("deleted a note that was locked after it was read")
        } catch {
            XCTAssertEqual(error as? NotesWriteError, .stale)
        }
        _ = try await delete(["id": .string(noteID)])
        XCTAssertEqual(runner.recorded.last?.parameters, [.string(noteID), .string(""), .boolean(false)])
    }

    func testBatchDeleteChecksEachNotesOwnHash() async throws {
        let runner = FakeRunner(plain: "Plan\nline")
        let result = try await tools(runner: runner)["notes_batch_delete"]!([
            "ids": [.string(noteUUID), .string(movedScriptID), .string("x-coredata://ABC/ICNote/p14")],
            "expectedContentHashes": [
                // A UUID key matches however it is capitalized.
                noteUUID.lowercased(): .string(NotesContentHash.hash(of: "Plan\nline")),
                movedScriptID: .string(NotesContentHash.hash(of: "older")),
            ],
        ])
        let rows = try XCTUnwrap(result.objectValue?["results"]?.arrayValue)
        XCTAssertEqual(rows.map { $0.objectValue?["ok"]?.boolValue }, [true, false, false])
        XCTAssertTrue(try XCTUnwrap(rows[1].objectValue?["error"]?.stringValue).contains("changed"))
        XCTAssertTrue(try XCTUnwrap(rows[2].objectValue?["error"]?.stringValue).contains("expectedContentHash"))
        XCTAssertEqual(runner.recorded.filter { $0.name == "deleteNote" }.map(\.parameters.first), [.string(noteID)])
    }

    func testShowingAnAccountOrAttachmentPassesItToTheScript() async throws {
        let runner = FakeRunner()
        let all = tools(runner: runner)
        _ = try await all["notes_show_account"]!(["account": "iCloud"])
        XCTAssertEqual(runner.recorded.last?.parameters, [.string("iCloud")])
        let shown = try await all["notes_show_attachment"]!(["id": .string(noteUUID), "attachmentId": "att"])
        XCTAssertEqual(runner.recorded.last?.name, "showAttachment")
        XCTAssertEqual(runner.recorded.last?.parameters, [.string(noteID), .string("att")])
        XCTAssertEqual(shown.objectValue?["name"]?.stringValue, "photo.jpg")
    }

    // MARK: - Rewrite guard

    private typealias Content = TopoText.Note.Content
    private typealias Paragraph = TopoText.Note.Paragraph
    private typealias Run = TopoText.Note.TextRun

    private func traits(_ paragraphs: [Paragraph]) -> NoteTraits {
        NoteTraits(content: Content(paragraphs: paragraphs))
    }

    private func inline(_ id: String, type: String, text: String? = nil) -> Run {
        Run(
            text: "\u{FFFC}",
            attachment: TopoText.Note.Attachment(
                id: TopoText.Note.Attachment.ID(id)!,
                typeIdentifier: type,
                displayText: text,
                title: id,
                url: nil,
                fileName: nil
            )
        )
    }

    private var plainTraits: NoteTraits { traits([Paragraph(runs: [Run(text: "Plan line")])]) }
    private var checklistTraits: NoteTraits {
        traits([Paragraph(style: .init(kind: .checklist), runs: [Run(text: "Passport")])])
    }
    private var tagTraits: NoteTraits {
        traits([
            Paragraph(runs: [
                Run(text: "Trip "), inline("T1", type: "com.apple.notes.inlinetextattachment.hashtag", text: "#Travel"),
            ])
        ])
    }
    private var linkTraits: NoteTraits {
        traits([Paragraph(runs: [Run(text: "docs", link: "https://example.com/docs")])])
    }
    private var tableTraits: NoteTraits {
        traits([Paragraph(runs: [inline("TB", type: "com.apple.notes.table")])])
    }

    private struct LookupFailed: Error {}

    private func updateAndAppend(
        for runner: FakeRunner,
        lookup: @escaping NotesTraitLookup
    ) -> [(String, () async throws -> Value)] {
        let all = Dictionary(
            uniqueKeysWithValues: NotesOrganizeTools.tools(
                isEnabled: { true },
                runner: runner,
                mapper: knownIDs,
                traitLookup: lookup
            ).map { ($0.name, $0) }
        )
        let hash = NotesContentHash.hash(of: runner.plain)
        let id = noteID
        return [
            (
                "notes_update",
                {
                    try await all["notes_update"]!([
                        "id": .string(id), "expectedContentHash": .string(hash), "body": "x",
                    ])
                }
            ),
            ("notes_append", { try await all["notes_append"]!(["id": .string(id), "text": "x"]) }),
            (
                "notes_append+hash",
                {
                    try await all["notes_append"]!([
                        "id": .string(id), "text": "x", "expectedContentHash": .string(hash),
                    ])
                }
            ),
        ]
    }

    func testUpdateAndAppendRefuseNotesThatWouldLoseStructure() async throws {
        let checklist = checklistTraits, tag = tagTraits, link = linkTraits, table = tableTraits, plain = plainTraits
        let refused: [(String, FakeRunner, NotesTraitLookup, String)] = [
            ("checklist", FakeRunner(), { _ in checklist }, "checklist"),
            ("tag", FakeRunner(), { _ in tag }, "native tags"),
            ("link", FakeRunner(), { _ in link }, "links"),
            ("table", FakeRunner(), { _ in table }, "table"),
            ("unreadable", FakeRunner(), { _ in throw LookupFailed() }, "could not check the note's structure"),
            ("U+FFFC", FakeRunner(plain: "Plan\n\u{FFFC} x"), { _ in plain }, "inline objects"),
            ("shared", FakeRunner(shared: true), { _ in plain }, "shared"),
        ]
        for (label, runner, lookup, expected) in refused {
            for (tool, call) in updateAndAppend(for: runner, lookup: lookup) {
                do {
                    _ = try await call()
                    XCTFail("\(tool) rewrote a \(label) note")
                } catch {
                    let message = (error as? NotesWriteError)?.errorDescription ?? "\(error)"
                    XCTAssertTrue(message.contains(expected), "\(label) \(tool): \(message)")
                    XCTAssertTrue(message.contains("notes_append_rich"), "\(label) \(tool): \(message)")
                }
            }
            XCTAssertFalse(
                runner.recorded.contains { ["updateNote", "appendToNote"].contains($0.name) },
                "\(label) note was written"
            )
        }

        // A plain note still works, with and without a hash.
        let runner = FakeRunner()
        for (_, call) in updateAndAppend(for: runner, lookup: { _ in plain }) { _ = try await call() }
        XCTAssertEqual(runner.recorded.filter { ["updateNote", "appendToNote"].contains($0.name) }.count, 3)
    }

    // MARK: - Attachment folder

    private func makeFolder() throws -> (root: URL, folder: URL, outside: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("imcp-folder-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("attachments")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        return (root, folder, outside)
    }

    func testAttachmentPathsMustStayInsideTheFolder() throws {
        let (root, folder, outside) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let inside = folder.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: inside)
        let secret = outside.appendingPathComponent("secret.txt")
        try Data("s".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link.txt"),
            withDestinationURL: secret
        )
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("dir"),
            withDestinationURL: outside
        )

        XCTAssertNoThrow(try NotesAttachmentFolder.resolveExisting(inside.path, in: folder))
        XCTAssertThrowsError(try NotesAttachmentFolder.resolveExisting(secret.path, in: folder))
        XCTAssertThrowsError(
            try NotesAttachmentFolder.resolveExisting(folder.path + "/../outside/secret.txt", in: folder)
        )
        XCTAssertThrowsError(try NotesAttachmentFolder.resolveExisting(folder.path + "/link.txt", in: folder))
        XCTAssertThrowsError(try NotesAttachmentFolder.resolveExisting(folder.path + "/dir/secret.txt", in: folder))
        XCTAssertThrowsError(try NotesAttachmentFolder.resolveExisting(folder.path, in: folder))

        XCTAssertNoThrow(try NotesAttachmentFolder.resolveNew(folder.path + "/new.png", in: folder))
        XCTAssertThrowsError(try NotesAttachmentFolder.resolveNew(outside.path + "/new.png", in: folder))
        XCTAssertThrowsError(try NotesAttachmentFolder.resolveNew(folder.path + "/../outside/new.png", in: folder))
        XCTAssertThrowsError(try NotesAttachmentFolder.resolveNew(folder.path + "/dir/new.png", in: folder))
    }

    func testAttachmentToolsRefusePathsOutsideTheFolder() async throws {
        let (root, folder, outside) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let inside = folder.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: inside)
        let secret = outside.appendingPathComponent("secret.txt")
        try Data("s".utf8).write(to: secret)
        let runner = FakeRunner()
        let all = tools(runner: runner, attachmentFolder: folder)

        do {
            _ = try await all["notes_add_attachment"]!(["id": .string(noteID), "path": .string(secret.path)])
            XCTFail("attached a file outside the folder")
        } catch {
            XCTAssertNotNil(error as? NotesWriteError)
        }
        do {
            _ = try await all["notes_save_attachment"]!([
                "id": .string(noteID), "attachmentId": "a", "path": .string(outside.path + "/out.png"),
            ])
            XCTFail("saved a file outside the folder")
        } catch {
            XCTAssertNotNil(error as? NotesWriteError)
        }
        XCTAssertTrue(runner.recorded.isEmpty)

        _ = try await all["notes_add_attachment"]!(["id": .string(noteID), "path": .string(inside.path)])
        _ = try await all["notes_save_attachment"]!([
            "id": .string(noteID), "attachmentId": "a", "path": .string(folder.path + "/out.png"),
        ])
        XCTAssertEqual(runner.recorded.map(\.name), ["addAttachment", "saveAttachment"])
    }

    func testBatchesReportEachNote() async throws {
        let bad = "x-coredata://ABC/ICNote/p99"
        let runner = FakeRunner(failingIDs: [bad])
        let all = tools(runner: runner)
        let result = try await all["notes_batch_move"]!([
            "ids": [.string(noteID), .string(bad)], "folder": "Work",
        ])
        let object = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(object["succeeded"]?.intValue, 1)
        XCTAssertEqual(object["failed"]?.intValue, 1)
        let rows = try XCTUnwrap(object["results"]?.arrayValue)
        XCTAssertEqual(rows[0].objectValue?["scriptIdentifier"]?.stringValue, movedScriptID)
        XCTAssertEqual(rows[0].objectValue?["identifier"]?.stringValue, movedUUID)
        XCTAssertEqual(rows[1].objectValue?["ok"]?.boolValue, false)
    }

    // MARK: - Either id

    /// The notes that a script was asked about, as the Notes app names them.
    private func scriptedNotes(_ runner: FakeRunner) -> [String] {
        runner.recorded.compactMap { call in
            if case .string(let id)? = call.parameters.first, id.hasPrefix("x-coredata://") { return id }
            return nil
        }
    }

    func testEveryToolThatTakesANoteTakesEitherIDAndScriptsTheNotesAppsID() async throws {
        let hash = NotesContentHash.hash(of: "Plan\nline")
        let calls: [(String, [String: Value])] = [
            ("notes_get", [:]), ("notes_show", [:]), ("notes_list_attachments", [:]), ("notes_markdown", [:]),
            ("notes_delete", ["expectedContentHash": .string(hash)]), ("notes_move", ["folder": "Archive"]),
            ("notes_append", ["text": "x"]),
            ("notes_update", ["expectedContentHash": .string(hash), "body": "x"]),
        ]
        for given in [noteID, noteUUID, noteUUID.lowercased()] {
            for (name, extra) in calls {
                let runner = FakeRunner()
                var arguments = extra
                arguments["id"] = .string(given)
                _ = try await tools(runner: runner)[name]!(arguments)
                let scripted = scriptedNotes(runner)
                XCTAssertFalse(scripted.isEmpty, "\(name) \(given)")
                XCTAssertTrue(scripted.allSatisfy { $0 == noteID }, "\(name) \(given): \(scripted)")
                XCTAssertFalse(
                    runner.recorded.contains { $0.parameters.first == .string(given) && given != noteID },
                    "\(name) sent the UUID to the Notes app"
                )
            }
        }
    }

    func testTheAttachmentToolsAndExportTakeEitherID() async throws {
        let (root, folder, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))
        let runner = FakeRunner()
        let all = tools(runner: runner, attachmentFolder: folder)
        let added = try await all["notes_add_attachment"]!([
            "id": .string(noteUUID), "path": .string(folder.path + "/a.txt"),
        ])
        _ = try await all["notes_save_attachment"]!([
            "id": .string(noteUUID), "attachmentId": "a", "path": .string(folder.path + "/out.png"),
        ])
        let exported = try await all["notes_export"]!([
            "format": "json", "ids": [.string(noteUUID), .string(noteID)],
        ])
        XCTAssertTrue(scriptedNotes(runner).allSatisfy { $0 == noteID })
        XCTAssertEqual(scriptedNotes(runner).count, 4)
        XCTAssertEqual(added.objectValue?["note"]?.objectValue?["identifier"]?.stringValue, noteUUID)
        XCTAssertEqual(added.objectValue?["note"]?.objectValue?["scriptIdentifier"]?.stringValue, noteID)
        let text = try XCTUnwrap(exported.objectValue?["text"]?.stringValue)
        let entries = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        XCTAssertEqual(entries.compactMap { $0["identifier"] as? String }, [noteUUID, noteUUID])
        XCTAssertEqual(entries.compactMap { $0["scriptIdentifier"] as? String }, [noteID, noteID])
    }

    func testExportToDownloadsWritesANewFileNamedForTheNote() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let runner = FakeRunner()
        let all = tools(runner: runner, downloadsGrant: try downloadsGrant(at: downloads))

        let first = try await all["notes_export_to_downloads"]!([
            "format": "markdown", "identifiers": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(first?["filename"]?.stringValue, "Plan.md")
        XCTAssertEqual(first?["format"]?.stringValue, "markdown")
        XCTAssertEqual(first?["count"]?.intValue, 1)
        let firstPath = try XCTUnwrap(first?["path"]?.stringValue)
        XCTAssertEqual(firstPath, downloads.appendingPathComponent("Plan.md").path)
        // The engine's Markdown shape: a title heading, then id/folder/modified lines,
        // with the body's own title line dropped rather than repeated.
        let written = try String(contentsOfFile: firstPath, encoding: .utf8)
        XCTAssertTrue(written.hasPrefix("# Plan\n\n- ID: "), written)
        XCTAssertTrue(written.contains("\n- Folder: Work\n- Modified: "), written)
        XCTAssertTrue(written.contains("- Modified: 2026-"), written)
        XCTAssertEqual(written.components(separatedBy: "Plan").count - 1, 1, written)
        XCTAssertFalse(written.contains("title:"), written)

        // A second export of the same note never replaces the first file.
        let second = try await all["notes_export_to_downloads"]!([
            "format": "markdown", "ids": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(second?["filename"]?.stringValue, "Plan 2.md")
        let several = try await all["notes_export_to_downloads"]!([
            "format": "markdown", "ids": [.string(noteUUID), .string(noteID)],
        ]).objectValue
        XCTAssertEqual(several?["filename"]?.stringValue, "Notes Export.md")
        XCTAssertEqual(several?["count"]?.intValue, 2)
        let severalPath = try XCTUnwrap(several?["path"]?.stringValue)
        XCTAssertTrue(
            try String(contentsOfFile: severalPath, encoding: .utf8).contains("\n\n---\n\n"),
            "notes are separated"
        )

        // A folder export is named for the folder, in the engine's JSON envelope.
        let folder = try await all["notes_export_to_downloads"]!([
            "format": "json", "folder": "Work",
        ]).objectValue
        XCTAssertEqual(folder?["filename"]?.stringValue, "Work.json")
        let folderPath = try XCTUnwrap(folder?["path"]?.stringValue)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderPath))
        let envelope = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(try String(contentsOfFile: folderPath, encoding: .utf8).utf8))
                as? [String: Any]
        )
        XCTAssertEqual(envelope["format"] as? String, "json")
        XCTAssertEqual(envelope["count"] as? Int, 1)
        let entries = try XCTUnwrap(envelope["notes"] as? [[String: Any]])
        XCTAssertEqual(entries.first?["title"] as? String, "Plan")
        XCTAssertEqual(entries.first?["folder"] as? String, "Work")

        // ids and identifiers together, and more than 500 notes, are refused before any read.
        let reads = runner.recorded.filter { $0.name == "getNote" }.count
        do {
            _ = try await all["notes_export_to_downloads"]!([
                "format": "markdown", "ids": [.string(noteID)], "identifiers": [.string(noteID)],
            ])
            XCTFail("ids and identifiers together ran")
        } catch {
            XCTAssertNotNil(error as? NotesWriteError)
        }
        let tooMany = (0 ..< 501).map { _ in Value.string(noteID) }
        do {
            _ = try await all["notes_export_to_downloads"]!([
                "format": "markdown", "ids": .array(tooMany),
            ])
            XCTFail("501 notes ran")
        } catch {
            XCTAssertNotNil(error as? NotesWriteError)
        }
        XCTAssertEqual(runner.recorded.filter { $0.name == "getNote" }.count, reads)
    }

    func testExportToDownloadsAcceptsNumericIdentifiers() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let runner = FakeRunner()
        let all = tools(runner: runner, downloadsGrant: try downloadsGrant(at: downloads))

        // The engine's identifiers were numeric database keys: "12" is the note whose
        // scripting id ends in p12, and it mixes freely with UUIDs and scripting ids.
        let numeric = try await all["notes_export_to_downloads"]!([
            "format": "markdown", "identifiers": [.string("12")],
        ]).objectValue
        XCTAssertEqual(numeric?["filename"]?.stringValue, "Plan.md")
        XCTAssertEqual(numeric?["count"]?.intValue, 1)

        let mixed = try await all["notes_export_to_downloads"]!([
            "format": "markdown", "ids": [.string("12"), .string(noteUUID), .string(noteID)],
        ]).objectValue
        XCTAssertEqual(mixed?["filename"]?.stringValue, "Notes Export.md")
        XCTAssertEqual(mixed?["count"]?.intValue, 3)

        // A known-shape numeric id with no such note is refused, and reads no note.
        let reads = runner.recorded.filter { $0.name == "getNote" }.count
        do {
            _ = try await all["notes_export_to_downloads"]!([
                "format": "markdown", "identifiers": [.string("404")],
            ])
            XCTFail("an unknown numeric id ran")
        } catch {
            XCTAssertTrue("\(error)".contains("numeric id 404"), "\(error)")
        }
        XCTAssertEqual(runner.recorded.filter { $0.name == "getNote" }.count, reads)
    }

    func testExportToDownloadsByFolderIDNamesTheFileForTheFolder() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let runner = FakeRunner()
        let all = tools(runner: runner, downloadsGrant: try downloadsGrant(at: downloads))

        // folderId 3 is the scripting folder p3, "Work": the file is named for the
        // folder, not for the number, whichever spelling carries the id.
        for folderID: Value in [.int(3), .string("3")] {
            let exported = try await all["notes_export_to_downloads"]!([
                "format": "markdown", "folderId": folderID,
            ]).objectValue
            XCTAssertEqual(exported?["count"]?.intValue, 1, "\(folderID)")
            XCTAssertTrue(
                (exported?["filename"]?.stringValue ?? "").hasPrefix("Work"),
                "\(folderID): \(String(describing: exported))"
            )
        }

        // folderId with identifiers, or a negative one, is refused before any read.
        let reads = runner.recorded.filter { $0.name == "getNote" }.count
        for arguments: [String: Value] in [
            ["format": "markdown", "folderId": .int(3), "identifiers": [.string("12")]],
            ["format": "markdown", "folderId": .int(-1)],
            ["format": "markdown", "folderId": .string("Work")],
        ] {
            do {
                _ = try await all["notes_export_to_downloads"]!(arguments)
                XCTFail("folderId ran: \(arguments)")
            } catch {
                XCTAssertNotNil(error as? NotesWriteError, "\(error)")
            }
        }
        XCTAssertEqual(runner.recorded.filter { $0.name == "getNote" }.count, reads)
    }

    func testExportToDownloadsHTMLEmbedsAttachmentsAndNamesWhatItCouldNot() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let photo = root.appendingPathComponent("photo.png")
        try Data("PNGDATA".utf8).write(to: photo)
        let runner = FakeRunner(
            html: "<div><h1>Plan</h1></div><div><img src=\"cid:photo.png\"></div>",
            attachmentCount: 2
        )
        let all = tools(
            runner: runner,
            downloadsGrant: try downloadsGrant(at: downloads),
            exportAssetLookup: { _ in
                [
                    NotesExportAsset(
                        identifier: "E1A5F3B7-0C28-4D96-B4E2-6A9D1C7F3085",
                        fileName: "photo.png",
                        url: photo,
                        typeIdentifier: "public.png"
                    ),
                    NotesExportAsset(
                        identifier: nil,
                        fileName: "missing.pdf",
                        url: nil,
                        typeIdentifier: "com.adobe.pdf"
                    ),
                ]
            }
        )

        let exported = try await all["notes_export_to_downloads"]!([
            "format": "html", "identifiers": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(exported?["filename"]?.stringValue, "Plan.html")
        XCTAssertEqual(
            exported?["notEmbeddedAttachments"]?.arrayValue?.compactMap(\.stringValue),
            ["missing.pdf"]
        )
        let written = try String(contentsOfFile: try XCTUnwrap(exported?["path"]?.stringValue), encoding: .utf8)
        XCTAssertTrue(written.contains("data:image/png;base64,UE5HREFUQQ=="), written)
        XCTAssertFalse(written.contains("cid:photo.png"), written)
        XCTAssertTrue(written.contains("missing.pdf unavailable"), written)

        // A second HTML export never replaces the first file, embedded or not.
        let second = try await all["notes_export_to_downloads"]!([
            "format": "html", "identifiers": [.string(noteUUID)],
        ]).objectValue
        XCTAssertEqual(second?["filename"]?.stringValue, "Plan 2.html")
        XCTAssertEqual(
            try String(contentsOfFile: try XCTUnwrap(exported?["path"]?.stringValue), encoding: .utf8),
            written
        )
    }

    func testHTMLEmbedderRewritesReferencesAndAppendsUnmatchedFiles() throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("photo.png")
        try Data("PNGDATA".utf8).write(to: photo)
        let notes = root.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: notes)
        let attachmentID = "E1A5F3B7-0C28-4D96-B4E2-6A9D1C7F3085"
        var embedder = NotesHTMLAssetEmbedder()
        let html = embedder.embed(
            bodyHTML: "<div><img src=\"cid:\(attachmentID)\"></div>",
            assets: [
                NotesExportAsset(identifier: attachmentID, fileName: "photo.png", url: photo, typeIdentifier: nil),
                NotesExportAsset(identifier: nil, fileName: "notes.txt", url: notes, typeIdentifier: nil),
            ]
        )
        XCTAssertTrue(html.contains("src=\"data:image/png;base64,UE5HREFUQQ==\""), html)
        XCTAssertTrue(html.contains("<a href=\"data:text/plain;base64,aGVsbG8=\""), html)
        XCTAssertTrue(html.contains("notes.txt"), html)
        XCTAssertEqual(embedder.notEmbeddedAttachments, [])
        XCTAssertEqual(
            NotesHTMLAssetEmbedder.mimeType(
                for: NotesExportAsset(identifier: nil, fileName: "a.jpg", url: nil, typeIdentifier: "public.jpeg")
            ),
            "image/jpeg"
        )
        XCTAssertEqual(
            NotesHTMLAssetEmbedder.mimeType(
                for: NotesExportAsset(identifier: nil, fileName: "a.bin", url: nil, typeIdentifier: nil)
            ),
            "application/octet-stream"
        )
    }

    func testHTMLEmbedderDegradesMissingOversizedAndPastBudgetFiles() throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let big = root.appendingPathComponent("big.png")
        try Data(repeating: 0x41, count: 8).write(to: big)
        let small = root.appendingPathComponent("small.png")
        try Data("abc".utf8).write(to: small)

        // Over the per-file cap: the body's own reference stays, and the file is named.
        var capped = NotesHTMLAssetEmbedder(maximumAssetBytes: 4, maximumTotalBytes: 1024)
        let kept = capped.embed(
            bodyHTML: "<div><img src=\"cid:big.png\"></div>",
            assets: [NotesExportAsset(identifier: nil, fileName: "big.png", url: big, typeIdentifier: nil)]
        )
        XCTAssertTrue(kept.contains("cid:big.png"), kept)
        XCTAssertEqual(capped.notEmbeddedAttachments, ["big.png"])

        // Missing file, unmatched: an unavailable figure, as the engine renders.
        var missing = NotesHTMLAssetEmbedder(maximumAssetBytes: 1024, maximumTotalBytes: 1024)
        let unavailable = missing.embed(
            bodyHTML: "<div>text</div>",
            assets: [NotesExportAsset(identifier: nil, fileName: "gone.pdf", url: nil, typeIdentifier: nil)]
        )
        XCTAssertTrue(unavailable.contains("gone.pdf unavailable"), unavailable)
        XCTAssertEqual(missing.notEmbeddedAttachments, ["gone.pdf"])

        // Past the total budget the second file keeps its reference; the first embeds.
        var budgeted = NotesHTMLAssetEmbedder(maximumAssetBytes: 1024, maximumTotalBytes: 4)
        let budgetedHTML = budgeted.embed(
            bodyHTML: "<div><img src=\"cid:small.png\"><img src=\"cid:big.png\"></div>",
            assets: [
                NotesExportAsset(identifier: nil, fileName: "small.png", url: small, typeIdentifier: nil),
                NotesExportAsset(identifier: nil, fileName: "big.png", url: big, typeIdentifier: nil),
            ]
        )
        XCTAssertTrue(budgetedHTML.contains("data:image/png;base64,YWJj"), budgetedHTML)
        XCTAssertTrue(budgetedHTML.contains("cid:big.png"), budgetedHTML)
        XCTAssertEqual(budgeted.notEmbeddedAttachments, ["big.png"])
    }

    func testSaveAttachmentCanWriteInsideDownloads() async throws {
        let (root, folder, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let runner = FakeRunner()
        let all = tools(runner: runner, attachmentFolder: folder, downloadsGrant: try downloadsGrant(at: downloads))

        _ = try await all["notes_save_attachment"]!([
            "id": .string(noteID), "attachmentId": "a",
            "path": .string(downloads.path + "/out.png"), "inDownloads": true,
        ])
        XCTAssertEqual(runner.recorded.last?.name, "saveAttachment")
        XCTAssertEqual(runner.recorded.last?.parameters.last, .string(downloads.path + "/out.png"))

        // With inDownloads, the attachments folder is outside the allowed folder.
        do {
            _ = try await all["notes_save_attachment"]!([
                "id": .string(noteID), "attachmentId": "a",
                "path": .string(folder.path + "/out.png"), "inDownloads": true,
            ])
            XCTFail("a path outside Downloads ran")
        } catch {
            XCTAssertNotNil(error as? NotesWriteError)
        }
        XCTAssertEqual(runner.recorded.filter { $0.name == "saveAttachment" }.count, 1)
    }

    func testDownloadsWritesRefuseWithoutAGrantAndWriteNothing() async throws {
        let (root, folder, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let runner = FakeRunner()
        let all = tools(
            runner: runner,
            attachmentFolder: folder,
            downloadsGrant: try ungrantedDownloads(at: downloads),
            attachmentLocator: { _ in
                NotesLocatedAttachment(
                    noteScriptID: "x-coredata://ABC/ICNote/p12",
                    attachmentScriptID: "x-coredata://ABC/ICAttachment/p9",
                    fileName: "photo.png"
                )
            }
        )

        // An export refuses before any note is read.
        do {
            _ = try await all["notes_export_to_downloads"]!(["format": "markdown", "ids": [.string(noteID)]])
            XCTFail("an export with no grant ran")
        } catch let error as NotesWriteError {
            guard case .invalid(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("Grant Downloads Access"), message)
        }
        XCTAssertEqual(runner.recorded.filter { $0.name == "getNote" }.count, 0)

        // So do both Downloads saves: by explicit path, and by identifier alone.
        for arguments: [String: Value] in [
            [
                "id": .string(noteID), "attachmentId": "a",
                "path": .string(downloads.path + "/out.png"), "inDownloads": true,
            ],
            ["identifier": .string("photo-id"), "inDownloads": true],
        ] {
            do {
                _ = try await all["notes_save_attachment"]!(arguments)
                XCTFail("a save with no grant ran: \(arguments)")
            } catch let error as NotesWriteError {
                guard case .invalid(let message) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(message.contains("Grant Downloads Access"), message)
            }
        }
        XCTAssertEqual(runner.recorded.filter { $0.name == "saveAttachment" }.count, 0)
        let written = try FileManager.default.contentsOfDirectory(atPath: downloads.path)
        XCTAssertTrue(written.isEmpty, "\(written)")
    }

    func testSaveAttachmentByIdentifierAloneTakesASanitizedNeverReplacedName() async throws {
        let (root, folder, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        // The attachment's sanitized name is taken, so the save takes the next free one.
        try Data("old".utf8).write(to: downloads.appendingPathComponent("Trip_ Day 1.png"))
        let runner = FakeRunner()
        let all = tools(
            runner: runner,
            attachmentFolder: folder,
            downloadsGrant: try downloadsGrant(at: downloads),
            attachmentLocator: { identifier in
                XCTAssertEqual(identifier, "photo-id")
                return NotesLocatedAttachment(
                    noteScriptID: "x-coredata://ABC/ICNote/p12",
                    attachmentScriptID: "x-coredata://ABC/ICAttachment/p9",
                    fileName: "Trip: Day 1.png"
                )
            }
        )

        let result = try await all["notes_save_attachment"]!([
            "identifier": .string("photo-id"), "inDownloads": true,
        ]).objectValue
        let expected = downloads.appendingPathComponent("Trip_ Day 1 2.png")
        XCTAssertEqual(result?["path"]?.stringValue, expected.path)
        XCTAssertEqual(result?["filename"]?.stringValue, "Trip_ Day 1 2.png")
        XCTAssertEqual(result?["identifier"]?.stringValue, "photo-id")
        XCTAssertEqual(runner.recorded.last?.name, "saveAttachment")
        XCTAssertEqual(runner.recorded.last?.parameters.first, .string("x-coredata://ABC/ICNote/p12"))
        XCTAssertEqual(runner.recorded.last?.parameters.last, .string(expected.path))
        // The file already there was not replaced.
        XCTAssertEqual(
            try String(contentsOf: downloads.appendingPathComponent("Trip_ Day 1.png"), encoding: .utf8),
            "old"
        )
    }

    func testSaveAttachmentByIdentifierAloneRefusesAnUnknownIdentifier() async throws {
        let (root, _, _) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let all = tools(
            downloadsGrant: try downloadsGrant(at: downloads),
            attachmentLocator: { _ in nil }
        )
        do {
            _ = try await all["notes_save_attachment"]!([
                "identifier": .string("no-such-attachment"), "inDownloads": true,
            ])
            XCTFail("an unknown identifier saved")
        } catch let error as NotesWriteError {
            guard case .invalid(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("no attachment has the identifier no-such-attachment"), message)
        }
    }

    func testDownloadsGrantRefusesTheWrongFolderAndRunsInsideTheGrant() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-downloads-grant-\(UUID().uuidString)")
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-downloads-elsewhere-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let suite = "imcp-downloads-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let grant = NotesDownloadsGrant(defaults: defaults, expectedFolder: directory)

        XCTAssertFalse(grant.hasGrant)
        XCTAssertThrowsError(try grant.withAccess { _ in () }) {
            XCTAssertEqual($0 as? NotesDownloadsGrant.Failure, .notGranted)
        }
        XCTAssertThrowsError(try grant.storeGrant(for: elsewhere)) {
            XCTAssertEqual($0 as? NotesDownloadsGrant.Failure, .wrongFolder)
        }
        XCTAssertFalse(grant.hasGrant)

        try grant.storeGrant(for: directory)
        XCTAssertTrue(grant.hasGrant)
        let resolved = try grant.withAccess { $0 }
        XCTAssertEqual(
            resolved.resolvingSymlinksInPath().path,
            directory.resolvingSymlinksInPath().path
        )

        // A bookmark that resolves to the wrong folder grants nothing.
        let bogus = NotesDownloadsGrant(defaults: defaults, expectedFolder: elsewhere)
        XCTAssertThrowsError(try bogus.withAccess { _ in () }) {
            XCTAssertEqual($0 as? NotesDownloadsGrant.Failure, .unusable)
        }

        grant.removeGrant()
        XCTAssertFalse(grant.hasGrant)
        XCTAssertThrowsError(try grant.withAccess { _ in () }) {
            XCTAssertEqual($0 as? NotesDownloadsGrant.Failure, .notGranted)
        }
    }

    func testDownloadsExportsTakeTheEnginesShapes() throws {
        var fields = noteFields(plain: "One\nbody", attachments: 3)
        fields[1] = "One"
        fields[7] = "<div><h1>One</h1></div><div>body</div>"
        let one = NotesExportItem(try NotesScriptNote(fields: fields), uuid: noteUUID)
        let two = try item("Two")

        let markdown = NotesExporter.downloadsMarkdown([one, two])
        XCTAssertTrue(markdown.hasPrefix("# One\n\n- ID: \(noteUUID)\n- Folder: Work\n- Modified: "), markdown)
        XCTAssertTrue(markdown.contains("\n- Attachments: 3\n"), markdown)
        XCTAssertFalse(
            (markdown.components(separatedBy: "\n\n---\n\n").last ?? "").contains("- Attachments:"),
            markdown
        )
        XCTAssertTrue(markdown.contains("\n\n---\n\n# Two\n"), markdown)
        XCTAssertTrue(markdown.hasSuffix("body\n"), markdown)
        XCTAssertEqual(markdown.components(separatedBy: "# One").count - 1, 1, markdown)

        let json = try NotesExporter.downloadsJSON([one])
        let envelope = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(envelope["format"] as? String, "json")
        XCTAssertEqual(envelope["count"] as? Int, 1)
        let entries = try XCTUnwrap(envelope["notes"] as? [[String: Any]])
        XCTAssertEqual(entries.first?["id"] as? String, noteUUID)
        XCTAssertEqual(entries.first?["title"] as? String, "One")
        XCTAssertEqual(entries.first?["folder"] as? String, "Work")
        XCTAssertEqual(entries.first?["attachmentCount"] as? Int, 3)
        XCTAssertEqual(entries.first?["markdown"] as? String, "# One\nbody")
        XCTAssertEqual(entries.first?["identifier"] as? String, noteUUID)
        XCTAssertEqual(entries.first?["scriptIdentifier"] as? String, noteID)
        XCTAssertEqual(entries.first?["locked"] as? Bool, false)

        let html = try NotesExporter.downloadsExport([one], as: .html, title: "One").content
        XCTAssertTrue(html.contains("<title>One</title>"), html)

        XCTAssertEqual(NotesExporter.downloadsMarkdown([]), "")
    }

    func testSavedSearchToolsRoundTripThroughTheStore() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-searches-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let all = tools(savedSearchFile: file)

        var items = try await all["notes_list_saved_searches"]!([:]).objectValue?["items"]?.arrayValue
        XCTAssertEqual(items?.count, 0)

        items = try await all["notes_save_saved_search"]!([
            "name": "Work", "query": "folder:Work",
        ]).objectValue?["items"]?.arrayValue
        XCTAssertEqual(items?.count, 1)
        let id = try XCTUnwrap(items?.first?.objectValue?["id"]?.stringValue)
        XCTAssertEqual(items?.first?.objectValue?["name"]?.stringValue, "Work")
        XCTAssertEqual(items?.first?.objectValue?["query"]?.stringValue, "folder:Work")

        items = try await all["notes_save_saved_search"]!([
            "id": .string(id), "name": "Work notes", "query": "folder:Work AND has:checklist",
        ]).objectValue?["items"]?.arrayValue
        XCTAssertEqual(items?.count, 1)
        XCTAssertEqual(items?.first?.objectValue?["id"]?.stringValue, id)
        XCTAssertEqual(items?.first?.objectValue?["name"]?.stringValue, "Work notes")

        items = try await all["notes_delete_saved_search"]!(["id": .string(id)])
            .objectValue?["items"]?.arrayValue
        XCTAssertEqual(items?.count, 0)
    }

    func testResultsCarryBothIDs() async throws {
        let all = tools()
        let hash = NotesContentHash.hash(of: "Plan\nline")
        let get = try await all["notes_get"]!(["id": .string(noteID)]).objectValue
        XCTAssertEqual(get?["identifier"]?.stringValue, noteUUID)
        XCTAssertEqual(get?["scriptIdentifier"]?.stringValue, noteID)
        XCTAssertEqual(get?["folderIdentifier"]?.stringValue, folderUUID)
        XCTAssertEqual(get?["folderScriptIdentifier"]?.stringValue, folderScriptID)

        let results: [(String, Value)] = [
            (
                "update",
                try await all["notes_update"]!([
                    "id": .string(noteUUID), "expectedContentHash": .string(hash), "body": "x",
                ])
            ),
            ("append", try await all["notes_append"]!(["id": .string(noteID), "text": "x"])),
            (
                "delete",
                try await all["notes_delete"]!(["id": .string(noteID), "expectedContentHash": .string(hash)])
            ),
            ("show", try await all["notes_show"]!(["id": .string(noteID)])),
        ]
        for (label, value) in results {
            XCTAssertEqual(value.objectValue?["identifier"]?.stringValue, noteUUID, label)
            XCTAssertEqual(value.objectValue?["scriptIdentifier"]?.stringValue, noteID, label)
        }

        // A move can give the note a new id, which is named by its own pair.
        let moved = try await all["notes_move"]!(["id": .string(noteUUID), "folder": "Archive"]).objectValue
        XCTAssertEqual(moved?["identifier"]?.stringValue, movedUUID)
        XCTAssertEqual(moved?["scriptIdentifier"]?.stringValue, movedScriptID)

        let recent = try await all["notes_list_recent"]!([:]).objectValue?["itemListElement"]?.arrayValue?.first?
            .objectValue
        XCTAssertEqual(recent?["identifier"]?.stringValue, noteUUID)
        XCTAssertEqual(recent?["scriptIdentifier"]?.stringValue, noteID)
        XCTAssertEqual(recent?["folderIdentifier"]?.stringValue, folderUUID)

        let tree = try await all["notes_folder_tree"]!([:]).objectValue?["itemListElement"]?.arrayValue?.first?
            .objectValue
        XCTAssertEqual(tree?["identifier"]?.stringValue, folderUUID)
        XCTAssertEqual(tree?["scriptIdentifier"]?.stringValue, folderScriptID)

        let location = try await all["notes_default_location"]!([:]).objectValue?["folder"]?.objectValue
        XCTAssertEqual(location?["identifier"]?.stringValue, folderUUID)
        XCTAssertEqual(location?["scriptIdentifier"]?.stringValue, folderScriptID)
    }

    func testResultsKeepTheScriptIDAndOmitTheUUIDTheyCantResolve() async throws {
        let all = tools(mapper: FakeNotesIDMapper())
        let get = try await all["notes_get"]!(["id": .string(noteID)]).objectValue
        XCTAssertEqual(get?["scriptIdentifier"]?.stringValue, noteID)
        XCTAssertNil(get?["identifier"])
        XCTAssertNil(get?["folderIdentifier"])
        XCTAssertEqual(get?["folderScriptIdentifier"]?.stringValue, folderScriptID)

        let broken = tools(mapper: FakeNotesIDMapper(failure: .unavailable("no access")))
        let hash = NotesContentHash.hash(of: "Plan\nline")
        let update = try await broken["notes_update"]!([
            "id": .string(noteID), "expectedContentHash": .string(hash), "body": "x",
        ]).objectValue
        XCTAssertEqual(update?["scriptIdentifier"]?.stringValue, noteID)
        XCTAssertNil(update?["identifier"])
        let folders = try await broken["notes_folder_tree"]!([:]).objectValue
        XCTAssertEqual(
            folders?["itemListElement"]?.arrayValue?.first?.objectValue?["scriptIdentifier"]?.stringValue,
            folderScriptID
        )
    }

    func testAUUIDThatCantBeTranslatedChangesNothing() async throws {
        let runner = FakeRunner()
        let stranger = "6C2E9D18-3F7A-4B50-A1D4-8E0B5F2C7A93"
        for mapper in [FakeNotesIDMapper(), FakeNotesIDMapper(failure: .unavailable("no access"))] {
            let all = tools(runner: runner, mapper: mapper)
            for name in ["notes_delete", "notes_get", "notes_append"] {
                do {
                    _ = try await all[name]!(["id": .string(stranger), "text": "x"])
                    XCTFail("\(name) ran")
                } catch {
                    XCTAssertNotNil(error as? NotesWriteError, "\(name)")
                }
            }
        }
        XCTAssertTrue(runner.recorded.isEmpty)
        // The Notes app's own id needs no translation, so it works while the database can't be read.
        let broken = tools(runner: runner, mapper: FakeNotesIDMapper(failure: .unavailable("no access")))
        _ = try await broken["notes_delete"]!([
            "id": .string(noteID), "expectedContentHash": .string(NotesContentHash.hash(of: "Plan\nline")),
        ])
        XCTAssertEqual(runner.recorded.map(\.name), ["getNote", "deleteNote"])
    }

    func testABatchWithAnUnknownUUIDFailsOnlyThatNote() async throws {
        let runner = FakeRunner()
        let stranger = "6C2E9D18-3F7A-4B50-A1D4-8E0B5F2C7A93"
        let hash = Value.string(NotesContentHash.hash(of: runner.plain))
        let result = try await tools(runner: runner)["notes_batch_delete"]!([
            "ids": [.string(noteUUID), .string(stranger), .string(movedScriptID)],
            "expectedContentHashes": [noteUUID: hash, stranger: hash, movedScriptID: hash],
        ])
        let object = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(object["succeeded"]?.intValue, 2)
        XCTAssertEqual(object["failed"]?.intValue, 1)
        let rows = try XCTUnwrap(object["results"]?.arrayValue)
        XCTAssertEqual(rows[0].objectValue?["identifier"]?.stringValue, noteUUID)
        XCTAssertEqual(rows[0].objectValue?["scriptIdentifier"]?.stringValue, noteID)
        XCTAssertEqual(rows[1].objectValue?["ok"]?.boolValue, false)
        XCTAssertNil(rows[1].objectValue?["scriptIdentifier"])
        XCTAssertEqual(rows[2].objectValue?["scriptIdentifier"]?.stringValue, movedScriptID)
        // Each note is read to compare its hash, then deleted.
        XCTAssertEqual(scriptedNotes(runner), [noteID, noteID, movedScriptID, movedScriptID])
    }

    func testDescriptionsSayBothIDsAreAccepted() throws {
        for tool in tools().values {
            // The saved-search tools' id names a saved search, not a note.
            if tool.name.contains("saved_search") { continue }
            let schema = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tool.inputSchema))
            let properties = (schema as? [String: Any])?["properties"] as? [String: Any]
            guard let id = properties?["id"] as? [String: Any] else { continue }
            let description = try XCTUnwrap(id["description"] as? String, tool.name)
            XCTAssertTrue(description.contains("UUID"), tool.name)
            XCTAssertTrue(description.contains("x-coredata://"), tool.name)
        }
        XCTAssertFalse(tools().values.contains { $0.description.contains("as returned by notes_create") })
    }

    // MARK: - Attachments

    /// Returns each state in turn, then the last one again.
    private final class FakeAttachmentReader: NotesAttachmentReading {
        private let states = OSAllocatedUnfairLock(initialState: [Result<NotesAttachmentState, Error>]())
        private let reads = OSAllocatedUnfairLock(initialState: 0)
        var readCount: Int { reads.withLock { $0 } }
        init(_ states: [Result<NotesAttachmentState, Error>]) { self.states.withLock { $0 = states } }
        func state(ofNote scriptID: String) async throws -> NotesAttachmentState {
            let index = reads.withLock { value -> Int in
                defer { value += 1 }; return value
            }
            let all = states.withLock { $0 }
            return try all[min(index, all.count - 1)].get()
        }
    }

    private func row(_ id: String, marked: Bool = false) -> NotesAttachmentRow {
        NotesAttachmentRow(
            id: id,
            type: "public.png",
            name: "\(id).png",
            url: nil,
            summary: nil,
            mediaFiles: ["\(id).png"],
            markedForDeletion: marked
        )
    }

    private func attachmentGuard(
        _ states: [Result<NotesAttachmentState, Error>],
        backups: URL? = nil
    ) -> (NotesAttachmentGuard, FakeAttachmentReader, URL) {
        let reader = FakeAttachmentReader(states)
        let folder =
            backups
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(
                "attachment-guard-\(UUID().uuidString)"
            )
        return (
            NotesAttachmentGuard(
                reader: reader,
                backups: NotesAttachmentBackupStore(root: folder),
                delays: [.zero, .zero]
            ), reader, folder
        )
    }

    private func state(trash: Bool, _ rows: [NotesAttachmentRow]) -> Result<NotesAttachmentState, Error> {
        .success(NotesAttachmentState(exists: true, inRecentlyDeleted: trash, rows: rows))
    }

    /// Records what it was asked to recover and answers like a recover that worked.
    private final class FakeRecovery: NotesRecovering {
        private let asked = OSAllocatedUnfairLock(initialState: [(String, NotesRecover.Destination)]())
        var requests: [(String, NotesRecover.Destination)] { asked.withLock { $0 } }
        func recover(
            scriptID: String,
            title: String,
            to destination: NotesRecover.Destination
        ) async throws -> NotesRecover.Outcome {
            asked.withLock { $0.append((scriptID, destination)) }
            return NotesRecover.Outcome(
                scriptID: scriptID,
                title: title,
                folder: "Work",
                account: "iCloud",
                snapshot: nil,
                marksCleared: 0,
                marksClearedAgain: 0,
                verified: true
            )
        }
    }

    func testMovingANoteWithAttachmentsOutOfRecentlyDeletedGoesThroughRecoverNotScripting() async throws {
        let (guarded, _, _) = attachmentGuard([state(trash: true, [row("a"), row("b")])])
        let runner = FakeRunner(folder: "Recently Deleted", attachmentCount: 2)
        let recovery = FakeRecovery()
        let all = tools(runner: runner, attachmentGuard: guarded, recovery: recovery)
        let moved = try await all["notes_move"]!(["id": .string(noteID), "folder": "Work", "account": "iCloud"])
        XCTAssertEqual(moved.objectValue?["folder"]?.stringValue, "Work")
        let batch = try await all["notes_batch_move"]!(["ids": [.string(noteID)], "folder": "Work"])
        XCTAssertEqual(batch.objectValue?["succeeded"]?.intValue, 1)
        XCTAssertEqual(recovery.requests.count, 2)
        XCTAssertEqual(recovery.requests[0].0, noteID)
        XCTAssertEqual(recovery.requests[0].1, NotesRecover.Destination(path: "Work", folderID: nil, account: "iCloud"))
        XCTAssertFalse(runner.recorded.contains { $0.name == "moveNote" })
    }

    func testARecoverThatCannotRunIsAnErrorThatNamesPrivateFeaturesAndMovesNothing() async throws {
        let (guarded, _, _) = attachmentGuard([state(trash: true, [row("a"), row("b")])])
        let runner = FakeRunner(folder: "Recently Deleted", attachmentCount: 2)
        let all = tools(runner: runner, attachmentGuard: guarded)
        do {
            _ = try await all["notes_move"]!(["id": .string(noteID), "folder": "Work"])
            XCTFail("expected an error")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("Private Notes features"), message)
            XCTAssertTrue(message.contains("Recover"), message)
        }
        XCTAssertFalse(runner.recorded.contains { $0.name == "moveNote" })
    }

    func testANoteInRecentlyDeletedThatCannotBeCheckedIsNotMoved() async throws {
        let (guarded, _, _) = attachmentGuard([.failure(NotesAttachmentGuardError(message: "no access"))])
        let runner = FakeRunner(folder: "Recently Deleted")
        do {
            _ = try await tools(runner: runner, attachmentGuard: guarded)["notes_move"]!([
                "id": .string(noteID), "folder": "Work",
            ])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("could not check"), error.localizedDescription)
        }
        XCTAssertFalse(runner.recorded.contains { $0.name == "moveNote" })
    }

    func testANoteInRecentlyDeletedWithoutAttachmentsStillMoves() async throws {
        let (guarded, _, _) = attachmentGuard([state(trash: true, [])])
        let runner = FakeRunner(folder: "Recently Deleted")
        let result = try await tools(runner: runner, attachmentGuard: guarded)["notes_move"]!([
            "id": .string(noteID), "folder": "Work",
        ])
        XCTAssertEqual(result.objectValue?["folder"]?.stringValue, "Archive")
        XCTAssertTrue(runner.recorded.contains { $0.name == "moveNote" })
    }

    func testAMoveOfANoteWithAttachmentsSavesThemFirstAndChecksThemAfterwards() async throws {
        let rows = [row("a"), row("b")]
        let (guarded, reader, folder) = attachmentGuard([state(trash: false, rows)])
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = FakeRunner(attachmentCount: 2)
        let result = try await tools(runner: runner, attachmentGuard: guarded)["notes_move"]!([
            "id": .string(noteID), "folder": "Work",
        ])
        let object = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(object["attachmentsChecked"]?.intValue, 2)
        let backup = try XCTUnwrap(object["attachmentBackup"]?.stringValue)
        XCTAssertTrue(backup.hasPrefix(folder.path), backup)
        let saved = try String(contentsOfFile: backup, encoding: .utf8)
        XCTAssertTrue(saved.contains("a.png") && saved.contains("b.png"), saved)
        // One read to check where the note is, one to save, then one per delay after the move.
        XCTAssertEqual(reader.readCount, 4)
    }

    func testAMoveThatLeavesAnAttachmentMarkedForDeletionIsAnErrorThatNamesTheBackup() async throws {
        let rows = [row("a"), row("b")]
        let (guarded, _, folder) = attachmentGuard([
            state(trash: false, rows), state(trash: false, rows),
            state(trash: false, [row("a"), row("b", marked: true)]),
        ])
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = FakeRunner(attachmentCount: 2)
        do {
            _ = try await tools(runner: runner, attachmentGuard: guarded)["notes_move"]!([
                "id": .string(noteID), "folder": "Work",
            ])
            XCTFail("expected the loss to be reported")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("b.png is marked for deletion"), message)
            XCTAssertTrue(message.contains(folder.path), message)
            XCTAssertTrue(message.contains("don't quit Notes"), message)
        }
        XCTAssertTrue(runner.recorded.contains { $0.name == "moveNote" })
    }

    func testADeleteThatLosesAnAttachmentIsAnErrorAndOneThatKeepsThemReportsTheBackup() async throws {
        let rows = [row("a")]
        let hash = NotesContentHash.hash(of: "Plan\nline")
        let (lost, _, lostFolder) = attachmentGuard([state(trash: false, rows), state(trash: true, [])])
        defer { try? FileManager.default.removeItem(at: lostFolder) }
        do {
            _ = try await tools(runner: FakeRunner(attachmentCount: 1), attachmentGuard: lost)["notes_delete"]!([
                "id": .string(noteID), "expectedContentHash": .string(hash),
            ])
            XCTFail("expected the loss to be reported")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("a.png is missing"), error.localizedDescription)
        }
        let (kept, _, keptFolder) = attachmentGuard([state(trash: false, rows), state(trash: true, rows)])
        defer { try? FileManager.default.removeItem(at: keptFolder) }
        let result = try await tools(runner: FakeRunner(attachmentCount: 1), attachmentGuard: kept)["notes_delete"]!([
            "id": .string(noteID), "expectedContentHash": .string(hash),
        ])
        XCTAssertEqual(result.objectValue?["attachmentsChecked"]?.intValue, 1)
        XCTAssertNotNil(result.objectValue?["attachmentBackup"]?.stringValue)
        let batch = try await tools(runner: FakeRunner(attachmentCount: 1), attachmentGuard: kept)[
            "notes_batch_delete"
        ]!([
            "ids": [.string(noteID)], "expectedContentHashes": [noteID: .string(hash)],
        ])
        XCTAssertEqual(batch.objectValue?["succeeded"]?.intValue, 1)
    }

    func testNoBackupIsWrittenWhenTheBackupCannotBeSavedAndNothingMoves() async throws {
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let (guarded, _, _) = attachmentGuard([state(trash: false, [row("a")])], backups: blocker)
        let runner = FakeRunner(attachmentCount: 1)
        do {
            _ = try await tools(runner: runner, attachmentGuard: guarded)["notes_move"]!([
                "id": .string(noteID), "folder": "Work",
            ])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("could not save a backup"), error.localizedDescription)
        }
        XCTAssertFalse(runner.recorded.contains { $0.name == "moveNote" })
    }

    func testADeleteIsRefusedWhenTheDatabaseCannotBeReadAndScriptingCountsAttachments() async throws {
        let (guarded, _, _) = attachmentGuard([.failure(NotesAttachmentGuardError(message: "authorization denied"))])
        let hash = Value.string(NotesContentHash.hash(of: "Plan\nline"))
        let withAttachments = FakeRunner(attachmentCount: 1)
        do {
            _ = try await tools(runner: withAttachments, attachmentGuard: guarded)["notes_delete"]!([
                "id": .string(noteID), "expectedContentHash": hash,
            ])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Full Disk Access"), error.localizedDescription)
        }
        XCTAssertFalse(withAttachments.recorded.contains { $0.name == "deleteNote" })
        let plain = FakeRunner(attachmentCount: 0)
        _ = try await tools(runner: plain, attachmentGuard: guarded)["notes_delete"]!([
            "id": .string(noteID), "expectedContentHash": hash,
        ])
        XCTAssertTrue(plain.recorded.contains { $0.name == "deleteNote" })
    }

    func testAMoveWhoseCheckCannotReadBackReportsItUnverified() async throws {
        let rows = [row("a")]
        let (guarded, _, folder) = attachmentGuard([
            state(trash: false, rows), state(trash: false, rows),
            .failure(NotesAttachmentGuardError(message: "authorization denied")),
        ])
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await tools(runner: FakeRunner(attachmentCount: 1), attachmentGuard: guarded)["notes_move"]!([
            "id": .string(noteID), "folder": "Work",
        ])
        let object = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(object["attachmentsVerified"]?.boolValue, false)
        XCTAssertTrue(try XCTUnwrap(object["warning"]?.stringValue).contains("unverified"))
    }

    func testDeletingAFolderBacksUpItsNotesAttachmentsOrDeletesNothing() async throws {
        let log = FolderLog()
        let engine = folderEngine(log)
        let tree = FakeFolderTree([folderRecord("F-WORK", "Work", parent: nil, depth: 0)])
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let (blocked, _, _) = attachmentGuard([state(trash: false, [row("a")])], backups: blocker)
        let runner = FakeRunner(attachmentCount: 1)
        do {
            _ = try await tools(runner: runner, attachmentGuard: blocked, folderEngine: engine, folderTree: tree)[
                "notes_delete_folder"
            ]!(["folder": "Work", "deleteContents": true])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Nothing was changed"), error.localizedDescription)
        }
        XCTAssertFalse(runner.recorded.contains { $0.name == "deleteNote" })
        XCTAssertFalse(log.entries.contains { $0.hasPrefix("rmfolder F-") })

        let (kept, _, folder) = attachmentGuard([state(trash: false, [row("a")]), state(trash: true, [row("a")])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let deleted = try await tools(
            runner: FakeRunner(attachmentCount: 1),
            attachmentGuard: kept,
            folderEngine: engine,
            folderTree: tree
        )["notes_delete_folder"]!(["folder": "Work", "deleteContents": true])
        let object = try XCTUnwrap(deleted.objectValue)
        let note = try XCTUnwrap(object["notesTrashed"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(note["attachmentsChecked"]?.intValue, 1)
        XCTAssertNotNil(note["attachmentBackup"]?.stringValue)
        XCTAssertEqual(object["identifier"]?.stringValue, "F-WORK")
    }

    // MARK: - Deleting a folder through the engine

    /// The order of what a folder delete did: notes trashed and engine calls.
    private final class FolderLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _entries: [String] = []
        private var _engineArguments: [[String]] = []
        var entries: [String] { lock.withLock { _entries } }
        var engineArguments: [[String]] { lock.withLock { _engineArguments } }
        func add(_ entry: String) { lock.withLock { _entries.append(entry) } }
        func engine(_ args: [String]) { lock.withLock { _engineArguments.append(args) } }
    }

    /// A folder Old with notes One and Two, and a folder Old/Inner. A note in `failingTrash` can't be trashed.
    private final class FolderRunner: NotesScriptRunning, @unchecked Sendable {
        let log: FolderLog
        let failingTrash: Set<String>
        init(log: FolderLog, failingTrash: Set<String> = []) {
            self.log = log
            self.failingTrash = failingTrash
        }

        func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
            var first: String?
            if case .string(let id)? = subroutine.parameters.first { first = id }
            switch subroutine.name {
            case "listFolders":
                return [
                    "x-coredata://ABC/ICFolder/p20", "Old", "", "iCloud", "2",
                    "x-coredata://ABC/ICFolder/p21", "Inner", "x-coredata://ABC/ICFolder/p20", "iCloud", "0",
                ]
            case "folderToDelete":
                log.add("check")
                return ["x-coredata://ABC/ICFolder/p20", "Old", "2", "1"]
            case "folderNoteTree":
                return ["x-coredata://ABC/ICNote/p31", "One", "0", "x-coredata://ABC/ICNote/p32", "Two", "0"]
            case "getNote":
                let id = first ?? ""
                let title = id.hasSuffix("p31") ? "One" : "Two"
                return [
                    id, title, "x-coredata://ABC/ICFolder/p20", "Old", "2026-11-16T09:30:00", "2026-11-17T10:00:00",
                    "text of \(title)", "<div>\(title)</div>", "false", "false", "0", "iCloud",
                ]
            case "deleteNote":
                let id = first ?? ""
                if failingTrash.contains(id) { throw NotesWriteError.stale }
                log.add("trash \(id)")
                return [id, "x"]
            default:
                return []
            }
        }
    }

    /// An engine that answers rmfolder's help, dry run and apply, and logs each call. The first `unsavedDryRuns` dry
    /// runs are refused as the engine refuses a folder whose notes Notes hasn't saved out of it yet.
    private func folderEngine(
        _ log: FolderLog,
        tombstoneVerified: Bool = true,
        unsavedDryRuns: Int = 0,
        saveRetries: Int = 30
    ) -> NotesFolderEngine {
        var engine = NotesFolderEngine(
            unavailableReason: { nil },
            call: { tool, arguments in
                XCTAssertEqual(tool, "notes_cli")
                let args = arguments["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
                log.engine(args)
                let folder = args.count > 3 ? args[3] : ""
                let receipt: Value
                if args.contains("--help") {
                    receipt = "usage: rmfolder"
                } else if args.contains("--dry-run") {
                    log.add("rmfolder \(folder) dry run")
                    if log.entries.filter({ $0.hasSuffix("dry run") }).count <= unsavedDryRuns {
                        let refusal: Value = [
                            "status": "error", "code": "unsafe_folder",
                            "message": "Refusing to delete a folder with 1 note(s); move or delete them first",
                        ]
                        return EngineResult(
                            content: [],
                            structuredContent: ["exitCode": 1, "succeeded": false, "result": refusal],
                            isError: true,
                            meta: nil
                        )
                    }
                    receipt = ["status": "planned", "revisionBefore": .string("rev-\(folder)")]
                } else {
                    log.add("rmfolder \(folder)")
                    receipt = ["status": "deleted", "tombstoneVerified": .bool(tombstoneVerified)]
                }
                return EngineResult(
                    content: [],
                    structuredContent: ["tool": "notes_cli", "exitCode": 0, "succeeded": true, "result": receipt],
                    isError: false,
                    meta: nil
                )
            }
        )
        engine.saveRetries = saveRetries
        engine.pause = { _ in log.add("pause") }
        return engine
    }

    private struct FakeFolderTree: NotesFolderTreeReading {
        let records: [NotesFolderRecord]
        init(_ records: [NotesFolderRecord]) { self.records = records }
        func folderTree(ofFolder scriptID: String) async throws -> [NotesFolderRecord] { records }
    }

    private func folderRecord(_ id: String, _ title: String, parent: String?, depth: Int) -> NotesFolderRecord {
        NotesFolderRecord(
            identifier: id,
            title: title,
            parentIdentifier: parent,
            accountIdentifier: "ACCOUNT",
            folderType: 0,
            isSmart: false,
            isShared: false,
            isMarkedForDeletion: false,
            depth: depth
        )
    }

    private var oldTree: FakeFolderTree {
        FakeFolderTree([
            folderRecord("F-OLD", "Old", parent: nil, depth: 0),
            folderRecord("F-INNER", "Inner", parent: "F-OLD", depth: 1),
        ])
    }

    func testDeletingAFolderIsRefusedBeforeAnyChangeWithoutTheEngine() async throws {
        let log = FolderLog()
        let runner = FolderRunner(log: log)
        do {
            _ = try await tools(runner: FakeRunner(), folderTree: oldTree)["notes_delete_folder"]!([
                "folder": "Work", "deleteContents": true,
            ])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Nothing was changed"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("iMCP+ Helper"), error.localizedDescription)
        }
        let unanswered = NotesFolderEngine(
            unavailableReason: { nil },
            call: { _, _ in throw EngineError("iMCP isn't connected to iMCP+ Helper yet.") }
        )
        do {
            _ = try await tools(runner: runner, folderEngine: unanswered, folderTree: oldTree)["notes_delete_folder"]!(
                ["folder": "Old", "deleteContents": true]
            )
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Nothing was changed"), error.localizedDescription)
        }
        XCTAssertFalse(log.entries.contains { $0.hasPrefix("trash") || $0.hasPrefix("rmfolder") })
    }

    func testDeletingAFolderTrashesItsNotesThenDeletesItsFoldersDeepestFirst() async throws {
        let log = FolderLog()
        let result = try await tools(
            runner: FolderRunner(log: log),
            folderEngine: folderEngine(log),
            folderTree: oldTree
        )[
            "notes_delete_folder"
        ]!(["folder": "Old", "deleteContents": true])
        XCTAssertEqual(
            log.entries,
            [
                "check", "trash x-coredata://ABC/ICNote/p31", "trash x-coredata://ABC/ICNote/p32",
                "rmfolder F-INNER dry run", "rmfolder F-INNER", "rmfolder F-OLD dry run", "rmfolder F-OLD",
            ]
        )
        let calls = log.engineArguments.filter { !$0.contains("--help") }
        XCTAssertEqual(
            calls[1],
            [
                "rmfolder", "--private", "--json", "F-INNER", "--if-title", "Inner", "--if-account-identifier",
                "ACCOUNT", "--if-parent-identifier", "F-OLD", "--if-revision", "rev-F-INNER",
            ]
        )
        XCTAssertEqual(Array(calls[2].suffix(2)), ["--if-root", "--dry-run"])
        let object = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(object["notesTrashed"]?.arrayValue?.count, 2)
        XCTAssertEqual(
            object["foldersDeleted"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue },
            ["Inner", "Old"]
        )
        XCTAssertEqual(object["notice"]?.stringValue, NotesOrganizeTools.folderRelaunchNotice)
    }

    func testAFolderDeleteStopsAtANoteThatCannotBeTrashed() async throws {
        let log = FolderLog()
        let runner = FolderRunner(log: log, failingTrash: ["x-coredata://ABC/ICNote/p32"])
        do {
            _ = try await tools(runner: runner, folderEngine: folderEngine(log), folderTree: oldTree)[
                "notes_delete_folder"
            ]!(["folder": "Old", "deleteContents": true])
            XCTFail("expected the run to stop")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("Stopped at \"Two\""), message)
            XCTAssertTrue(message.contains("No folder was deleted"), message)
            XCTAssertTrue(message.contains("\"One\""), message)
        }
        XCTAssertEqual(log.entries, ["check", "trash x-coredata://ABC/ICNote/p31"])
    }

    func testAFolderDeleteWaitsForNotesToSaveTheNotesItTrashed() async throws {
        let log = FolderLog()
        let result = try await tools(
            runner: FolderRunner(log: log),
            folderEngine: folderEngine(log, unsavedDryRuns: 2),
            folderTree: oldTree
        )["notes_delete_folder"]!(["folder": "Old", "deleteContents": true])
        XCTAssertEqual(
            log.entries.filter { $0.hasPrefix("rmfolder F-INNER") || $0 == "pause" },
            [
                "rmfolder F-INNER dry run", "pause", "rmfolder F-INNER dry run", "pause", "rmfolder F-INNER dry run",
                "rmfolder F-INNER",
            ]
        )
        XCTAssertEqual(result.objectValue?["foldersDeleted"]?.arrayValue?.count, 2)

        let stuck = FolderLog()
        do {
            _ = try await tools(
                runner: FolderRunner(log: stuck),
                folderEngine: folderEngine(stuck, unsavedDryRuns: 10, saveRetries: 3),
                folderTree: oldTree
            )["notes_delete_folder"]!(["folder": "Old", "deleteContents": true])
            XCTFail("expected the run to stop")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("hasn't yet saved"), message)
            XCTAssertTrue(message.contains("No folder was deleted"), message)
        }
        XCTAssertEqual(stuck.entries.filter { $0 == "pause" }.count, 3)
        XCTAssertFalse(stuck.entries.contains("rmfolder F-INNER"))
    }

    func testAFolderDeleteDoesNotWaitWhenItTrashedNoNotes() async throws {
        let log = FolderLog()
        do {
            _ = try await tools(
                runner: FolderRunner(log: log),
                folderEngine: folderEngine(log, unsavedDryRuns: 1),
                folderTree: oldTree
            )["notes_delete_folder"]!(["folder": "Old", "deleteContents": false])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("note(s)"), error.localizedDescription)
        }
        XCTAssertFalse(log.entries.contains("pause"))
    }

    func testAFolderDeleteWithoutAVerifiedTombstoneFails() async throws {
        let log = FolderLog()
        do {
            _ = try await tools(
                runner: FolderRunner(log: log),
                folderEngine: folderEngine(log, tombstoneVerified: false),
                folderTree: oldTree
            )["notes_delete_folder"]!(["folder": "Old", "deleteContents": true])
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("tombstoneVerified"), error.localizedDescription)
        }
        XCTAssertFalse(log.entries.contains { $0.hasPrefix("rmfolder F-OLD") })
    }

    func testAFolderDeleteRefusesSmartAndSharedFolders() async throws {
        for (smart, shared) in [(true, false), (false, true)] {
            let log = FolderLog()
            var record = folderRecord("F-OLD", "Old", parent: nil, depth: 0)
            record.isSmart = smart
            record.isShared = shared
            do {
                _ = try await tools(
                    runner: FolderRunner(log: log),
                    folderEngine: folderEngine(log),
                    folderTree: FakeFolderTree([record])
                )["notes_delete_folder"]!(["folder": "Old", "deleteContents": true])
                XCTFail("expected a refusal")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Nothing was changed"), error.localizedDescription)
            }
            XCTAssertEqual(log.entries, ["check"])
        }
    }

    func testAnEngineReceiptIsReadFromItsEnvelopeOrItsText() throws {
        let failed = EngineResult(
            content: [],
            structuredContent: [
                "exitCode": 1, "succeeded": false, "result": ["status": "error", "message": "folder is not empty"],
            ],
            isError: true,
            meta: nil
        )
        XCTAssertThrowsError(try NotesOrganizeTools.engineReceipt(failed)) { error in
            XCTAssertEqual(error.localizedDescription, "folder is not empty")
        }
        let text = EngineResult(
            content: [["type": "text", "text": #"{"receipt":{"tombstoneVerified":true}}"#]],
            structuredContent: nil,
            isError: false,
            meta: nil
        )
        let receipt = try NotesOrganizeTools.engineReceipt(text)
        XCTAssertEqual(NotesOrganizeTools.receiptValue("tombstoneVerified", in: .object(receipt)), true)
    }

    // MARK: - Rich notes through notes_edit

    /// Records each notes_edit call and answers like an edit that was verified.
    private final class RichEdits: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[String: Any]] = []
        var calls: [[String: Any]] { lock.withLock { _calls } }

        func rewrite(enabled: Bool, paragraphs: Int = 2) -> NotesRichRewrite {
            NotesRichRewrite(
                isEnabled: { enabled },
                paragraphCount: { _ in paragraphs },
                edit: { [self] arguments in
                    lock.withLock { _calls.append(arguments) }
                    return ["verified": true, "changed": true, "contentHash": "after"]
                }
            )
        }
    }

    func testUpdatingASharedNoteGoesThroughNotesEditWhilePrivateFeaturesAreOn() async throws {
        let runner = FakeRunner(shared: true)
        let edits = RichEdits()
        let hash = NotesContentHash.hash(of: "Plan\nline")
        let result = try await tools(runner: runner, rich: edits.rewrite(enabled: true))["notes_update"]!([
            "id": .string(noteID), "expectedContentHash": .string(hash), "body": "New body", "title": "Plan",
        ])
        XCTAssertEqual(result.objectValue?["route"]?.stringValue, "notes_edit")
        XCTAssertFalse(runner.recorded.contains { $0.name == "updateNote" })
        let arguments = try XCTUnwrap(edits.calls.first)
        XCTAssertEqual(arguments["expectedContentHash"] as? String, hash)
        let parsed = try NotesEdit.parse(arguments)
        XCTAssertEqual(parsed.edits.count, 2)
        let steps = try XCTUnwrap(arguments["edits"] as? [[String: Any]])
        XCTAssertEqual(steps[0]["op"] as? String, "insert_paragraphs")
        let inserted = try XCTUnwrap(steps[0]["paragraphs"] as? [[String: Any]])
        XCTAssertEqual(inserted.map { $0["text"] as? String }, ["Plan", "New body"])
        XCTAssertEqual(inserted.first?["style"] as? String, "title")
        // The two old paragraphs follow the two new ones; their attachments and tables stay.
        XCTAssertEqual(steps[1]["op"] as? String, "delete_range")
        XCTAssertEqual((steps[1]["from"] as? [String: Any])?["index"] as? Int, 2)
        XCTAssertEqual((steps[1]["to"] as? [String: Any])?["index"] as? Int, 3)
        XCTAssertEqual(steps[1]["keep_attachments"] as? Bool, true)
    }

    func testAppendingToASharedNoteAddsParagraphsAtTheEndHeldToTheTextJustRead() async throws {
        let runner = FakeRunner(shared: true)
        let edits = RichEdits()
        _ = try await tools(runner: runner, rich: edits.rewrite(enabled: true))["notes_append"]!([
            "id": .string(noteID), "text": "- [ ] Milk\n- Bread", "format": "markdown",
        ])
        XCTAssertFalse(runner.recorded.contains { $0.name == "appendToNote" })
        let arguments = try XCTUnwrap(edits.calls.first)
        XCTAssertEqual(arguments["expectedContentHash"] as? String, NotesContentHash.hash(of: "Plan\nline"))
        _ = try NotesEdit.parse(arguments)
        let step = try XCTUnwrap((arguments["edits"] as? [[String: Any]])?.first)
        XCTAssertEqual((step["position"] as? [String: Any])?["end"] as? Bool, true)
        let paragraphs = try XCTUnwrap(step["paragraphs"] as? [[String: Any]])
        XCTAssertEqual(paragraphs.map { $0["style"] as? String }, ["checklist", "bulleted"])
        XCTAssertEqual(paragraphs.map { $0["text"] as? String }, ["Milk", "Bread"])
    }

    func testARichNoteIsRefusedWithTheSettingNamedWhilePrivateFeaturesAreOff() async throws {
        let runner = FakeRunner(shared: true)
        let edits = RichEdits()
        do {
            _ = try await tools(runner: runner, rich: edits.rewrite(enabled: false))["notes_update"]!([
                "id": .string(noteID), "expectedContentHash": .string(NotesContentHash.hash(of: "Plan\nline")),
                "body": "New body",
            ])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Private Notes features"), error.localizedDescription)
        }
        XCTAssertTrue(edits.calls.isEmpty)
        XCTAssertFalse(runner.recorded.contains { $0.name == "updateNote" })
    }

    func testAPlainNoteStillUsesScriptingAndAStaleHashIsRefusedOnEitherRoute() async throws {
        let edits = RichEdits()
        let plain = FakeRunner()
        _ = try await tools(runner: plain, rich: edits.rewrite(enabled: true))["notes_update"]!([
            "id": .string(noteID), "expectedContentHash": .string(NotesContentHash.hash(of: "Plan\nline")),
            "body": "New body",
        ])
        XCTAssertTrue(plain.recorded.contains { $0.name == "updateNote" })
        XCTAssertTrue(edits.calls.isEmpty)
        do {
            _ = try await tools(runner: FakeRunner(shared: true), rich: edits.rewrite(enabled: true))["notes_update"]!([
                "id": .string(noteID), "expectedContentHash": "stale", "body": "New body",
            ])
            XCTFail("expected a stale refusal")
        } catch {}
        XCTAssertTrue(edits.calls.isEmpty)
    }

    func testMarkdownBecomesNotesOwnParagraphStyles() {
        let paragraphs = NotesRichRewrite.paragraphs(
            "# Trip\n1. Pack\n- [x] Book\n```\ncode\n```\nSee [site](https://example.com) **now**",
            format: .markdown
        )
        XCTAssertEqual(
            paragraphs.map { $0["style"] as? String },
            ["heading", "numbered", "checklist", "monospaced", nil]
        )
        XCTAssertEqual(paragraphs.last?["text"] as? String, "See site now")
        XCTAssertEqual(paragraphs[2]["checked"] as? Bool, true)
        XCTAssertEqual(NotesRichRewrite.paragraphs("a\nb", format: .plaintext).count, 2)
        // Plain text keeps every mark as typed.
        XCTAssertEqual(
            NotesRichRewrite.paragraphs("**a** [b](https://c.d)", format: .plaintext).first?["text"] as? String,
            "**a** [b](https://c.d)"
        )
    }

    // MARK: Inline Markdown kept as Notes' formatting

    private typealias Mark = NotesRichRewrite.InlineMark

    func testInlineMarkdownGivesTheTextAndWhatEachMarkCovers() {
        let (text, marks) = NotesRichRewrite.inlineMarkdown(
            "See [the site](https://example.org/a_(b)) **now**, *then* __also__ _this_ and ~~not~~ `x*y*`"
        )
        XCTAssertEqual(text, "See the site now, then also this and not x*y*")
        XCTAssertEqual(
            marks,
            [
                Mark(start: 4, length: 8, link: "https://example.org/a_(b)"),
                Mark(start: 13, length: 3, bold: true),
                Mark(start: 18, length: 4, italic: true),
                Mark(start: 23, length: 4, bold: true),
                Mark(start: 28, length: 4, italic: true),
                Mark(start: 37, length: 3, strikethrough: true),
            ]
        )
    }

    func testMarksNestAndPlainAsterisksAndUnderscoresStayText() {
        let nested = NotesRichRewrite.inlineMarkdown("**bold [link](https://a.b) here** and ***both***")
        XCTAssertEqual(nested.text, "bold link here and both")
        XCTAssertEqual(
            nested.marks,
            [
                Mark(start: 5, length: 4, link: "https://a.b"),
                Mark(start: 0, length: 14, bold: true),
                Mark(start: 19, length: 4, bold: true, italic: true),
            ]
        )
        for literal in ["2 * 3 * 4", "snake_case_name", "a ** b", "**open", "~single~", "\\*not\\*", "[no link]"] {
            let parsed = NotesRichRewrite.inlineMarkdown(literal)
            XCTAssertTrue(parsed.marks.isEmpty, literal)
        }
        XCTAssertEqual(NotesRichRewrite.inlineMarkdown("\\*not\\*").text, "*not*")
        XCTAssertEqual(NotesRichRewrite.inlineMarkdown("snake_case_name").text, "snake_case_name")
        // Emoji and other characters outside the basic plane count as two UTF-16 units, as notes_edit counts.
        XCTAssertEqual(NotesRichRewrite.inlineMarkdown("🎉 **x**").marks, [Mark(start: 3, length: 1, bold: true)])
    }

    func testALinkFormatTextWouldRefuseStaysTextWithItsAddress() {
        for (source, shown) in [
            ("[doc](readme.md)", "doc (readme.md)"),
            ("[n](notes://showNote?identifier=X)", "n (notes://showNote?identifier=X)"),
            ("[x](javascript:alert(1))", "x (javascript:alert(1))"),
        ] {
            let parsed = NotesRichRewrite.inlineMarkdown(source)
            XCTAssertEqual(parsed.text, shown, source)
            XCTAssertTrue(parsed.marks.isEmpty, source)
        }
        // An empty label shows the address and links it.
        let bare = NotesRichRewrite.inlineMarkdown("[](https://a.b)")
        XCTAssertEqual(bare.text, "https://a.b")
        XCTAssertEqual(bare.marks, [Mark(start: 0, length: 11, link: "https://a.b")])
        XCTAssertEqual(
            NotesRichRewrite.inlineMarkdown("**a** [b](https://c.d)", linksAsText: true).text,
            "a b (https://c.d)"
        )
    }

    func testEachMarkNamesExactlyItsOwnSpotWhenTheTextRepeats() throws {
        let (text, marks) = NotesRichRewrite.inlineMarkdown("go go **go** and [go](https://a.b) gogo")
        XCTAssertEqual(text, "go go go and go gogo")
        let edits = try XCTUnwrap(NotesRichRewrite.formatEdits(marks, text: text, paragraph: 3))
        XCTAssertEqual(edits.count, 2)
        XCTAssertEqual(edits[0]["find"] as? String, "go")
        XCTAssertEqual(edits[0]["occurrence"] as? Int, 3)
        XCTAssertEqual(edits[0]["bold"] as? Bool, true)
        XCTAssertEqual(edits[1]["occurrence"] as? Int, 4)
        XCTAssertEqual(edits[1]["link"] as? String, "https://a.b")
        XCTAssertEqual((edits[1]["paragraph"] as? [String: Any])?["index"] as? Int, 3)
        // Overlapping matches count, as notes_edit counts them: "aa" in "aaa" is found at 0 and at 1.
        XCTAssertEqual(NotesRichRewrite.occurrence(of: "aa", at: 1, in: "aaa"), 2)
        XCTAssertNil(NotesRichRewrite.occurrence(of: "aa", at: 2, in: "aaa"))
        // A mark over the whole paragraph needs no find, and marks on one stretch go in one edit.
        let whole = NotesRichRewrite.inlineMarkdown("**[all](https://a.b)**")
        let one = try XCTUnwrap(NotesRichRewrite.formatEdits(whole.marks, text: whole.text, paragraph: 0))
        XCTAssertEqual(one.count, 1)
        XCTAssertNil(one[0]["find"])
        XCTAssertEqual(one[0]["bold"] as? Bool, true)
        XCTAssertEqual(one[0]["link"] as? String, "https://a.b")
    }

    func testTheFormatEditsNotesEditGetsResolveToTheMarkedText() throws {
        // What notes_edit resolves each produced edit to is the marked stretch.
        let line = "a b a **b** a [b](https://x.y) b"
        let (text, marks) = NotesRichRewrite.inlineMarkdown(line)
        let edits = try XCTUnwrap(NotesRichRewrite.formatEdits(marks, text: text, paragraph: 0))
        let parsed = try NotesEdit.parse(["id": "x-coredata://S/ICNote/p1", "expectedContentHash": "h", "edits": edits])
        let resolved = try NotesEdit.resolve(parsed.formats, in: [NotesEdit.Paragraph(text: text, key: "k")])
        XCTAssertEqual(resolved.map { [$0.start, $0.length] }, marks.map { [$0.start, $0.length] })
        XCTAssertEqual(resolved.map(\.format.link), [nil, .set("https://x.y")])
    }

    func testUpdateAndAppendSendTheMarksAsFormatTextAfterTheParagraphs() throws {
        let update = NotesRichRewrite.updateArguments(
            id: noteID,
            expectedHash: "h",
            title: "Plan",
            body: "Intro\n- **Buy** [milk](https://shop.example)",
            format: .markdown,
            linkify: true,
            existing: 2
        )
        let steps = try XCTUnwrap(update["edits"] as? [[String: Any]])
        XCTAssertEqual(
            steps.map { $0["op"] as? String },
            ["insert_paragraphs", "delete_range", "format_text", "format_text"]
        )
        let inserted = try XCTUnwrap(steps[0]["paragraphs"] as? [[String: Any]])
        XCTAssertEqual(inserted.map { $0["text"] as? String }, ["Plan", "Intro", "Buy milk"])
        // The title is paragraph 0, so the list item is paragraph 2.
        XCTAssertEqual(steps[2]["find"] as? String, "Buy")
        XCTAssertEqual((steps[2]["paragraph"] as? [String: Any])?["index"] as? Int, 2)
        XCTAssertEqual(steps[3]["link"] as? String, "https://shop.example")
        _ = try NotesEdit.parse(update)

        let append = NotesRichRewrite.appendArguments(
            id: noteID,
            expectedHash: "h",
            text: "One\n~~Two~~",
            format: .markdown,
            linkify: true,
            existing: 5
        )
        let added = try XCTUnwrap(append["edits"] as? [[String: Any]])
        XCTAssertEqual(added.count, 2)
        XCTAssertEqual((added[1]["paragraph"] as? [String: Any])?["index"] as? Int, 6)
        XCTAssertEqual(added[1]["strikethrough"] as? Bool, true)
        XCTAssertNil(added[1]["find"])
        _ = try NotesEdit.parse(append)
        // Without the note's paragraph count, the marks can't be placed: links stay readable as text.
        let unplaced = NotesRichRewrite.appendArguments(
            id: noteID,
            expectedHash: "h",
            text: "**a** [b](https://c.d)",
            format: .markdown,
            linkify: true
        )
        let only = try XCTUnwrap((unplaced["edits"] as? [[String: Any]])?.first?["paragraphs"] as? [[String: Any]])
        XCTAssertEqual(only.first?["text"] as? String, "a b (https://c.d)")
        XCTAssertEqual((unplaced["edits"] as? [Any])?.count, 1)
    }

    func testMarksPastTheEditLimitLeaveTheirParagraphsAsPlainText() throws {
        let body = (0 ..< 250).map { "**p\($0)** [l](https://a.b/\($0))" }.joined(separator: "\n")
        let update = NotesRichRewrite.updateArguments(
            id: noteID,
            expectedHash: "h",
            title: "T",
            body: body,
            format: .markdown,
            linkify: true,
            existing: 1
        )
        let parsed = try NotesEdit.parse(update)
        XCTAssertLessThanOrEqual((update["edits"] as? [Any])?.count ?? 0, NotesEdit.maxEdits)
        let texts = (update["edits"] as? [[String: Any]] ?? []).compactMap { $0["paragraphs"] as? [[String: Any]] }
            .flatMap { $0 }.map { $0["text"] as? String ?? "" }
        XCTAssertEqual(texts.count, 251)
        XCTAssertEqual(texts[1], "p0 l")
        XCTAssertEqual(texts[250], "p249 l (https://a.b/249)")
        XCTAssertEqual(parsed.formats.count, NotesEdit.maxEdits - 4)
    }

    func testAppendingMarkdownToARichNoteAsksWhereTheNewParagraphsStart() async throws {
        let runner = FakeRunner(shared: true)
        let edits = RichEdits()
        _ = try await tools(runner: runner, rich: edits.rewrite(enabled: true, paragraphs: 4))["notes_append"]!([
            "id": .string(noteID), "text": "See [it](https://example.org)", "format": "markdown",
        ])
        let steps = try XCTUnwrap(edits.calls.first?["edits"] as? [[String: Any]])
        XCTAssertEqual(steps.last?["op"] as? String, "format_text")
        XCTAssertEqual((steps.last?["paragraph"] as? [String: Any])?["index"] as? Int, 4)
        XCTAssertEqual(steps.last?["link"] as? String, "https://example.org")
    }

    func testTheVerifierMatchesByContentWhenAMoveToAnotherAccountMakesNewRows() {
        let before = [row("a"), row("b")]
        let renumbered = before.enumerated().map { index, row -> NotesAttachmentRow in
            var copy = row
            copy.id = "x\(index)"
            return copy
        }
        let moved = NotesAttachmentState(exists: true, inRecentlyDeleted: false, rows: renumbered)
        XCTAssertTrue(NotesAttachmentGuard.problems(before: before, after: moved).isEmpty)
        var renamed = row("x1")
        renamed.name = "other.png"
        let lost = NotesAttachmentState(exists: true, inRecentlyDeleted: false, rows: [renamed])
        XCTAssertEqual(NotesAttachmentGuard.problems(before: before, after: lost).count, 2)
        // A row that was marked before the change is not blamed on it.
        let already = NotesAttachmentState(exists: true, inRecentlyDeleted: false, rows: [row("a", marked: true)])
        XCTAssertTrue(NotesAttachmentGuard.problems(before: [row("a", marked: true)], after: already).isEmpty)
    }

    func testInlineAttachmentsDoNotStopARestore() async throws {
        var tag = row("t")
        tag.type = "com.apple.notes.inlinetextattachment.hashtag"
        let (guarded, _, _) = attachmentGuard([state(trash: true, [tag])])
        let runner = FakeRunner(folder: "Recently Deleted")
        _ = try await tools(runner: runner, attachmentGuard: guarded)["notes_move"]!([
            "id": .string(noteID), "folder": "Work",
        ])
        XCTAssertTrue(runner.recorded.contains { $0.name == "moveNote" })
    }

    func testTheDatabaseReaderFindsTheRowsFolderAndMarks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("noteStore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("NoteStore.sqlite")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &connection), SQLITE_OK)
        let script = """
            CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER, Z_NAME TEXT);
            INSERT INTO Z_PRIMARYKEY VALUES (5, 'ICAttachment'), (12, 'ICNote'), (15, 'ICFolder');
            CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZFOLDERTYPE INTEGER,
                ZPARENT INTEGER, ZFOLDER INTEGER, ZNOTE INTEGER, ZMEDIA INTEGER, ZIDENTIFIER TEXT, ZTYPEUTI TEXT,
                ZTITLE TEXT, ZURLSTRING TEXT, ZSUMMARY TEXT, ZFILENAME TEXT, ZMARKEDFORDELETION INTEGER);
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZFOLDERTYPE) VALUES (1, 15, 1);
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZFOLDERTYPE, ZPARENT) VALUES (2, 15, 0, 1);
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZFOLDERTYPE) VALUES (3, 15, 0);
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZFOLDER) VALUES (10, 12, 1), (11, 12, 2), (12, 12, 3), (13, 12, NULL);
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZFILENAME) VALUES (20, 11, 'pic.png');
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZNOTE, ZMEDIA, ZIDENTIFIER, ZTYPEUTI, ZTITLE, ZMARKEDFORDELETION)
                VALUES (30, 5, 10, 20, 'ATT-1', 'public.png', 'pic', 1);
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZNOTE, ZIDENTIFIER, ZTYPEUTI, ZTITLE, ZURLSTRING, ZMARKEDFORDELETION)
                VALUES (31, 5, 10, 'ATT-2', 'public.url', 'Example', 'https://example.com/', 0);
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZNOTE, ZIDENTIFIER, ZTYPEUTI, ZTITLE, ZMARKEDFORDELETION)
                VALUES (32, 5, 13, 'ATT-3', 'public.plain-text', 'draft.txt', 0);
            """
        XCTAssertEqual(sqlite3_exec(connection, script, nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)

        let direct = try NotesAttachmentTable.state(databaseAt: database, notePrimaryKey: 10)
        XCTAssertTrue(direct.exists && direct.inRecentlyDeleted)
        XCTAssertEqual(direct.rows.map(\.id), ["ATT-1", "ATT-2"])
        XCTAssertEqual(direct.rows[0].mediaFiles, ["pic.png"])
        XCTAssertEqual(direct.rows.map(\.markedForDeletion), [true, false])
        XCTAssertEqual(direct.rows[1].url, "https://example.com/")
        // A note in a folder that sits inside Recently Deleted is in Recently Deleted too.
        XCTAssertTrue(try NotesAttachmentTable.state(databaseAt: database, notePrimaryKey: 11).inRecentlyDeleted)
        let ordinary = try NotesAttachmentTable.state(databaseAt: database, notePrimaryKey: 12)
        XCTAssertTrue(ordinary.exists && !ordinary.inRecentlyDeleted && ordinary.rows.isEmpty)
        // A note with ZFOLDER IS NULL (such as an abandoned draft) still exists and is not trashed.
        let folderless = try NotesAttachmentTable.state(databaseAt: database, notePrimaryKey: 13)
        XCTAssertTrue(folderless.exists && !folderless.inRecentlyDeleted)
        XCTAssertEqual(folderless.rows.map(\.id), ["ATT-3"])
        XCTAssertFalse(try NotesAttachmentTable.state(databaseAt: database, notePrimaryKey: 99).exists)
    }
}
