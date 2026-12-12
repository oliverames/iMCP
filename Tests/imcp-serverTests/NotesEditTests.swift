import Foundation
import MCP
import TopoText
import XCTest

final class NotesEditTests: XCTestCase {
    private let id = "x-coredata://6B2B2A52-1111-2222-3333-444455556666/ICNote/p123"
    private let identifier = "6B2B2A52-1111-2222-3333-444455556666"

    private func suite() -> UserDefaults {
        TestDefaults.suite(named: "NotesEditTests.\(UUID().uuidString)")!
    }

    private func parse(_ edits: [[String: Any]], extra: [String: Any] = [:]) throws -> NotesEdit.Parsed {
        var args: [String: Any] = ["id": id, "expectedContentHash": "abc", "edits": edits]
        for (key, value) in extra { args[key] = value }
        return try NotesEdit.parse(args)
    }

    private func code(_ edits: [[String: Any]], extra: [String: Any] = [:]) -> String? {
        do {
            _ = try parse(edits, extra: extra)
            return nil
        } catch { return (error as? NotesPrivate.Failure)?.code }
    }

    private func edit(_ op: String, _ fields: [String: Any]) throws -> NoteEdit {
        try XCTUnwrap(try parse([fields.merging(["op": op]) { $1 }]).edits.first)
    }

    // MARK: Arguments

    func testEveryOpBecomesTheTopoTextEditItNames() throws {
        let match = try NoteEdit.TextMatch("Tuesday", in: .containing("Trip"), occurrence: 2)
        XCTAssertEqual(
            try edit(
                "replace_text",
                ["find": "Tuesday", "in_paragraph": ["containing": "Trip"], "occurrence": 2, "with": "Wednesday"]
            ),
            .replaceText(.match(match), with: "Wednesday")
        )
        XCTAssertEqual(
            try edit("replace_text", ["range": [3, 5], "with": ""]),
            .replaceText(.range(3 ..< 5), with: "")
        )
        XCTAssertEqual(
            try edit("delete_text", ["find": "x"]),
            .deleteText(.match(try NoteEdit.TextMatch("x")))
        )
        XCTAssertEqual(try edit("delete_text", ["range": [0, 0]]), .deleteText(.range(0 ..< 0)))
        XCTAssertEqual(
            try edit("insert_text", ["text": "!", "before": ["find": "bags"]]),
            .insertText("!", at: .before(try NoteEdit.TextMatch("bags")))
        )
        XCTAssertEqual(
            try edit("insert_text", ["text": "!", "after": ["find": "bags", "occurrence": 1]]),
            .insertText("!", at: .after(try NoteEdit.TextMatch("bags", occurrence: 1)))
        )
        XCTAssertEqual(
            try edit("insert_text", ["text": "!", "start_of_paragraph": ["index": 0]]),
            .insertText("!", at: .startOfParagraph(.index(0)))
        )
        XCTAssertEqual(
            try edit("insert_text", ["text": "!", "end_of_paragraph": ["containing": "Pack"]]),
            .insertText("!", at: .endOfParagraph(.containing("Pack")))
        )
        XCTAssertEqual(try edit("insert_text", ["text": "!", "offset": 7]), .insertText("!", at: .offset(7)))
        XCTAssertEqual(
            try edit("replace_paragraph", ["paragraph": ["index": 2], "with": "Pack light"]),
            .replaceText(.paragraphText(.index(2)), with: "Pack light")
        )
        XCTAssertEqual(
            try edit("delete_paragraph", ["paragraph": ["containing": "a"], "through": ["index": 4]]),
            .deleteParagraphs(.containing("a"), through: .index(4))
        )
        XCTAssertEqual(
            try edit("delete_paragraph", ["paragraph": ["index": 1]]),
            .deleteParagraphs(.index(1), through: nil)
        )
        XCTAssertEqual(
            try edit(
                "insert_paragraphs",
                [
                    "paragraphs": [["text": "A"], ["text": "B", "style": "checklist", "checked": true]],
                    "position": ["after": ["containing": "Trip"]],
                ]
            ),
            .insertParagraphs(
                [.init("A"), .init("B", style: .checklist, isChecked: true)],
                at: .after(.containing("Trip"))
            )
        )
        XCTAssertEqual(
            try edit(
                "insert_paragraphs",
                ["paragraphs": [["text": "A", "style": "bulleted"]], "position": ["end": true]]
            ),
            .insertParagraphs([.init("A", style: .bulleted)], at: .end)
        )
        XCTAssertEqual(
            try edit("set_checked", ["paragraph": ["containing": "Pack"], "checked": false]),
            .setChecked(false, at: .containing("Pack"))
        )
    }

    func testTheCallNeedsAHashAndBetweenOneAndTwoHundredEdits() throws {
        let one: [String: Any] = ["op": "delete_paragraph", "paragraph": ["index": 0]]
        do {
            _ = try NotesEdit.parse(["id": id, "edits": [one]])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "missing_expectedContentHash")
        }
        XCTAssertEqual(code([]), "invalid_edits")
        XCTAssertEqual(code(Array(repeating: one, count: 201)), "invalid_edits")
        XCTAssertEqual(try parse(Array(repeating: one, count: 200)).edits.count, 200)
        XCTAssertEqual(try parse([one], extra: ["dryRun": true]).dryRun, true)
        XCTAssertEqual(try parse([one]).dryRun, false)
        XCTAssertEqual(code([one], extra: ["dryRun": "yes"]), "invalid_dryRun")
        XCTAssertEqual(code([one], extra: ["extra": 1]), "unknown_property")
    }

    func testEachOpTakesOnlyItsOwnProperties() {
        XCTAssertEqual(code([["op": "replace_text", "find": "a", "with": "b", "text": "c"]]), "unknown_property")
        XCTAssertEqual(
            code([["op": "set_checked", "paragraph": ["index": 0], "checked": true, "with": "x"]]),
            "unknown_property"
        )
        XCTAssertEqual(code([["op": "nope"]]), "invalid_op")
        XCTAssertEqual(code([["paragraph": ["index": 0]]]), "invalid_op")
    }

    func testArgumentsTopoTextWouldTrapOnOrAcceptSilentlyAreRefusedFirst() {
        // An empty find and an occurrence below 1 throw in TextMatch; a reversed range traps in Range.
        XCTAssertEqual(code([["op": "delete_text", "find": ""]]), "invalid_find")
        XCTAssertEqual(code([["op": "delete_text", "find": "a", "occurrence": 0]]), "invalid_occurrence")
        XCTAssertEqual(code([["op": "delete_text", "range": [5, 2]]]), "invalid_range")
        XCTAssertEqual(code([["op": "delete_text", "range": [-1, 2]]]), "invalid_range")
        XCTAssertEqual(code([["op": "delete_text", "range": [0, 1, 2]]]), "invalid_range")
        XCTAssertEqual(code([["op": "delete_text", "range": [0, 1], "find": "a"]]), "invalid_arguments")
        XCTAssertEqual(code([["op": "delete_text"]]), "missing_find")
        XCTAssertEqual(code([["op": "insert_text", "text": "x"]]), "invalid_arguments")
        XCTAssertEqual(
            code([["op": "insert_text", "text": "x", "offset": 1, "after": ["find": "a"]]]),
            "invalid_arguments"
        )
        XCTAssertEqual(code([["op": "insert_text", "text": "", "offset": 1]]), "invalid_text")
        XCTAssertEqual(code([["op": "delete_paragraph", "paragraph": ["index": -1]]]), "invalid_index")
        XCTAssertEqual(
            code([["op": "delete_paragraph", "paragraph": ["index": 1, "containing": "a"]]]),
            "invalid_paragraph"
        )
        XCTAssertEqual(code([["op": "delete_paragraph", "paragraph": ["containing": ""]]]), "invalid_containing")
        XCTAssertEqual(code([["op": "set_checked", "paragraph": ["index": 0]]]), "missing_checked")
        XCTAssertEqual(
            code([["op": "insert_paragraphs", "paragraphs": [["text": "a"]], "position": [:]]]),
            "invalid_position"
        )
        XCTAssertEqual(
            code([
                ["op": "insert_paragraphs", "paragraphs": [["text": "a", "checked": true]], "position": ["end": true]]
            ]),
            "invalid_arguments"
        )
        XCTAssertEqual(
            code([
                [
                    "op": "insert_paragraphs", "paragraphs": [["text": "a", "style": "fancy"]],
                    "position": ["end": true],
                ]
            ]),
            "invalid_style"
        )
    }

    func testAnErrorNamesTheEditThatCausedIt() {
        let good: [String: Any] = ["op": "delete_paragraph", "paragraph": ["index": 0]]
        do {
            _ = try parse([good, ["op": "delete_text", "find": ""]])
            XCTFail("expected a refusal")
        } catch let error as NotesPrivate.Failure {
            XCTAssertTrue(error.message.hasPrefix("Edit 1:"), error.message)
        } catch { XCTFail("\(error)") }
    }

    func testTheCallCarriesAtMostTheLengthOfANote() {
        let big = String(repeating: "x", count: 120_000)
        XCTAssertNil(code([["op": "replace_paragraph", "paragraph": ["index": 0], "with": big]]))
        XCTAssertEqual(
            code([
                ["op": "replace_paragraph", "paragraph": ["index": 0], "with": big],
                ["op": "replace_paragraph", "paragraph": ["index": 1], "with": big],
            ]),
            "invalid_edits"
        )
    }

    func testWritingIsAnEditUnlessItIsADryRun() {
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_edit", arguments: [:]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_edit", arguments: ["dryRun": false]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_edit", arguments: ["dryRun": true]))
        XCTAssertFalse(NotesPrivate.isWrite(tool: "notes_edit", arguments: ["dry_run": NSNumber(value: true)]))
        // Anything that is not the boolean true is a write, as validation would refuse it anyway.
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_edit", arguments: ["dryRun": 1]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_edit", arguments: ["dryRun": "true"]))
    }

    // MARK: The engine's operations, folder guard and revision token

    private func operations(_ ops: [[String: Any]], extra: [String: Any] = [:]) throws -> NotesEdit.Parsed {
        var args: [String: Any] = ["id": id, "expectedContentHash": "abc", "operations": ops]
        for (key, value) in extra { args[key] = value }
        return try NotesEdit.parse(args)
    }

    private func operationCode(_ ops: [[String: Any]], extra: [String: Any] = [:]) -> String? {
        do {
            _ = try operations(ops, extra: extra)
            return nil
        } catch { return (error as? NotesPrivate.Failure)?.code }
    }

    private func engineReplace(_ fields: [String: Any]) -> [String: Any] {
        ["selector": fields].merging(["replacement": ["text": "Pack light"]]) { $1 }
    }

    func testEngineTextReplacementBecomesReplaceTextOrParagraph() throws {
        let substring = engineReplace(["kind": "text", "text": "Pack"])
        XCTAssertEqual(
            try operations([substring]).edits,
            [.replaceText(.match(try NoteEdit.TextMatch("Pack")), with: "Pack light")]
        )
        let equals = engineReplace(["kind": "text", "text": "Pack", "match": "equals"])
        XCTAssertEqual(
            try operations([equals]).edits,
            [.replaceText(.paragraphText(.containing("Pack")), with: "Pack light")]
        )
        // Plain runs join into the replacement text; an occurrence passes through.
        let runs: [String: Any] = [
            "selector": ["kind": "text", "text": "Pack", "occurrence": 1],
            "replacement": ["runs": [["text": "Pack "], ["text": "light"]]],
        ]
        XCTAssertEqual(
            try operations([runs]).edits,
            [.replaceText(.match(try NoteEdit.TextMatch("Pack", occurrence: 1)), with: "Pack light")]
        )
        // The default op is replace, and an operation id changes nothing.
        let bare: [String: Any] = [
            "id": "first", "selector": ["kind": "text", "text": "Pack"], "replacement": ["text": "Pack light"],
        ]
        XCTAssertEqual(try operations([bare]).edits.count, 1)
    }

    func testEngineInsertAfterAndBlockReplacementBecomeInsertAndDelete() throws {
        let insert: [String: Any] = [
            "op": "insert_after",
            "selector": ["kind": "text", "text": "Trip", "match": "equals"],
            "replacement": [
                "blocks": [
                    ["type": "body", "text": "Book"],
                    ["type": "checklist", "items": [["text": "Pack", "checked": true]]],
                ]
            ],
        ]
        XCTAssertEqual(
            try operations([insert]).edits,
            [
                .insertParagraphs(
                    [.init("Book"), .init("Pack", style: .checklist, isChecked: true)],
                    at: .after(.containing("Trip"))
                )
            ]
        )
        let replaceBlocks: [String: Any] = [
            "selector": ["kind": "text", "text": "Pack", "match": "equals"],
            "replacement": ["blocks": [["type": "heading", "text": "Head"]]],
        ]
        XCTAssertEqual(
            try operations([replaceBlocks]).edits,
            [
                .insertParagraphs([.init("Head", style: .body)], at: .after(.containing("Pack"))),
                .deleteParagraphs(.containing("Pack"), through: nil),
            ]
        )
        // A heading block keeps its style through the inserted paragraph.
        let made = try operations([replaceBlocks])
        XCTAssertNil(made.objectEdit)
    }

    func testEngineAttachmentSelectorWithEmptyBlocksDeletesTheAttachment() throws {
        let op: [String: Any] = [
            "selector": ["kind": "attachment", "identifier": "11111111-2222-3333-4444-555555555555"],
            "replacement": ["blocks": [Any]()],
        ]
        XCTAssertEqual(
            try operations([op]).objectEdit,
            .deleteAttachment("11111111-2222-3333-4444-555555555555")
        )
    }

    func testEngineFormsNotesEditCannotDoAreRefusedNotDropped() {
        func textOp(_ selector: [String: Any], _ replacement: [String: Any]) -> [String: Any] {
            ["selector": selector, "replacement": replacement]
        }
        let textSelector: [String: Any] = ["kind": "text", "text": "Pack"]
        XCTAssertEqual(
            operationCode([
                [
                    "op": "trim_line_breaks_before", "selector": textSelector,
                    "expectedLineBreaksBefore": 2, "lineBreaksBefore": 1,
                ]
            ]),
            "unsupported_operation"
        )
        XCTAssertEqual(
            operationCode([textOp(textSelector, ["text": "x"]).merging(["expectedCount": 2]) { $1 }]),
            "unsupported_operation"
        )
        XCTAssertEqual(
            operationCode([
                textOp(["kind": "styled", "style": "heading"], ["blocks": [["type": "body", "text": "x"]]])
            ]),
            "unsupported_selector"
        )
        XCTAssertEqual(
            operationCode([textOp(["kind": "blank", "style": "heading"], ["blocks": [Any]()])]),
            "unsupported_selector"
        )
        XCTAssertEqual(
            operationCode([textOp(textSelector, ["runs": [["text": "x", "bold": true]]])]),
            "unsupported_runs"
        )
        XCTAssertEqual(
            operationCode([textOp(textSelector, ["blocks": [["type": "body", "text": "x"]]])]),
            "unsupported_replacement"
        )
        XCTAssertEqual(
            operationCode([
                textOp(
                    ["kind": "attachment", "identifier": "A1", "expectedUti": "public.jpeg"],
                    ["blocks": [Any]()]
                )
            ]),
            "unsupported_selector"
        )
        XCTAssertEqual(
            operationCode([
                textOp(
                    ["kind": "attachment", "identifier": "A1"],
                    ["blocks": [["type": "body", "text": "x"]]]
                )
            ]),
            "unsupported_replacement"
        )
        XCTAssertEqual(
            operationCode([
                [
                    "op": "insert_after", "selector": ["kind": "text", "text": "Trip", "match": "equals"],
                    "replacement": ["blocks": [["type": "quote", "text": "x"]]],
                ]
            ]),
            "unsupported_block"
        )
        XCTAssertEqual(
            code(
                [["op": "delete_paragraph", "paragraph": ["index": 0]]],
                extra: ["operations": [textOp(textSelector, ["text": "x"])]]
            ),
            "invalid_edits"
        )
    }

    func testEngineAliasesFolderGuardHashAndTokenParse() throws {
        let one: [String: Any] = ["op": "delete_paragraph", "paragraph": ["index": 0]]
        let uuid = "6B2B2A52-1111-2222-3333-444455556666"
        XCTAssertEqual(try NotesEdit.parse(["note_uuid": uuid, "expectedContentHash": "h", "edits": [one]]).id, uuid)
        XCTAssertEqual(
            try NotesEdit.parse(["id": id, "dryRun": true, "folder_identifier": "F1", "edits": [one]]).folderIdentifier,
            "F1"
        )
        XCTAssertNil(try NotesEdit.parse(["id": id, "dryRun": true, "edits": [one]]).expectedHash)
        XCTAssertEqual(
            code([one], extra: ["folderIdentifier": "F1", "folder_identifier": "F2"]),
            "invalid_arguments"
        )
        let token = NotesEdit.encodeEditRevision(NotesEdit.EditRevision(note: id, folder: "F1", hash: "abc"))
        XCTAssertEqual(
            try NotesEdit.decodeEditRevision(token),
            NotesEdit.EditRevision(note: id, folder: "F1", hash: "abc")
        )
        XCTAssertThrowsError(try NotesEdit.decodeEditRevision("not a token")) { error in
            XCTAssertTrue(error is NotesEdit.EditRevisionError)
        }
        let applied = try NotesEdit.parse(["id": id, "revision_before": token, "edits": [one]])
        XCTAssertEqual(applied.expectedHash, "abc")
        XCTAssertEqual(applied.revision?.folder, "F1")
        XCTAssertEqual(code([one], extra: ["dryRun": true, "revisionBefore": token]), "invalid_arguments")
        XCTAssertEqual(
            code([one], extra: ["revisionBefore": token, "expectedContentHash": "other"]),
            "invalid_arguments"
        )
        XCTAssertEqual(code([one], extra: ["revisionBefore": "garbage"]), "invalid_revisionBefore")
        // Conflicting spellings of the same switch refuse instead of silently
        // picking one: a preview flag must never lose to a write flag beside it.
        XCTAssertEqual(code([one], extra: ["dryRun": true, "dry_run": false]), "invalid_arguments")
        XCTAssertEqual(code([one], extra: ["dryRun": false, "dry_run": true]), "invalid_arguments")
        let otherToken = NotesEdit.encodeEditRevision(NotesEdit.EditRevision(note: id, folder: "F1", hash: "xyz"))
        XCTAssertEqual(
            code([one], extra: ["revisionBefore": token, "revision_before": otherToken]),
            "invalid_arguments"
        )
        XCTAssertEqual(
            code([one], extra: ["note_uuid": "6B2B2A52-9999-8888-7777-666655554444"]),
            "invalid_arguments"
        )
        // Agreeing repeats are one value, not a conflict.
        XCTAssertNoThrow(try NotesEdit.parse(["id": id, "dryRun": true, "dry_run": true, "edits": [one]]))
    }

    func testFormatTextHighlightParsesAColorNameOrItsRemoval() throws {
        let coloured = try parse([
            ["op": "format_text", "paragraph": ["index": 0], "highlight": "Mint"]
        ])
        XCTAssertEqual(coloured.formats.first?.highlight, .set(4))
        let cleared = try parse([
            ["op": "format_text", "paragraph": ["index": 0], "highlight": NSNull()]
        ])
        XCTAssertEqual(cleared.formats.first?.highlight, .clear)
        XCTAssertEqual(
            code([["op": "format_text", "paragraph": ["index": 0], "highlight": "Green"]]),
            "invalid_highlight"
        )
    }

    func testDeleteRowByNumberOrByKeyAndValue() throws {
        let attachment = "11111111-2222-3333-4444-555555555555"
        XCTAssertEqual(
            try parse([["op": "delete_row", "attachment": attachment, "row": 2]]).objectEdit,
            .deleteRow(table: .attachment(attachment), row: 2, key: nil, value: nil)
        )
        XCTAssertEqual(
            try parse([["op": "delete_row", "table": 0, "key": "Name", "value": ""]]).objectEdit,
            .deleteRow(table: .index(0), row: nil, key: "Name", value: "")
        )
        XCTAssertEqual(
            code([["op": "delete_row", "table": 0, "row": 1, "key": "Name"]]),
            "invalid_arguments"
        )
        XCTAssertEqual(code([["op": "delete_row", "table": 0]]), "missing_key")
    }

    // MARK: The tool

    private func schema(_ tool: Tool) throws -> [String: Any] {
        let data = try JSONEncoder().encode(tool.inputSchema)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testTheSchemaIsAnObjectWithFlatEditsAndTheEngineSpellings() throws {
        let defaults = suite()
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        let tool = NotesPrivateTools.edit(defaults: defaults)
        let root = try schema(tool)
        XCTAssertEqual(root["type"] as? String, "object")
        // Nothing is required at the schema root: the note may be id, note_uuid or note_id, the
        // edits may be operations, and the hash may come from a revisionBefore instead.
        XCTAssertEqual(Set(root["required"] as? [String] ?? []), [])
        XCTAssertEqual(Set((root["properties"] as? [String: Any] ?? [:]).keys), NotesEdit.allowedProperties)
        let edits = try XCTUnwrap((root["properties"] as? [String: Any])?["edits"] as? [String: Any])
        XCTAssertEqual(edits["minItems"] as? Int, 1)
        XCTAssertEqual(edits["maxItems"] as? Int, 200)
        let item = try XCTUnwrap(edits["items"] as? [String: Any])
        XCTAssertEqual(item["type"] as? String, "object")
        XCTAssertNil(item["oneOf"])
        let properties = try XCTUnwrap(item["properties"] as? [String: Any])
        let op = try XCTUnwrap(properties["op"] as? [String: Any])
        XCTAssertEqual(Set(op["enum"] as? [String] ?? []), Set(NotesEdit.opProperties.keys))
        // Every property that an op takes is in the schema.
        let named = Set(properties.keys)
        for (op, taken) in NotesEdit.opProperties { XCTAssertTrue(taken.isSubset(of: named), op) }
        XCTAssertEqual(tool.annotations.readOnlyHint, false)
    }

    func testWhileChangesAreOffTheToolOffersOnlyADryRun() async throws {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(false, in: defaults)
        let tool = NotesPrivateTools.edit(defaults: defaults)
        XCTAssertEqual(tool.annotations.readOnlyHint, true)
        XCTAssertTrue(tool.description.contains("only a dry run"))
        let edits: Value = [["op": "delete_paragraph", "paragraph": ["index": 0]]]
        do {
            _ = try await tool(["id": .string(id), "expectedContentHash": "a", "edits": edits])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "notes_edit"))
        }
        // A dry run passes the gates and reaches the bridge, which is not in the test target.
        do {
            _ = try await tool(["id": .string(id), "expectedContentHash": "a", "edits": edits, "dryRun": true])
            XCTFail("expected bridge_missing")
        } catch {
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "bridge_missing")
        }
    }

    // MARK: What TopoText refuses

    func testEveryTopoTextRefusalHasACodeAndSaysNothingOfTheNote() throws {
        let note = try XCTUnwrap(TopoText.Note.ID("6B2B2A52-1111-2222-3333-444455556666"))
        let cases: [(NoteEditError, String)] = [
            (.noteLocked(note), "note_locked"),
            (.unreadableContent, "note_not_editable_safely"),
            (.unsupportedDocument(.oneVersion), "note_not_editable_safely"),
            (.paragraphNotFound(.index(9)), "paragraph_not_found"),
            (.paragraphNotFound(.containing("secret")), "paragraph_not_found"),
            (.ambiguousParagraph(.containing("secret"), matches: 2), "ambiguous_paragraph"),
            (.emptyMatchText, "invalid_arguments"),
            (.invalidOccurrence(0), "invalid_arguments"),
            (.textNotFound("secret"), "text_not_found"),
            (.ambiguousText("secret", matches: 3), "ambiguous_text"),
            (.occurrenceNotFound("secret", matches: 1), "occurrence_not_found"),
            (.outOfBounds, "invalid_position"),
            (.splitsCharacter, "invalid_position"),
            (.attachmentInRange(type: "public.jpeg"), "edit_would_delete_attachment"),
            (.tableInRange, "edit_touches_table_or_attachment"),
            (.insideAttachment, "edit_touches_table_or_attachment"),
            (.tableInParagraph, "edit_touches_table_or_attachment"),
            (.untypedAttachmentInParagraph, "edit_touches_table_or_attachment"),
            (.joinsParagraphs, "edit_joins_paragraphs"),
            (.lineFeedInText, "use_insert_paragraphs"),
            (.attachmentCharacterInText, "invalid_arguments"),
            (.notChecklistItem, "not_checklist_item"),
        ]
        for (error, expected) in cases {
            let failure = NotesEdit.failure(error)
            XCTAssertEqual(failure.code, expected, "\(error)")
            XCTAssertFalse(failure.message.contains("secret"), "\(error)")
        }
    }

    func testOtherErrorsPassThroughOrBecomeEditFailed() {
        struct Gzip: Error {}
        XCTAssertEqual((NotesEdit.failure(Gzip()) as? NotesPrivate.Failure)?.code, "edit_failed")
        let stale = NotesPrivate.Failure(code: "stale", message: "x")
        XCTAssertEqual(NotesEdit.failure(stale) as? NotesPrivate.Failure, stale)
        XCTAssertEqual(NotesEdit.failure(NotesWriteError.stale) as? NotesWriteError, .stale)
    }

    // MARK: Planning

    private func paragraph(_ text: String, key: String = "k", style: String = "body", checked: Bool? = nil)
        -> NotesEdit.Paragraph
    {
        NotesEdit.Paragraph(text: text, key: key, style: style, checked: checked)
    }

    private func paragraphs(_ texts: [String]) -> [NotesEdit.Paragraph] { texts.map { paragraph($0) } }

    /// Applies a plan to text and returns the result, as the bridge does, in the plan's order.
    private func apply(_ plan: NotesEdit.Plan, to before: [NotesEdit.Paragraph], from after: [NotesEdit.Paragraph])
        -> String
    {
        var text = Array(before.map(\.text).joined(separator: "\n").utf16)
        let new = Array(after.map(\.text).joined(separator: "\n").utf16)
        for hunk in plan.hunks {
            text.replaceSubrange(
                hunk.location ..< hunk.location + hunk.length,
                with: new[hunk.afterLocation ..< hunk.afterLocation + hunk.afterLength]
            )
        }
        return String(decoding: text, as: UTF16.self)
    }

    private func plan(_ before: [String], _ after: [String]) throws -> NotesEdit.Plan {
        try NotesEdit.plan(before: paragraphs(before), after: paragraphs(after))
    }

    func testAChangeInOneParagraphIsOneRangeInsideIt() throws {
        let plan = try plan(["Trip plan", "Book hotel", "End"], ["Trip plan", "Book hostel", "End"])
        // "Book ho" is shared at the start and "tel" at the end, so only an "s" is inserted.
        XCTAssertEqual(plan.hunks, [.init(location: 17, length: 0, afterLocation: 17, afterLength: 1)])
        XCTAssertEqual(plan.diff.map(\.op), [.replace])
        XCTAssertEqual(plan.diff.first?.paragraph, 1)
    }

    func testNothingChangedMakesNoHunks() throws {
        let plan = try plan(["a", "b"], ["a", "b"])
        XCTAssertEqual(plan.hunks, [])
        XCTAssertEqual(plan.diff, [])
    }

    func testInsertingAndDeletingParagraphsKeepsTheLineFeedsRight() throws {
        let cases: [([String], [String])] = [
            (["a", "b", "c"], ["a", "x", "b", "c"]),
            (["a", "b", "c"], ["x", "a", "b", "c"]),
            (["a", "b", "c"], ["a", "b", "c", "x"]),
            (["a", "b", "c"], ["a", "b", "c", "x", "y"]),
            (["a", "b", "c"], ["a", "c"]),
            (["a", "b", "c"], ["b", "c"]),
            (["a", "b", "c"], ["a", "b"]),
            (["a", "b", "c"], ["a"]),
            (["a", "b", "c"], [""]),
            (["a", "b", "c"], ["a", "", "c"]),
            ([""], ["a"]),
            (["a"], ["a", ""]),
            (["a", ""], ["a"]),
        ]
        for (before, after) in cases {
            let made = try plan(before, after)
            XCTAssertEqual(
                apply(made, to: paragraphs(before), from: paragraphs(after)),
                after.joined(separator: "\n"),
                "\(before) -> \(after)"
            )
        }
    }

    func testSeveralParagraphsDeletedTogetherAreOneHunk() throws {
        let plan = try plan(["a", "b", "c", "d"], ["a", "d"])
        XCTAssertEqual(plan.hunks.count, 1)
        XCTAssertEqual(plan.hunks[0], .init(location: 2, length: 4, afterLocation: 0, afterLength: 0))
        XCTAssertEqual(plan.diff.map(\.op), [.delete, .delete])
    }

    func testAChangeAndAnInsertionNextToEachOtherBothApply() throws {
        let before = ["Title", "one", "two", "End"]
        let after = ["Title", "ONE", "two!", "three", "four", "End"]
        let made = try plan(before, after)
        XCTAssertEqual(apply(made, to: paragraphs(before), from: paragraphs(after)), after.joined(separator: "\n"))
        XCTAssertEqual(Set(made.diff.map(\.op)), [.replace, .insert])
        // From the end of the note to its start.
        XCTAssertEqual(made.hunks.map(\.location), made.hunks.map(\.location).sorted(by: >))
    }

    func testAParagraphThatOnlyChangesStyleIsRestyledAsAWhole() throws {
        let before = [
            paragraph("Title"), paragraph("Pack", key: "s103d0", style: "checklist", checked: false), paragraph("End"),
        ]
        let after = [
            paragraph("Title"), paragraph("Pack", key: "s103d1", style: "checklist", checked: true), paragraph("End"),
        ]
        let made = try NotesEdit.plan(before: before, after: after)
        XCTAssertEqual(made.hunks, [.init(location: 6, length: 4, afterLocation: 6, afterLength: 4)])
        XCTAssertEqual(made.diff.map(\.op), [.restyle])
        XCTAssertEqual(made.diff.first?.checked, true)
    }

    func testRestylingAnEmptyParagraphReplacesItsLineFeed() throws {
        let before = [paragraph("a"), paragraph("", key: "s103d0", style: "checklist", checked: false), paragraph("b")]
        let after = [paragraph("a"), paragraph("", key: "s103d1", style: "checklist", checked: true), paragraph("b")]
        let made = try NotesEdit.plan(before: before, after: after)
        XCTAssertEqual(made.hunks, [.init(location: 2, length: 1, afterLocation: 2, afterLength: 1)])
        // The last paragraph has no character to carry a style, so a difference in its key is not a change.
        let last = try NotesEdit.plan(before: [paragraph("a"), before[1]], after: [paragraph("a"), after[1]])
        XCTAssertTrue(last.hunks.isEmpty)
    }

    func testParagraphsWithAnAttachmentThatAreNotEditedNeverEnterAHunk() throws {
        let card = paragraph("See \u{FFFC} here", key: "card")
        let before = [paragraph("one"), card, paragraph("three")]
        let after = [paragraph("ONE"), card, paragraph("three"), paragraph("four")]
        let made = try NotesEdit.plan(before: before, after: after)
        for hunk in made.hunks {
            let text = Array(before.map(\.text).joined(separator: "\n").utf16)
            XCTAssertFalse(text[hunk.location ..< hunk.location + hunk.length].contains(0xFFFC))
        }
        XCTAssertEqual(made.hunks.count, 2)
    }

    func testTextAroundAnAttachmentChangesWithoutTouchingIt() throws {
        let before = [paragraph("See \u{FFFC} here")]
        let after = [paragraph("Look \u{FFFC} there")]
        let made = try NotesEdit.plan(before: before, after: after)
        XCTAssertEqual(apply(made, to: before, from: after), "Look \u{FFFC} there")
        // One range on each side of it.
        XCTAssertEqual(made.hunks.count, 2)
    }

    func testAnAttachmentThatMovesOrVanishesFromAParagraphIsRefused() {
        XCTAssertThrowsError(
            try NotesEdit.plan(before: [paragraph("a \u{FFFC} b")], after: [paragraph("a  b")])
        )
    }

    func testAHunkThatWouldCoverAnAttachmentIsRefused() {
        let card = paragraph("\u{FFFC}", key: "card")
        func refusal(_ before: [NotesEdit.Paragraph], _ after: [NotesEdit.Paragraph]) -> String? {
            do {
                _ = try NotesEdit.plan(before: before, after: after)
                return nil
            } catch { return (error as? NotesPrivate.Failure)?.code }
        }
        // Deleting the paragraph that holds it, at the end and in the middle.
        XCTAssertEqual(refusal([paragraph("a"), card], [paragraph("a")]), "edit_would_touch_attachment")
        XCTAssertEqual(
            refusal([paragraph("a"), card, paragraph("b")], [paragraph("a"), paragraph("b")]),
            "edit_would_touch_attachment"
        )
        // Restyling the paragraph that holds it.
        XCTAssertEqual(
            refusal([paragraph("x \u{FFFC}", key: "1")], [paragraph("x \u{FFFC}", key: "2")]),
            "edit_would_touch_attachment"
        )
        // New text that carries one.
        XCTAssertEqual(
            refusal([paragraph("a")], [paragraph("a"), paragraph("b \u{FFFC}")]),
            "edit_would_touch_attachment"
        )
    }

    func testTrimmingNeverSplitsASurrogatePair() throws {
        let before = [paragraph("a😀b")], after = [paragraph("a😁b")]
        let made = try NotesEdit.plan(before: before, after: after)
        // Both emoji start with the same lead surrogate; the hunk covers the whole character.
        XCTAssertEqual(made.hunks, [.init(location: 1, length: 2, afterLocation: 1, afterLength: 2)])
        XCTAssertEqual(apply(made, to: before, from: after), "a😁b")
    }

    func testAnyPlanThatIsMadeGivesTheEditedText() throws {
        // A seeded walk over small notes: every pair of notes either plans, and the plan reproduces the edited text,
        // or is refused. No plan may give other text.
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(bound))
        }
        let words = ["", "a", "ab", "abc", "😀", "x y", "é", "same"]
        func note() -> [NotesEdit.Paragraph] {
            (0 ..< (1 + next(6))).map { _ in
                let style = next(3)
                return paragraph(words[next(words.count)] + words[next(words.count)], key: "k\(style)")
            }
        }
        var planned = 0
        for _ in 0 ..< 600 {
            let (before, after) = (note(), note())
            do {
                let made = try NotesEdit.plan(before: before, after: after)
                planned += 1
                XCTAssertEqual(
                    apply(made, to: before, from: after),
                    after.map(\.text).joined(separator: "\n"),
                    "\(before.map(\.text)) -> \(after.map(\.text))"
                )
            } catch let error as NotesPrivate.Failure {
                // Only the restyle of an empty last paragraph can't be written in place.
                XCTAssertEqual(error.code, "edit_mismatch", "\(before.map(\.text)) -> \(after.map(\.text))")
            }
        }
        XCTAssertGreaterThan(planned, 500)
    }

    // MARK: Preview

    func testThePreviewShowsTheParagraphsAsTheEditLeavesThem() throws {
        let before = paragraphs(["Trip", "Pack", "Book"])
        let after = [
            paragraph("Trip"), paragraph("Pack light", style: "checklist", checked: true), paragraph("Book"),
            paragraph(""),
        ]
        let made = try NotesEdit.plan(before: before, after: after)
        let shown = NotesEdit.preview(
            id: id,
            before: before,
            after: after,
            plan: made,
            baseContentHash: "h",
            dryRun: true
        )
        XCTAssertEqual(shown["dryRun"] as? Bool, true)
        XCTAssertEqual(shown["changed"] as? Bool, true)
        XCTAssertEqual(shown["baseContentHash"] as? String, "h")
        XCTAssertEqual(shown["paragraphsBefore"] as? Int, 3)
        // The empty last paragraph after a line feed is not a paragraph of the edit API.
        XCTAssertEqual(shown["paragraphsAfter"] as? Int, 3)
        XCTAssertEqual(shown["resultText"] as? String, "Trip\nPack light\nBook\n")
        let listed = try XCTUnwrap(shown["paragraphs"] as? [[String: Any]])
        XCTAssertEqual(listed.map { $0["index"] as? Int }, [0, 1, 2])
        XCTAssertEqual(listed[1]["checked"] as? Bool, true)
        let diff = try XCTUnwrap(shown["diff"] as? [[String: Any]])
        XCTAssertEqual(diff.first?["op"] as? String, "replace")
        XCTAssertEqual(diff.first?["before"] as? String, "Pack")
        XCTAssertEqual(diff.first?["after"] as? String, "Pack light")
    }

    func testThePreviewCountsWhatSurvivesAndCutsLongText() throws {
        let long = String(repeating: "x", count: 5_000)
        let before = [NotesEdit.Paragraph(text: "a \u{FFFC}", key: "k", links: 2), paragraph("b")]
        let after = [NotesEdit.Paragraph(text: "a \u{FFFC}", key: "k", links: 2), paragraph(long)]
        let made = try NotesEdit.plan(before: before, after: after)
        let shown = NotesEdit.preview(
            id: id,
            before: before,
            after: after,
            plan: made,
            baseContentHash: "h",
            dryRun: false
        )
        XCTAssertEqual(shown["attachmentsKept"] as? Int, 1)
        XCTAssertEqual(shown["linksKept"] as? Int, 2)
        XCTAssertNil(shown["resultText"])
        let listed = try XCTUnwrap(shown["paragraphs"] as? [[String: Any]])
        XCTAssertLessThanOrEqual((listed[1]["text"] as? String)?.count ?? 0, NotesEdit.previewParagraphTextLimit + 1)
        let unchanged = try NotesEdit.plan(before: before, after: before)
        XCTAssertEqual(
            NotesEdit.preview(
                id: id,
                before: before,
                after: before,
                plan: unchanged,
                baseContentHash: "h",
                dryRun: true
            )["changed"] as? Bool,
            false
        )
    }

    // MARK: Running a call

    private struct StubEditor: NotesEditing {
        var result: Result<Data, Error>
        func edit(_ data: Data, noteIdentifier: String, applying edits: [NoteEdit]) async throws -> Data {
            try result.get()
        }
    }

    /// Answers `getNote` with a note that holds `plain`.
    private final class NoteRunner: NotesScriptRunning, @unchecked Sendable {
        var plain = "Plan"
        func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
            ["n", "Plan", "f", "Work", "", "", plain, "", "false", "false", "0", "iCloud"]
        }
    }

    private func entry(_ text: String, key: String = "k") -> [String: Any] {
        ["text": text, "key": key, "style": "body", "checked": NSNull(), "links": 0]
    }

    private final class Calls: @unchecked Sendable {
        var requests: [NotesPrivate.Request] = []
    }

    private func call(
        dryRun: Bool,
        writes: Bool,
        before: [String] = ["Trip", "Pack"],
        after: [String] = ["Trip", "Pack light"],
        editor: Result<Data, Error> = .success(Data([1, 2, 3])),
        hash: String = "Plan",
        apply: [String: Any] = ["verified": true, "changed": true],
        replicas: Any? = nil,
        tailKeys: (before: String, after: String)? = nil,
        extra: [String: Any] = [:]
    ) async -> (calls: Calls, result: [String: Any]?, error: Error?) {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(writes, in: defaults)
        let calls = Calls()
        let bytes = Data("stored".utf8)
        do {
            let result = try await NotesPrivate.run(
                tool: "notes_edit",
                arguments: [
                    "id": id, "expectedContentHash": NotesContentHash.hash(of: hash), "dryRun": dryRun,
                    "edits": [["op": "replace_paragraph", "paragraph": ["index": 1], "with": "Pack light"]],
                ].merging(extra) { _, new in new },
                defaults: defaults,
                bridge: { request in
                    calls.requests.append(request)
                    switch request.action {
                    case "revision": return ["id": "x-coredata://S/ICNote/p9", "revision": "r1"]
                    case "edit_snapshot":
                        var snapshot: [String: Any] = [
                            "id": "x-coredata://S/ICNote/p9", "identifier": self.identifier, "revision": "r1",
                            "dataBase64": bytes.base64EncodedString(), "dataSHA256": "sha",
                            "paragraphs": before.enumerated().map {
                                self.entry($1, key: $0 == before.count - 1 ? tailKeys?.before ?? "k" : "k")
                            },
                        ]
                        if let replicas { snapshot["replicas"] = replicas }
                        return snapshot
                    case "edit_decode":
                        return [
                            "paragraphs": after.enumerated().map {
                                self.entry($1, key: $0 == after.count - 1 ? tailKeys?.after ?? "k" : "k")
                            }
                        ]
                    default: return apply
                    }
                },
                runner: NoteRunner(),
                editor: StubEditor(result: editor)
            )
            return (calls, result, nil)
        } catch { return (calls, nil, error) }
    }

    func testADryRunPlansAndWritesNothingAndNeedsNoWritePermission() async throws {
        let ran = await call(dryRun: true, writes: false)
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_decode"])
        XCTAssertEqual(ran.result?["dryRun"] as? Bool, true)
        XCTAssertEqual(ran.result?["changed"] as? Bool, true)
        XCTAssertEqual(ran.result?["resultText"] as? String, "Trip\nPack light")
        XCTAssertNil(ran.result?["verified"])
    }

    func testAWriteIsRefusedWhileChangesAreOffBeforeAnythingIsRead() async {
        let ran = await call(dryRun: false, writes: false)
        XCTAssertEqual((ran.error as? NotesPrivate.Failure)?.code, "writes_disabled")
        XCTAssertTrue(ran.calls.requests.isEmpty)
    }

    func testAWriteIsPlannedAgainstTheBytesThatWereReadAndHeldToThem() async throws {
        let ran = await call(dryRun: false, writes: true)
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_decode", "edit_apply"])
        let snapshot = ran.calls.requests[1]
        XCTAssertEqual(snapshot.args["expectedRevisions"] as? [String: String], [id: "r1"])
        let apply = ran.calls.requests[3]
        XCTAssertEqual(apply.args["expectedRevisions"] as? [String: String], [id: "r1"])
        XCTAssertEqual(apply.args["baseDataSHA256"] as? String, "sha")
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(apply.args["replicaID"] as? String)))
        XCTAssertEqual(apply.args["dataBase64"] as? String, Data([1, 2, 3]).base64EncodedString())
        XCTAssertEqual(
            apply.args["beforeTextSHA256"] as? String,
            NotesEdit.textHash(["Trip", "Pack"].map { paragraph($0) })
        )
        XCTAssertEqual(
            apply.args["afterTextSHA256"] as? String,
            NotesEdit.textHash(["Trip", "Pack light"].map { paragraph($0) })
        )
        let hunks = try XCTUnwrap(apply.args["hunks"] as? [[String: Int]])
        // TopoText's document gives the new text its attributes, so a paragraph with no link or attachment is replaced whole.
        XCTAssertEqual(hunks, [["location": 5, "length": 4, "afterLocation": 5, "afterLength": 10]])
        XCTAssertEqual(ran.result?["verified"] as? Bool, true)
        XCTAssertEqual(ran.result?["dryRun"] as? Bool, false)
        XCTAssertEqual(ran.result?["contentHash"] as? String, NotesContentHash.hash(of: "Plan"))
    }

    func testADryRunWithoutAHashMintsARevisionBeforeFromTheNote() async throws {
        let ran = await call(
            dryRun: true,
            writes: false,
            extra: ["expectedContentHash": NSNull(), "folder_identifier": "folder-1"]
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["edit_snapshot", "edit_decode"])
        let revision = try NotesEdit.decodeEditRevision(
            try XCTUnwrap(ran.result?["revisionBefore"] as? String)
        )
        XCTAssertEqual(revision.note, "x-coredata://S/ICNote/p9")
        XCTAssertEqual(revision.folder, "folder-1")
        XCTAssertEqual(revision.hash, NotesContentHash.hash(of: "Plan"))
        XCTAssertEqual(ran.result?["baseContentHash"] as? String, revision.hash)
    }

    func testAnApplyWithARevisionBeforeIsHeldToTheNoteFolderAndText() async throws {
        func token(note: String = "x-coredata://S/ICNote/p9", folder: String = "f") -> String {
            NotesEdit.encodeEditRevision(
                NotesEdit.EditRevision(note: note, folder: folder, hash: NotesContentHash.hash(of: "Plan"))
            )
        }
        let ran = await call(
            dryRun: false,
            writes: true,
            extra: ["expectedContentHash": NSNull(), "revisionBefore": token()]
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_decode", "edit_apply"])
        let apply = try XCTUnwrap(ran.calls.requests.last)
        XCTAssertEqual(apply.args["folderIdentifier"] as? String, "f")
        let wrongNote = await call(
            dryRun: false,
            writes: true,
            extra: ["expectedContentHash": NSNull(), "revisionBefore": token(note: "x-coredata://S/ICNote/p999")]
        )
        XCTAssertEqual((wrongNote.error as? NotesPrivate.Failure)?.code, "invalid_revisionBefore")
        let wrongFolder = await call(
            dryRun: false,
            writes: true,
            extra: ["expectedContentHash": NSNull(), "revisionBefore": token(folder: "elsewhere")]
        )
        XCTAssertEqual((wrongFolder.error as? NotesPrivate.Failure)?.code, "stale")
    }

    func testAnEmptyLastParagraphNeverPairsWithAnEmptyParagraphInTheMiddle() throws {
        // Blank paragraphs in the middle that the edited document keys differently, and a tail that shares the key the
        // note's blanks have: the diff may match a blank of the note with the edited tail.
        let before = [
            paragraph("Head"), paragraph("", key: "s"), paragraph("Pack"), paragraph("", key: "s"),
        ]
        let sameText = [
            paragraph("Head"), paragraph("", key: "t"), paragraph("Pack"), paragraph("", key: "s"),
        ]
        let replaced = [
            paragraph("Head"), paragraph("", key: "t"), paragraph("Pack light"), paragraph("", key: "s"),
        ]
        let inserted = [
            paragraph("Head"), paragraph("", key: "t"), paragraph("Pack"), paragraph("Book"), paragraph("", key: "s"),
        ]
        for after in [sameText, replaced, inserted] {
            let made = try NotesEdit.plan(before: before, after: after)
            XCTAssertEqual(
                apply(made, to: before, from: after),
                after.map(\.text).joined(separator: "\n"),
                "\(after.map(\.text))"
            )
            // Nothing is written at the line feed that ends the last real paragraph's tail.
            let end = before.map(\.text).joined(separator: "\n").utf16.count
            XCTAssertTrue(made.hunks.allSatisfy { $0.location + $0.length <= end }, "\(made.hunks)")
        }
        // A differing key on the tail itself is not a change either.
        let tail = [paragraph("Pack"), paragraph("", key: "a")]
        let made = try NotesEdit.plan(before: tail, after: [paragraph("Pack light"), paragraph("", key: "b")])
        XCTAssertEqual(made.diff.map(\.op), [.replace])
    }

    func testAParagraphAddedAtTheEndTakesTheEmptyLastParagraphsPlace() throws {
        // TopoText's edited document has no trailing empty paragraph: the added paragraph ends it. The note's
        // tail has nothing to replace, so the text is inserted where the tail was.
        let before = [paragraph("Head"), paragraph("Last"), paragraph("", key: "tail")]
        let after = [paragraph("Head"), paragraph("Last"), paragraph("New", key: "other")]
        let made = try NotesEdit.plan(before: before, after: after)
        XCTAssertEqual(made.hunks, [NotesEdit.Hunk(location: 10, length: 0, afterLocation: 10, afterLength: 3)])
        XCTAssertEqual(apply(made, to: before, from: after), "Head\nLast\nNew")
        XCTAssertEqual(made.diff.map(\.after), ["New"])
    }

    func testParagraphsOfAnyStyleAddedAtTheEndGoWhereTheEmptyLastParagraphWas() throws {
        let styles: [(name: String, key: String)] = [
            ("body", "s3"), ("bulleted", "s100i0"), ("dashed", "s101i0"), ("numbered", "s102i0"),
            ("checklist", "s103d0"), ("heading", "s1"),
        ]
        let before = [paragraph("Head"), paragraph("Credentials backup:", key: "s3"), paragraph("", key: "tail")]
        for style in styles {
            for count in [1, 4] {
                let added = (0 ..< count).map {
                    paragraph(
                        "Item \($0)",
                        key: style.key,
                        style: style.name,
                        checked: style.name == "checklist" ? false : nil
                    )
                }
                // The edited document may end with the added paragraphs, or keep an empty paragraph after them.
                for tail in [[], [paragraph("", key: "tail")], [paragraph("", key: style.key)]] {
                    let after = [before[0], before[1]] + added + tail
                    let made = try NotesEdit.plan(before: before, after: after)
                    let expected = ([before[0], before[1]] + added + (tail.isEmpty ? [] : [paragraph("")]))
                        .map(\.text).joined(separator: "\n")
                    XCTAssertEqual(
                        apply(made, to: before, from: after),
                        expected,
                        "\(style.name) x\(count), tail \(tail.map(\.key))"
                    )
                    XCTAssertEqual(made.diff.filter { $0.op == .insert }.count, count)
                }
            }
        }
    }

    func testAWriteNextToAnEmptyLastParagraphIsPlannedAndExpectsTheSavedKeyThere() async throws {
        let ran = await call(
            dryRun: false,
            writes: true,
            before: ["Trip", "Pack", ""],
            after: ["Trip", "Pack light", ""],
            tailKeys: (before: "tail-a", after: "tail-b")
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_decode", "edit_apply"])
        let args = try XCTUnwrap(ran.calls.requests.last?.args["after"] as? [[String: String]])
        XCTAssertEqual(args.map { $0["key"] }, ["k", "k", "tail-a"])
        XCTAssertEqual(ran.result?["verified"] as? Bool, true)
    }

    func testTheReplicaIdentityIsCreatedOnceAndKept() {
        let defaults = suite()
        let first = NotesReplicaIdentity.current(in: defaults)
        XCTAssertEqual(NotesReplicaIdentity.current(in: defaults), first)
        XCTAssertEqual(defaults.string(forKey: NotesReplicaIdentity.defaultsKey), first.uuidString)
        // Another install has its own.
        XCTAssertNotEqual(NotesReplicaIdentity.current(in: suite()), first)
    }

    func testAnUnreadableStoredReplicaIdentityIsReplacedAndThenKept() {
        let defaults = suite()
        defaults.set("not a uuid", forKey: NotesReplicaIdentity.defaultsKey)
        let made = NotesReplicaIdentity.current(in: defaults)
        XCTAssertEqual(NotesReplicaIdentity.current(in: defaults), made)
    }

    func testAWriteThatReadsBackWrongSaysSo() async {
        let ran = await call(dryRun: false, writes: true, apply: ["verified": false, "verifyDetail": "no"])
        XCTAssertEqual(ran.result?["verified"] as? Bool, false)
        XCTAssertNotNil(ran.result?["warning"])
    }

    func testAFailedReadBackCarriesTheKeyComponentsOfTheDifferingParagraphs() async throws {
        let side: [String: Any] = [
            "style": 0, "indent": 0, "blockQuote": false, "done": NSNull(),
            "links": [["offset": 0, "length": 4, "url": "notes://x"]],
            "attachments": [["offset": 4, "id": "A1", "uti": "com.apple.notes.inlinetextattachment.note-link"]],
        ]
        let detail: [String: Any] = [
            "message": "These paragraphs did not read back as planned: 1.", "differingTotal": 1,
            "paragraphs": [
                [
                    "paragraph": 1, "textDiffers": false, "expectedKey": "aa", "savedKey": "bb", "expected": side,
                    "saved": side,
                ]
            ],
        ]
        let ran = await call(
            dryRun: false,
            writes: true,
            apply: ["verified": false, "verifyDetail": detail, "differingParagraphs": [1]]
        )
        XCTAssertEqual(ran.result?["verified"] as? Bool, false)
        XCTAssertNotNil(ran.result?["warning"])
        let shaped = try XCTUnwrap(ran.result?["verifyDetail"] as? [String: Any])
        let rows = try XCTUnwrap(shaped["paragraphs"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["paragraph"] as? Int, 1)
        XCTAssertEqual(rows[0]["expectedKey"] as? String, "aa")
        let saved = try XCTUnwrap(rows[0]["saved"] as? [String: Any])
        XCTAssertEqual((saved["links"] as? [[String: Any]])?.first?["url"] as? String, "notes://x")
        XCTAssertEqual((saved["attachments"] as? [[String: Any]])?.first?["id"] as? String, "A1")
    }

    func testAWriteReportsReplicasBeforeAndAfterAndTheUploadState() async throws {
        let sync: [String: Any] = [
            "notePending": true, "attachmentsPending": 2, "everPushed": true, "inICloudAccount": true,
        ]
        let ran = await call(
            dryRun: false,
            writes: true,
            apply: ["verified": true, "replicasAfter": 4, "cloudSync": sync],
            replicas: 3
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.result?["replicasBefore"] as? Int, 3)
        XCTAssertEqual(ran.result?["replicasAfter"] as? Int, 4)
        let shaped = try XCTUnwrap(ran.result?["cloudSync"] as? [String: Any])
        XCTAssertEqual(shaped["notePending"] as? Bool, true)
        XCTAssertEqual(shaped["attachmentsPending"] as? Int, 2)
        XCTAssertEqual(shaped["everPushed"] as? Bool, true)
        XCTAssertEqual(shaped["inICloudAccount"] as? Bool, true)
        XCTAssertEqual(shaped["uploadPending"] as? Bool, true)
    }

    func testWhatTheBridgeCouldNotReadIsUnknownNotAGuess() async throws {
        // No replica count in the snapshot, and the apply answer has none either; the upload fields are "unknown" or missing.
        let partial: [String: Any] = ["notePending": false, "attachmentsPending": "unknown", "everPushed": NSNull()]
        let ran = await call(dryRun: false, writes: true, apply: ["verified": true, "cloudSync": partial])
        XCTAssertEqual(ran.result?["replicasBefore"] as? String, "unknown")
        XCTAssertEqual(ran.result?["replicasAfter"] as? String, "unknown")
        let shaped = try XCTUnwrap(ran.result?["cloudSync"] as? [String: Any])
        XCTAssertEqual(shaped["notePending"] as? Bool, false)
        XCTAssertEqual(shaped["attachmentsPending"] as? String, "unknown")
        XCTAssertEqual(shaped["everPushed"] as? String, "unknown")
        XCTAssertEqual(shaped["inICloudAccount"] as? String, "unknown")
        // One settled flag and an unreadable count do not make "not pending".
        XCTAssertEqual(shaped["uploadPending"] as? String, "unknown")

        let none = await call(dryRun: false, writes: true)
        let empty = try XCTUnwrap(none.result?["cloudSync"] as? [String: Any])
        XCTAssertEqual(Set(empty.values.compactMap { $0 as? String }), ["unknown"])
        XCTAssertEqual(empty.count, 5)
    }

    func testAnUploadIsSettledOnlyWhenTheNoteAndEveryAttachmentAre() {
        let settled = NotesPrivate.cloudSync(from: ["notePending": false, "attachmentsPending": 0])
        XCTAssertEqual(settled["uploadPending"] as? Bool, false)
        let attachment = NotesPrivate.cloudSync(from: ["notePending": false, "attachmentsPending": 1])
        XCTAssertEqual(attachment["uploadPending"] as? Bool, true)
        let unreadNote = NotesPrivate.cloudSync(from: ["attachmentsPending": 3])
        XCTAssertEqual(unreadNote["uploadPending"] as? Bool, true)
        XCTAssertEqual(unreadNote["notePending"] as? String, "unknown")
        // A negative or fractional-looking count, or a number where a flag belongs, is not trusted.
        XCTAssertEqual(NotesPrivate.countOrUnknown(-1) as? String, "unknown")
        XCTAssertEqual(NotesPrivate.cloudSync(from: ["notePending": 1])["notePending"] as? String, "unknown")
    }

    func testADryRunReportsReplicasBeforeOnly() async {
        let ran = await call(dryRun: true, writes: false, replicas: 5)
        XCTAssertEqual(ran.result?["replicasBefore"] as? Int, 5)
        XCTAssertNil(ran.result?["replicasAfter"])
        XCTAssertNil(ran.result?["cloudSync"])
    }

    func testAnEditThatChangesNothingIsNotWritten() async {
        let ran = await call(dryRun: false, writes: true, after: ["Trip", "Pack"])
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_decode"])
        XCTAssertEqual(ran.result?["changed"] as? Bool, false)
        XCTAssertEqual(ran.result?["verified"] as? Bool, true)
    }

    func testAChangedNoteNeverReachesTheEditor() async {
        let ran = await call(dryRun: false, writes: true, hash: "other")
        XCTAssertEqual(ran.error as? NotesWriteError, .stale)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision"])
    }

    func testTopoTextRefusalsBecomeToolErrorsAndNothingIsWritten() async {
        let ran = await call(dryRun: false, writes: true, editor: .failure(NoteEditError.joinsParagraphs))
        XCTAssertEqual((ran.error as? NotesPrivate.Failure)?.code, "edit_joins_paragraphs")
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot"])
    }

    func testAPlanThatWouldTouchAnAttachmentIsRefusedBeforeTheWrite() async {
        let ran = await call(dryRun: false, writes: true, before: ["Trip", "\u{FFFC}"], after: ["Trip"])
        XCTAssertEqual((ran.error as? NotesPrivate.Failure)?.code, "edit_would_touch_attachment")
        XCTAssertFalse(ran.calls.requests.map(\.action).contains("edit_apply"))
    }

    func testTheBridgeAnswersAreChecked() async {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        do {
            _ = try await NotesPrivate.run(
                tool: "notes_edit",
                arguments: [
                    "id": id, "expectedContentHash": NotesContentHash.hash(of: "Plan"), "dryRun": true,
                    "edits": [["op": "delete_paragraph", "paragraph": ["index": 0]]],
                ],
                defaults: defaults,
                bridge: { request in request.action == "revision" ? ["id": "x", "revision": "r"] : [:] },
                runner: NoteRunner(),
                editor: StubEditor(result: .success(Data()))
            )
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "bridge_failed")
        }
    }

    // MARK: Styles and formats beside text edits

    /// A bridge stand-in with paragraphs given as (text, attachment types, style), for calls with formats or native edits.
    private func formatCall(
        edits: [[String: Any]],
        dryRun: Bool = false,
        writes: Bool = true,
        before: [(text: String, types: [String], style: String)] = [
            ("Trip", [], "body"), ("Pack", [], "body"), ("See \u{FFFC} here", ["public.jpeg"], "body"),
            ("Tail", [], "body"),
        ],
        after: [String]? = nil,
        editor: Result<Data, Error> = .failure(NotesPrivate.Failure(code: "unused", message: "unused"))
    ) async -> (calls: Calls, result: [String: Any]?, error: Error?) {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(writes, in: defaults)
        let calls = Calls()
        func row(_ text: String, _ types: [String] = [], _ style: String = "body") -> [String: Any] {
            [
                "text": text, "key": "k:\(text.count)", "fine": "f", "style": style, "checked": NSNull(), "links": 0,
                "uti": types,
            ]
        }
        do {
            let result = try await NotesPrivate.run(
                tool: "notes_edit",
                arguments: [
                    "id": id, "expectedContentHash": NotesContentHash.hash(of: "Plan"), "dryRun": dryRun,
                    "edits": edits,
                ],
                defaults: defaults,
                bridge: { request in
                    calls.requests.append(request)
                    switch request.action {
                    case "revision": return ["id": "x-coredata://S/ICNote/p9", "revision": "r1"]
                    case "edit_snapshot":
                        return [
                            "id": "x-coredata://S/ICNote/p9", "identifier": self.identifier, "revision": "r1",
                            "dataBase64": Data("stored".utf8).base64EncodedString(), "dataSHA256": "sha",
                            "paragraphs": before.map { row($0.text, $0.types, $0.style) },
                        ]
                    case "edit_decode":
                        // The edited paragraphs keep the key of the note's paragraph that has the same text.
                        return [
                            "paragraphs": (after ?? before.map(\.text)).map { text in
                                let match = before.first { $0.text == text }
                                return row(text, match?.types ?? [], match?.style ?? "body")
                            }
                        ]
                    default: return ["verified": true, "changed": true]
                    }
                },
                runner: NoteRunner(),
                editor: StubEditor(result: editor)
            )
            return (calls, result, nil)
        } catch { return (calls, nil, error) }
    }

    func testSetStyleAndFormatTextParseWithTheirAnchorsAndMixWithTextEdits() throws {
        let parsed = try parse([
            ["op": "replace_paragraph", "paragraph": ["index": 1], "with": "x"],
            ["op": "set_style", "paragraph": ["containing": "Trip"], "style": "heading", "clear_bold": true],
            [
                "op": "format_text", "paragraph": ["index": 2], "find": "Pack", "occurrence": 2, "bold": false,
                "underline": true,
            ],
        ])
        XCTAssertEqual(parsed.edits.count, 1)
        XCTAssertEqual(
            parsed.formats,
            [
                NotesEdit.Format(paragraph: .containing("Trip"), style: "heading", clearBold: true),
                NotesEdit.Format(
                    paragraph: .index(2),
                    find: "Pack",
                    occurrence: 2,
                    bold: false,
                    underline: true
                ),
            ]
        )
        for name in NotesEdit.paragraphStyleNames {
            XCTAssertEqual(
                try parse([["op": "set_style", "paragraph": ["index": 0], "style": name]]).formats.first?.style,
                name
            )
        }
        XCTAssertEqual(code([["op": "set_style", "paragraph": ["index": 0], "style": "huge"]]), "invalid_style")
        XCTAssertEqual(code([["op": "set_style", "paragraph": ["index": 0]]]), "invalid_style")
        XCTAssertEqual(code([["op": "set_style", "style": "body"]]), "missing_paragraph")
        XCTAssertEqual(
            code([["op": "set_style", "paragraph": ["index": 0], "style": "body", "with": "x"]]),
            "unknown_property"
        )
    }

    func testFormatTextNeedsAChangeAndOccurrenceGoesWithFind() {
        XCTAssertEqual(code([["op": "format_text", "paragraph": ["index": 0]]]), "invalid_arguments")
        XCTAssertEqual(
            code([["op": "format_text", "paragraph": ["index": 0], "occurrence": 1, "bold": true]]),
            "invalid_arguments"
        )
        XCTAssertEqual(
            code([["op": "format_text", "paragraph": ["index": 0], "bold": "yes"]]),
            "invalid_bold"
        )
        XCTAssertNil(code([["op": "format_text", "paragraph": ["index": 0], "strikethrough": false]]))
    }

    func testInsertParagraphsTakesEveryStyleButTitleAndPlansTheOnesTopoTextLacksNatively() throws {
        let heading = try parse([
            [
                "op": "insert_paragraphs", "position": ["end": true],
                "paragraphs": [["text": "A", "style": "heading"], ["text": "B", "style": "bulleted"]],
            ]
        ])
        XCTAssertEqual(
            heading.paragraphStyles[0],
            [.init(style: "heading", checked: false), .init(style: "bulleted", checked: false)]
        )
        let plain = try parse([
            [
                "op": "insert_paragraphs", "position": ["end": true],
                "paragraphs": [["text": "A", "style": "checklist", "checked": true]],
            ]
        ])
        XCTAssertTrue(plain.paragraphStyles.isEmpty)
        XCTAssertNil(
            code([
                [
                    "op": "insert_paragraphs", "position": ["before": ["index": 0]],
                    "paragraphs": [["text": "A", "style": "title"]],
                ]
            ])
        )
        XCTAssertEqual(
            code([
                [
                    "op": "insert_paragraphs", "position": ["end": true],
                    "paragraphs": [["text": "A", "style": "heading", "checked": true]],
                ]
            ]),
            "invalid_arguments"
        )
    }

    func testTextThatCarriesAnAttachmentMarkIsFlaggedForTheNativePlanner() throws {
        XCTAssertTrue(
            try parse([["op": "replace_paragraph", "paragraph": ["index": 0], "with": "a \u{FFFC} b"]])
                .carriesAttachmentMarks
        )
        XCTAssertFalse(
            try parse([["op": "replace_paragraph", "paragraph": ["index": 0], "with": "a b"]]).carriesAttachmentMarks
        )
    }

    // MARK: The native planner

    private func nativeBefore(_ rows: [(String, [String])]) -> [NotesEdit.Paragraph] {
        rows.enumerated().map { index, row in
            NotesEdit.Paragraph(text: row.0, key: "k\(index)", attachmentTypes: row.1)
        }
    }

    private func nativeEdits(
        _ edits: [NoteEdit],
        on before: [NotesEdit.Paragraph],
        styles: [Int: [NotesEdit.ParagraphSpec]] = [:]
    ) throws -> NativeNotesEdit.Result {
        try NativeNotesEdit.apply(edits, paragraphStyles: styles, to: before)
    }

    private func nativeCode(_ edits: [NoteEdit], on before: [NotesEdit.Paragraph]) -> String? {
        do {
            _ = try nativeEdits(edits, on: before)
            return nil
        } catch { return (error as? NotesPrivate.Failure)?.code }
    }

    func testAnEmojiNextToAnInlineImageInATitleCanBeRemoved() throws {
        // "Henry's Grill": an inline image right after the emoji. TopoText refuses added text in such a paragraph.
        let before = nativeBefore([("🍔\u{FFFC} Henry's Grill", ["public.jpeg"]), ("Menu", [])])
        let after = try nativeEdits(
            [.replaceText(.match(try .init("🍔")), with: ""), .insertText(" Best", at: .endOfParagraph(.index(0)))],
            on: before
        )
        XCTAssertEqual(after.after.map(\.text), ["\u{FFFC} Henry's Grill Best", "Menu"])
        XCTAssertEqual(after.after[0].key, "k0")
        let plan = try NotesEdit.plan(before: before, after: after.after)
        // The ranges are on the two sides of the attachment, never on it.
        let text = Array(before.map(\.text).joined(separator: "\n").utf16)
        for hunk in plan.hunks { XCTAssertFalse(text[hunk.location ..< hunk.location + hunk.length].contains(0xFFFC)) }
        XCTAssertEqual(apply(plan, to: before, from: after.after), after.after.map(\.text).joined(separator: "\n"))
        // The text that goes in takes the attributes of the character it replaces, or the one before it.
        let insertion = try XCTUnwrap(plan.hunks.first { $0.length == 0 })
        XCTAssertEqual(
            NativeNotesEdit.segments(for: insertion, before: before, after: after.after, origins: after.origins),
            [.init(length: 5, source: insertion.location - 1)]
        )
    }

    func testReplacingAParagraphWithAnAttachmentKeepsEachMarkAndRefusesToDropOrAddOne() throws {
        let before = nativeBefore([("See \u{FFFC} and \u{FFFC} here", ["public.jpeg", "public.png"])])
        let ok = try nativeEdits(
            [.replaceText(.paragraphText(.index(0)), with: "Look \u{FFFC} then \u{FFFC} there")],
            on: before
        )
        XCTAssertEqual(ok.after[0].text, "Look \u{FFFC} then \u{FFFC} there")
        let plan = try NotesEdit.plan(before: before, after: ok.after)
        XCTAssertEqual(plan.hunks.count, 3)
        XCTAssertEqual(
            nativeCode([.replaceText(.paragraphText(.index(0)), with: "Look \u{FFFC} there")], on: before),
            "edit_would_delete_attachment"
        )
        XCTAssertEqual(
            nativeCode([.replaceText(.paragraphText(.index(0)), with: "a \u{FFFC} b \u{FFFC} c \u{FFFC}")], on: before),
            "invalid_arguments"
        )
        XCTAssertEqual(
            nativeCode([.deleteText(.range(4 ..< 5))], on: before),
            "edit_would_delete_attachment"
        )
    }

    func testAParagraphThatHoldsAnAttachmentIsNeverDeletedAndATableTakesNoText() throws {
        let before = nativeBefore([
            ("a", []), ("\u{FFFC}", ["public.jpeg"]), ("b", []), ("\u{FFFC}", [NativeNotesEdit.tableType]),
        ])
        XCTAssertEqual(
            nativeCode([.deleteParagraphs(.index(1), through: nil)], on: before),
            "edit_would_delete_attachment"
        )
        XCTAssertEqual(
            nativeCode([.deleteParagraphs(.index(0), through: .index(2))], on: before),
            "edit_would_delete_attachment"
        )
        XCTAssertEqual(
            nativeCode([.insertText("x", at: .endOfParagraph(.index(3)))], on: before),
            "edit_touches_table_or_attachment"
        )
        XCTAssertNil(nativeCode([.insertText("x", at: .endOfParagraph(.index(1)))], on: before))
        XCTAssertNil(nativeCode([.deleteParagraphs(.index(2), through: nil)], on: before))
    }

    func testNativeAnchorsAndPositionsFollowTopoTextsRules() throws {
        let before = nativeBefore([("banana", []), ("band", []), ("", [])])
        XCTAssertEqual(nativeCode([.replaceText(.match(try .init("ban")), with: "x")], on: before), "ambiguous_text")
        XCTAssertEqual(nativeCode([.replaceText(.match(try .init("zzz")), with: "x")], on: before), "text_not_found")
        XCTAssertEqual(
            nativeCode([.replaceText(.match(try .init("ban", occurrence: 5)), with: "x")], on: before),
            "occurrence_not_found"
        )
        XCTAssertEqual(
            nativeCode([.deleteParagraphs(.containing("ban"), through: nil)], on: before),
            "ambiguous_paragraph"
        )
        XCTAssertEqual(nativeCode([.deleteParagraphs(.index(5), through: nil)], on: before), "paragraph_not_found")
        XCTAssertEqual(nativeCode([.insertText("a\nb", at: .offset(0))], on: before), "use_insert_paragraphs")
        XCTAssertEqual(nativeCode([.deleteText(.range(3 ..< 8))], on: before), "edit_joins_paragraphs")
        // Occurrences overlap, as the two "ana" in "banana" do.
        let second = try nativeEdits(
            [.replaceText(.match(try .init("ana", in: .index(0), occurrence: 2)), with: "ANA")],
            on: before
        )
        XCTAssertEqual(second.after[0].text, "banANA")
        // A paragraph emptied by an edit stays, empty.
        let emptied = try nativeEdits([.deleteText(.paragraphText(.index(1)))], on: before)
        XCTAssertEqual(emptied.after.map(\.text), ["banana", "", ""])
    }

    func testNativeParagraphInsertsAndDeletesLeaveTheNoteTheWayTopoTextDoes() throws {
        let before = nativeBefore([("a", []), ("b", []), ("", [])])  // "a\nb\n": an empty last paragraph
        let end = try nativeEdits(
            [.insertParagraphs([.init("c"), .init("d")], at: .end)],
            on: before
        )
        // The new paragraphs go where the empty last paragraph was; the last has no line feed.
        XCTAssertEqual(end.after.map(\.text), ["a", "b", "c", "d"])
        XCTAssertEqual(end.origins.suffix(2).map { $0 == .existing }, [false, false])
        let withEmptyLast = try nativeEdits([.insertParagraphs([.init("c"), .init("")], at: .end)], on: before)
        XCTAssertEqual(withEmptyLast.after.map(\.text), ["a", "b", "c", "", ""])
        let middle = try nativeEdits([.insertParagraphs([.init("x")], at: .after(.index(0)))], on: before)
        XCTAssertEqual(middle.after.map(\.text), ["a", "x", "b", ""])
        let noTail = nativeBefore([("a", []), ("b", [])])
        XCTAssertEqual(
            try nativeEdits([.insertParagraphs([.init("c")], at: .end)], on: noTail).after.map(\.text),
            ["a", "b", "c"]
        )
        // Deleting the last paragraph of a note with no empty last paragraph, after a non-empty one, leaves none.
        XCTAssertEqual(
            try nativeEdits([.deleteParagraphs(.index(1), through: nil)], on: noTail).after.map(\.text),
            ["a"]
        )
        // After an empty one, the empty one keeps its line feed, so the note ends in an empty paragraph.
        let blank = nativeBefore([("a", []), ("", []), ("z", [])])
        XCTAssertEqual(
            try nativeEdits([.deleteParagraphs(.index(2), through: nil)], on: blank).after.map(\.text),
            ["a", "", ""]
        )
        XCTAssertEqual(
            try nativeEdits([.deleteParagraphs(.index(0), through: .index(1))], on: before).after.map(\.text),
            [""]
        )
    }

    func testNewParagraphsOfAnyStyleTakeOnlyTheirParagraphStyle() throws {
        let before = nativeBefore([("a", []), ("b", []), ("", [])])
        let result = try nativeEdits(
            [.insertParagraphs([.init("Head"), .init("item")], at: .after(.index(0)))],
            on: before,
            styles: [0: [.init(style: "heading", checked: false), .init(style: "dashed", checked: false)]]
        )
        XCTAssertEqual(result.after.map(\.style), ["body", "heading", "dashed", "body", "body"])
        let plan = try NotesEdit.plan(before: before, after: result.after)
        XCTAssertEqual(plan.hunks.count, 1)
        let segments = NativeNotesEdit.segments(
            for: plan.hunks[0],
            before: before,
            after: result.after,
            origins: result.origins
        )
        XCTAssertEqual(
            segments,
            [
                .init(length: 5, source: nil, style: "heading", checked: nil),
                .init(length: 5, source: nil, style: "dashed", checked: nil),
            ]
        )
        // At the end, the line feed that ends the last paragraph keeps that paragraph's attributes.
        let noTail = nativeBefore([("a", []), ("b", [])])
        let tail = try nativeEdits(
            [.insertParagraphs([.init("c")], at: .end)],
            on: noTail,
            styles: [0: [.init(style: "monospaced", checked: false)]]
        )
        let endPlan = try NotesEdit.plan(before: noTail, after: tail.after)
        let endSegments = NativeNotesEdit.segments(
            for: endPlan.hunks[0],
            before: noTail,
            after: tail.after,
            origins: tail.origins
        )
        XCTAssertEqual(
            endSegments,
            [.init(length: 1, source: 2), .init(length: 1, source: nil, style: "monospaced", checked: nil)]
        )
    }

    func testNativeSetCheckedBecomesAFormatOnTheEditedParagraph() throws {
        var before = nativeBefore([("x", []), ("Pack", []), ("Mail", [])])
        before[1].style = "checklist"
        before[1].checked = false
        let result = try nativeEdits(
            [
                .insertParagraphs([.init("new")], at: .before(.index(0))),
                .setChecked(true, at: .containing("Pack")),
            ],
            on: before
        )
        // Index 2 now: the inserted paragraph came first.
        XCTAssertEqual(result.formats, [NotesEdit.Format(paragraph: .index(2), checked: true)])
        XCTAssertEqual(result.after[2].key, before[1].key, "a format changes the state, so the compared key stays")
        XCTAssertEqual(nativeCode([.setChecked(true, at: .index(0))], on: before), "not_checklist_item")
    }

    // MARK: Native planning and formats in a whole call

    func testTopoTextRefusingTextBesideAnInlineImageFallsBackToTheNativePlanner() async throws {
        let ran = await formatCall(
            edits: [["op": "replace_text", "find": "here", "with": "there"]],
            editor: .failure(NoteEditError.untypedAttachmentInParagraph)
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_apply"])
        let apply = ran.calls.requests[2]
        XCTAssertEqual(apply.args["mode"] as? String, "native")
        XCTAssertEqual(
            apply.args["afterText"] as? String,
            "Trip\nPack\nSee \u{FFFC} there\nTail"
        )
        let hunks = try XCTUnwrap(apply.args["hunks"] as? [[String: Any]])
        XCTAssertEqual(hunks.count, 1)
        let segments = try XCTUnwrap(hunks[0]["segments"] as? [[String: Any]])
        // "here" to "there" is the insertion of "t" before it: the text takes the character before it, the space.
        XCTAssertEqual(segments.first?["length"] as? Int, 1)
        XCTAssertEqual(segments.first?["source"] as? Int, (hunks[0]["location"] as? Int).map { $0 - 1 })
        XCTAssertNil(apply.args["dataBase64"])
        XCTAssertEqual(ran.result?["planner"] as? String, "native")
        XCTAssertEqual(ran.result?["verified"] as? Bool, true)
    }

    func testRefusalsThatTopoTextHasTheTypeForStayRefusals() async {
        for error in [NoteEditError.tableInParagraph, .tableInRange, .joinsParagraphs, .lineFeedInText] {
            let ran = await formatCall(
                edits: [["op": "replace_text", "find": "Pack", "with": "x"]],
                editor: .failure(error)
            )
            XCTAssertNotNil(ran.error, "\(error)")
            XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot"], "\(error)")
        }
    }

    func testAnAttachmentMarkInReplacementTextGoesStraightToTheNativePlanner() async throws {
        let ran = await formatCall(
            edits: [["op": "replace_paragraph", "paragraph": ["index": 2], "with": "Look \u{FFFC} there"]]
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_apply"])
        XCTAssertEqual(ran.calls.requests[2].args["mode"] as? String, "native")
        let missing = await formatCall(
            edits: [["op": "replace_paragraph", "paragraph": ["index": 2], "with": "Look there"]],
            editor: .failure(NoteEditError.attachmentInRange(type: nil))
        )
        XCTAssertEqual((missing.error as? NotesPrivate.Failure)?.code, "edit_would_delete_attachment")
        XCTAssertFalse(missing.calls.requests.map(\.action).contains("edit_apply"))
    }

    func testNewHeadingParagraphsAreWrittenNatively() async throws {
        let ran = await formatCall(
            edits: [
                [
                    "op": "insert_paragraphs", "position": ["after": ["index": 0]],
                    "paragraphs": [["text": "Section", "style": "heading"]],
                ]
            ]
        )
        XCTAssertNil(ran.error)
        let apply = try XCTUnwrap(ran.calls.requests.last)
        XCTAssertEqual(apply.args["mode"] as? String, "native")
        let hunk = try XCTUnwrap((apply.args["hunks"] as? [[String: Any]])?.first)
        let segments = try XCTUnwrap(hunk["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.first?["style"] as? String, "heading")
        XCTAssertEqual(segments.first?["source"] as? Int, -1)
        XCTAssertEqual(
            apply.args["afterText"] as? String,
            "Trip\nSection\nPack\nSee \u{FFFC} here\nTail"
        )
    }

    func testAFormatAloneIsSentToTheBridgeWithItsParagraphAndNeverPlansText() async throws {
        let ran = await formatCall(edits: [
            ["op": "set_style", "paragraph": ["containing": "Pack"], "style": "heading", "clear_bold": true]
        ])
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_apply"])
        let request = ran.calls.requests[2]
        XCTAssertEqual(request.args["mode"] as? String, "none")
        XCTAssertEqual((request.args["hunks"] as? [Any])?.count, 0)
        let formats = try XCTUnwrap(request.args["formats"] as? [[String: Any]])
        XCTAssertEqual(formats.count, 1)
        XCTAssertEqual(formats[0]["paragraph"] as? Int, 1)
        XCTAssertEqual(formats[0]["style"] as? String, "heading")
        XCTAssertEqual(formats[0]["clearBold"] as? Bool, true)
        XCTAssertEqual(formats[0]["start"] as? Int, 0)
        XCTAssertEqual(formats[0]["length"] as? Int, 4)
        XCTAssertEqual(request.args["baseDataSHA256"] as? String, "sha")
        XCTAssertEqual(request.args["expectedRevisions"] as? [String: String], [id: "r1"])
        XCTAssertEqual(
            request.args["beforeTextSHA256"] as? String,
            request.args["afterTextSHA256"] as? String
        )
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(request.args["replicaID"] as? String)))
        let shown = try XCTUnwrap((ran.result?["formats"] as? [[String: Any]])?.first)
        XCTAssertEqual(shown["styleBefore"] as? String, "body")
        XCTAssertEqual(shown["styleAfter"] as? String, "heading")
        XCTAssertEqual(ran.result?["changed"] as? Bool, true)
    }

    func testStylesApplyToParagraphsWithAttachmentsToTheFirstAndLastAndTitleAnywhere() async throws {
        // The paragraph with the image, the title style on a later paragraph, the last paragraph and an empty one.
        let rows: [(text: String, types: [String], style: String)] = [
            ("Trip", [], "title"), ("See \u{FFFC} here", ["public.jpeg"], "body"), ("", [], "body"),
            ("Last", [], "body"),
        ]
        let ran = await formatCall(
            edits: [
                ["op": "set_style", "paragraph": ["index": 1], "style": "heading"],
                ["op": "set_style", "paragraph": ["index": 2], "style": "subheading"],
                ["op": "set_style", "paragraph": ["index": 3], "style": "title"],
                ["op": "set_style", "paragraph": ["index": 0], "style": "body"],
            ],
            before: rows
        )
        XCTAssertNil(ran.error)
        let formats = try XCTUnwrap(ran.calls.requests.last?.args["formats"] as? [[String: Any]])
        XCTAssertEqual(formats.map { $0["paragraph"] as? Int }, [1, 2, 3, 0])
        XCTAssertEqual(formats.map { $0["style"] as? String }, ["heading", "subheading", "title", "body"])
    }

    func testFormatsAreAppliedToTheNoteTheTextEditsLeave() async throws {
        // After the insert, "Pack" is paragraph 2: the format's index counts the edited note.
        let ran = await formatCall(
            edits: [
                ["op": "set_style", "paragraph": ["index": 2], "style": "heading"],
                [
                    "op": "insert_paragraphs", "position": ["after": ["index": 0]],
                    "paragraphs": [["text": "New"]],
                ],
            ],
            after: ["Trip", "New", "Pack", "See \u{FFFC} here", "Tail"],
            editor: .success(Data([1]))
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(
            ran.calls.requests.map(\.action),
            ["revision", "edit_snapshot", "edit_decode", "edit_apply"]
        )
        let apply = ran.calls.requests[3]
        XCTAssertEqual(apply.args["mode"] as? String, "topotext")
        XCTAssertEqual((apply.args["hunks"] as? [Any])?.count, 1)
        let format = try XCTUnwrap((apply.args["formats"] as? [[String: Any]])?.first)
        XCTAssertEqual(format["paragraph"] as? Int, 2)
        let shown = try XCTUnwrap((ran.result?["formats"] as? [[String: Any]])?.first)
        XCTAssertEqual(shown["text"] as? String, "Pack")
    }

    func testFormatTextNarrowsToOneMatchAndNamesWhatItCannotFind() async throws {
        let rows: [(text: String, types: [String], style: String)] = [
            ("**Label** then Label", [], "body"), ("Tail", [], "body"),
        ]
        let one = await formatCall(
            edits: [["op": "format_text", "paragraph": ["index": 0], "find": "**Label**", "bold": false]],
            before: rows
        )
        XCTAssertNil(one.error)
        let format = try XCTUnwrap((one.calls.requests.last?.args["formats"] as? [[String: Any]])?.first)
        XCTAssertEqual(format["start"] as? Int, 0)
        XCTAssertEqual(format["length"] as? Int, 9)
        XCTAssertEqual(format["bold"] as? Bool, false)
        XCTAssertNil(format["style"])
        let second = await formatCall(
            edits: [
                ["op": "format_text", "paragraph": ["index": 0], "find": "Label", "occurrence": 2, "italic": true]
            ],
            before: rows
        )
        let range = try XCTUnwrap((second.calls.requests.last?.args["formats"] as? [[String: Any]])?.first)
        XCTAssertEqual(range["start"] as? Int, 15)
        let ambiguous = await formatCall(
            edits: [["op": "format_text", "paragraph": ["index": 0], "find": "Label", "bold": true]],
            before: rows
        )
        XCTAssertEqual((ambiguous.error as? NotesPrivate.Failure)?.code, "ambiguous_text")
        let missing = await formatCall(
            edits: [["op": "format_text", "paragraph": ["index": 0], "find": "zzz", "bold": true]],
            before: rows
        )
        XCTAssertEqual((missing.error as? NotesPrivate.Failure)?.code, "text_not_found")
        XCTAssertFalse(missing.calls.requests.map(\.action).contains("edit_apply"))
    }

    // MARK: Links on text

    func testFormatTextTakesALinkToSetOrNullToRemove() throws {
        let formats = try parse([
            ["op": "format_text", "paragraph": ["index": 0], "find": "site", "link": "https://example.org/a?b=1"],
            ["op": "format_text", "paragraph": ["index": 1], "link": NSNull()],
            ["op": "format_text", "paragraph": ["index": 2], "link": "mailto:me@example.com", "bold": true],
        ]).formats
        XCTAssertEqual(
            formats.map(\.link),
            [.set("https://example.org/a?b=1"), .remove, .set("mailto:me@example.com")]
        )
        XCTAssertEqual(formats[2].bold, true)
        // A link alone is a change.
        XCTAssertNil(code([["op": "format_text", "paragraph": ["index": 0], "link": "http://example.org"]]))
        XCTAssertEqual(
            code([["op": "format_text", "paragraph": ["index": 0], "link": 5]]),
            "invalid_link"
        )
    }

    func testOnlyWebAndMailLinksAreAccepted() throws {
        XCTAssertEqual(try NotesEdit.linkTarget("  https://example.org/path  "), "https://example.org/path")
        XCTAssertEqual(try NotesEdit.linkTarget("HTTP://Example.org"), "HTTP://Example.org")
        XCTAssertEqual(try NotesEdit.linkTarget("mailto:a@b.co"), "mailto:a@b.co")
        for bad in [
            "", "example.org", "/relative/path", "ftp://example.org", "javascript:alert(1)", "file:///etc/hosts",
            "notes://showNote?identifier=X", "applenotes:note/X", "https://", "mailto:", "mailto:nobody",
            "https://exa mple.org", "https://example.org/\u{7}", String(repeating: "a", count: 2_001),
            "data:text/html,hi",
        ] {
            XCTAssertThrowsError(try NotesEdit.linkTarget(bad), bad) { error in
                XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "invalid_link", bad)
            }
        }
        // A note link says where to make one instead.
        do {
            _ = try NotesEdit.linkTarget("notes://showNote?identifier=X")
        } catch { XCTAssertTrue(error.localizedDescription.contains("notes_link"), error.localizedDescription) }
    }

    func testALinkFormatReachesTheBridgeAndTheDryRun() async throws {
        let rows: [(text: String, types: [String], style: String)] = [
            ("Read the site now", [], "body"), ("Tail", [], "body"),
        ]
        let set = await formatCall(
            edits: [["op": "format_text", "paragraph": ["index": 0], "find": "site", "link": "https://example.org"]],
            before: rows
        )
        XCTAssertNil(set.error)
        let format = try XCTUnwrap((set.calls.requests.last?.args["formats"] as? [[String: Any]])?.first)
        XCTAssertEqual(format["link"] as? String, "https://example.org")
        XCTAssertEqual(format["start"] as? Int, 9)
        XCTAssertEqual(format["length"] as? Int, 4)
        XCTAssertNil(format["bold"])
        let removed = await formatCall(
            edits: [["op": "format_text", "paragraph": ["index": 0], "link": NSNull()]],
            before: rows
        )
        let removal = try XCTUnwrap((removed.calls.requests.last?.args["formats"] as? [[String: Any]])?.first)
        XCTAssertTrue(removal["link"] is NSNull)
        XCTAssertEqual(removal["length"] as? Int, 17)
        let dry = await formatCall(
            edits: [["op": "format_text", "paragraph": ["index": 0], "find": "site", "link": "https://example.org"]],
            dryRun: true,
            writes: false,
            before: rows
        )
        XCTAssertEqual(dry.calls.requests.map(\.action), ["revision", "edit_snapshot"])
        let shown = try XCTUnwrap((dry.result?["formats"] as? [[String: Any]])?.first)
        XCTAssertEqual(shown["link"] as? String, "https://example.org")
        XCTAssertEqual(shown["changed"] as? Bool, true)
        XCTAssertEqual(dry.result?["changed"] as? Bool, true)
    }

    func testTheToolDescribesLinkOnFormatText() {
        // The schema test checks that every op's properties are in the schema; link is one of format_text's.
        XCTAssertTrue(NotesEdit.opProperties["format_text"]?.contains("link") == true)
        XCTAssertTrue(NotesPrivateTools.edit(defaults: suite()).description.contains("or null to remove its links"))
    }

    func testATableParagraphTakesNoStyleAndAMissingOrAmbiguousParagraphIsNamed() async {
        let table = await formatCall(
            edits: [["op": "set_style", "paragraph": ["index": 1], "style": "heading"]],
            before: [("a", [], "body"), ("\u{FFFC}", [NativeNotesEdit.tableType], "body")]
        )
        XCTAssertEqual((table.error as? NotesPrivate.Failure)?.code, "edit_touches_table_or_attachment")
        for (anchor, expected) in [
            (["index": 9] as [String: Any], "paragraph_not_found"), (["containing": "zzz"], "paragraph_not_found"),
            (["containing": "a"], "ambiguous_paragraph"),
        ] {
            let ran = await formatCall(edits: [["op": "set_style", "paragraph": anchor, "style": "heading"]])
            XCTAssertEqual((ran.error as? NotesPrivate.Failure)?.code, expected)
            XCTAssertFalse(ran.calls.requests.map(\.action).contains("edit_apply"))
        }
    }

    func testAFormatDryRunWritesNothingAndNeedsNoWritePermission() async {
        let ran = await formatCall(
            edits: [["op": "set_style", "paragraph": ["index": 0], "style": "title"]],
            dryRun: true,
            writes: false
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot"])
        XCTAssertEqual(ran.result?["changed"] as? Bool, true)
        XCTAssertEqual((ran.result?["formats"] as? [[String: Any]])?.first?["styleAfter"] as? String, "title")
        // The paragraphs are the note as the call leaves it, so they agree with formats.
        XCTAssertEqual((ran.result?["paragraphs"] as? [[String: Any]])?.first?["style"] as? String, "title")
    }

    func testAStyleToTheSameStyleWritesNothingUnlessBoldIsCleared() async {
        let same = await formatCall(edits: [["op": "set_style", "paragraph": ["index": 0], "style": "body"]])
        XCTAssertEqual(same.calls.requests.map(\.action), ["revision", "edit_snapshot"])
        XCTAssertEqual(same.result?["changed"] as? Bool, false)
        let bold = await formatCall(edits: [
            ["op": "set_style", "paragraph": ["index": 0], "style": "body", "clear_bold": true]
        ])
        XCTAssertEqual(bold.calls.requests.last?.action, "edit_apply")
    }

    func testAnEditAsksTheBridgeToLinkAddressesUnlessTheCallTurnsItOff() async throws {
        let on = await call(dryRun: false, writes: true)
        XCTAssertEqual(on.calls.requests.last?.args["linkify"] as? Bool, true)
        let off = await call(dryRun: false, writes: true, extra: ["linkify": false])
        XCTAssertEqual(off.calls.requests.last?.args["linkify"] as? Bool, false)
        let bad = await call(dryRun: false, writes: true, extra: ["linkify": "no"])
        XCTAssertEqual((bad.error as? NotesPrivate.Failure)?.code, "invalid_linkify")
    }

    func testAnEditSendsTheFineKeysSoTheReadBackCanCompareOffsets() async throws {
        let ran = await call(dryRun: false, writes: true)
        let after = try XCTUnwrap(ran.calls.requests.last?.args["after"] as? [[String: String]])
        XCTAssertEqual(after.map { $0["fine"] }, ["k", "k"])
    }

    // MARK: Nothing an edit doesn't target is lost

    func testAnEditNextToEachKindOfObjectKeepsItAndRefusesToRemoveIt() throws {
        let kinds = [
            "public.jpeg", "public.png", "com.apple.paper", "com.apple.drawing.2", "com.apple.notes.gallery",
            "com.apple.notes.inlinetextattachment.hashtag", "com.apple.notes.inlinetextattachment.mention",
            "com.apple.notes.inlinetextattachment.link", "public.url", "com.adobe.pdf", "public.mpeg-4",
            "com.apple.m4a-audio", "public.plain-text",
        ]
        for kind in kinds {
            let before = nativeBefore([("one", []), ("x \u{FFFC} y", [kind]), ("tail", [])])
            let text = Array(before.map(\.text).joined(separator: "\n").utf16)
            // Text edits on both sides of it and a new paragraph after it.
            let made = try nativeEdits(
                [
                    .replaceText(.match(try .init("x")), with: "ex"),
                    .insertText("!", at: .endOfParagraph(.index(1))),
                    .insertParagraphs([.init("new")], at: .after(.index(1))),
                ],
                on: before
            )
            XCTAssertEqual(made.after[1].text, "ex \u{FFFC} y!", kind)
            XCTAssertEqual(made.after[1].attachmentTypes, [kind], kind)
            XCTAssertEqual(made.after[1].key, before[1].key, kind)
            let plan = try NotesEdit.plan(before: before, after: made.after)
            for hunk in plan.hunks {
                XCTAssertFalse(text[hunk.location ..< hunk.location + hunk.length].contains(0xFFFC), kind)
            }
            // The plan, applied, leaves exactly one mark in the same paragraph.
            XCTAssertEqual(
                apply(plan, to: before, from: made.after).filter { $0 == "\u{FFFC}" }.count,
                1,
                kind
            )
            // Nothing that removes it is planned.
            for edit: NoteEdit in [
                .deleteParagraphs(.index(1), through: nil),
                .deleteParagraphs(.index(0), through: .index(2)),
                .deleteText(.paragraphText(.index(1))),
                .replaceText(.paragraphText(.index(1)), with: "gone"),
            ] {
                XCTAssertNotNil(nativeCode([edit], on: before), "\(kind) \(edit)")
            }
            // A range delete refuses it too, and with keep_attachments keeps its paragraph.
            XCTAssertThrowsError(
                try NativeNotesEdit.apply(
                    [.deleteParagraphs(.index(0), through: .index(2))],
                    paragraphStyles: [:],
                    to: before
                )
            )
            let kept = try NativeNotesEdit.apply(
                [.deleteParagraphs(.index(0), through: .index(2))],
                paragraphStyles: [:],
                keepingAttachments: [0],
                to: before
            )
            XCTAssertEqual(kept.after.map(\.text), ["x \u{FFFC} y"], kind)
            XCTAssertEqual(kept.after[0].attachmentTypes, [kind], kind)
        }
    }

    func testAChecklistItemKeepsItsStateWhenAnEditIsNextToIt() throws {
        var before = nativeBefore([("a", []), ("one", []), ("two", []), ("z", [])])
        before[1].style = "checklist"
        before[1].checked = true
        before[2].style = "checklist"
        before[2].checked = false
        let made = try nativeEdits([.replaceText(.match(try .init("a")), with: "A")], on: before)
        XCTAssertEqual(made.after[1].key, before[1].key)
        XCTAssertEqual(made.after[2].key, before[2].key)
        XCTAssertEqual(made.after.map(\.checked), [nil, true, false, nil])
        let plan = try NotesEdit.plan(before: before, after: made.after)
        XCTAssertEqual(plan.hunks.count, 1)
    }

    func testATableOrADrawingTakesNoTextEditAndKeepsItsParagraph() throws {
        let before = nativeBefore([("a", []), ("\u{FFFC}", [NativeNotesEdit.tableType]), ("b", [])])
        XCTAssertEqual(
            nativeCode([.replaceText(.paragraphText(.index(1)), with: "x")], on: before),
            "edit_would_delete_attachment"
        )
        XCTAssertEqual(
            nativeCode([.insertText("x", at: .startOfParagraph(.index(1)))], on: before),
            "edit_touches_table_or_attachment"
        )
        let edited = try nativeEdits([.replaceText(.match(try .init("a")), with: "A")], on: before)
        XCTAssertEqual(edited.after[1], before[1])
    }

    func testDeleteRangeIsAnInclusiveRangeThatRefusesAnAttachmentUnlessItIsKept() async throws {
        let parsed = try parse([
            ["op": "delete_range", "from": ["index": 1], "to": ["containing": "Tail"], "keep_attachments": true]
        ])
        XCTAssertEqual(parsed.edits, [.deleteParagraphs(.index(1), through: .containing("Tail"))])
        XCTAssertEqual(parsed.keepingAttachments, [0])
        XCTAssertEqual(code([["op": "delete_range", "from": ["index": 1]]]), "missing_to")
        // The sample note has an image in paragraph 2: TopoText's refusal goes to the planner, which refuses and says how.
        let refused = await formatCall(
            edits: [["op": "delete_range", "from": ["index": 0], "to": ["index": 3]]],
            editor: .failure(NoteEditError.attachmentInRange(type: nil))
        )
        XCTAssertEqual((refused.error as? NotesPrivate.Failure)?.code, "edit_would_delete_attachment")
        XCTAssertTrue((refused.error as? NotesPrivate.Failure)?.message.contains("keep_attachments") == true)
        XCTAssertFalse(refused.calls.requests.map(\.action).contains("edit_apply"))
        let kept = await formatCall(
            edits: [["op": "delete_range", "from": ["index": 0], "to": ["index": 3], "keep_attachments": true]]
        )
        XCTAssertNil(kept.error)
        XCTAssertEqual(kept.calls.requests.last?.args["mode"] as? String, "native")
        XCTAssertEqual(kept.calls.requests.last?.args["afterText"] as? String, "See \u{FFFC} here")
        // A range with no attachment goes through TopoText as a delete_paragraph through does.
        let plain = await formatCall(
            edits: [["op": "delete_range", "from": ["index": 0], "to": ["index": 1]]],
            after: ["See \u{FFFC} here", "Tail"],
            editor: .success(Data([1]))
        )
        XCTAssertNil(plain.error)
        XCTAssertEqual(plain.calls.requests.last?.args["mode"] as? String, "topotext")
    }

    func testTheCallCapIsASafetyLimitOfTwoHundredEdits() {
        let one: [String: Any] = ["op": "delete_text", "find": "x"]
        XCTAssertNil(code(Array(repeating: one, count: NotesEdit.maxEdits)))
        XCTAssertEqual(NotesEdit.maxEdits, 200)
        XCTAssertEqual(code(Array(repeating: one, count: NotesEdit.maxEdits + 1)), "invalid_edits")
    }

    func testATitleParagraphCanOnlyBeInsertedBeforeParagraphZero() throws {
        let before = nativeBefore([("pic", []), ("b", [])])
        let spec: [Int: [NotesEdit.ParagraphSpec]] = [0: [.init(style: "title", checked: false)]]
        let made = try nativeEdits(
            [.insertParagraphs([.init("Title")], at: .before(.index(0)))],
            on: before,
            styles: spec
        )
        XCTAssertEqual(made.after.map(\.style), ["title", "body", "body"])
        for position: NoteEdit.ParagraphPosition in [.end, .after(.index(0)), .before(.index(1))] {
            XCTAssertThrowsError(
                try nativeEdits([.insertParagraphs([.init("Title")], at: position)], on: before, styles: spec)
            ) { XCTAssertEqual(($0 as? NotesPrivate.Failure)?.code, "title_not_first") }
        }
    }

    func testStructureCanReturnTheParagraphsTheWayNotesEditCountsThem() throws {
        let request = try NotesPrivate.request(
            tool: "notes_structure",
            arguments: ["id": id, "paragraphs": true]
        )
        XCTAssertEqual(request.args["paragraphs"] as? Bool, true)
        XCTAssertEqual(
            try NotesPrivate.request(tool: "notes_structure", arguments: ["id": id]).args["paragraphs"] as? Bool,
            false
        )
    }

    func testATitleInsertedAheadOfALineThatStartsWithAnInlineImageDoesNotPairWithIt() throws {
        // The Henry's Grill note: line 0 is an inline image then text. A clean title goes in ahead of it, and the text
        // after the image is removed, in one call. The new paragraph must not be paired with the image's line.
        let before = nativeBefore([
            ("\u{FFFC} Henry\u{2019}s Grill", ["public.jpeg"]), ("", []), ("\u{FFFC}", ["public.png"]),
        ])
        let made = try nativeEdits(
            [
                .insertParagraphs([.init("Henry\u{2019}s Grill")], at: .before(.index(0))),
                .deleteText(.match(try .init(" Henry\u{2019}s Grill", in: .index(1)))),
            ],
            on: before,
            styles: [0: [.init(style: "title", checked: false)]]
        )
        XCTAssertEqual(made.after.map(\.text), ["Henry\u{2019}s Grill", "\u{FFFC}", "", "\u{FFFC}"])
        let plan = try NotesEdit.plan(before: before, after: made.after)
        let text = Array(before.map(\.text).joined(separator: "\n").utf16)
        for hunk in plan.hunks { XCTAssertFalse(text[hunk.location ..< hunk.location + hunk.length].contains(0xFFFC)) }
        XCTAssertEqual(apply(plan, to: before, from: made.after), made.after.map(\.text).joined(separator: "\n"))
        XCTAssertEqual(plan.hunks.count, 2)
        // The same without the new paragraph's style, and with the text removal first.
        let reversed = try nativeEdits(
            [
                .deleteText(.match(try .init(" Henry\u{2019}s Grill", in: .index(0)))),
                .insertParagraphs([.init("Title")], at: .before(.index(0))),
            ],
            on: before
        )
        XCTAssertNoThrow(try NotesEdit.plan(before: before, after: reversed.after))
        // A line that really loses its attachment is still refused.
        let lost = nativeBefore([("\u{FFFC} x", ["public.jpeg"])])
        let gone = [
            NotesEdit.Paragraph(text: "new", key: "new:body:false"), NotesEdit.Paragraph(text: "x", key: lost[0].key),
        ]
        XCTAssertThrowsError(try NotesEdit.plan(before: lost, after: gone))
    }
}

// MARK: - Tables and attachments

final class NotesEditObjectTests: XCTestCase {
    private let id = "x-coredata://6B2B2A52-1111-2222-3333-444455556666/ICNote/p123"
    private let attachment = "0A1B2C3D-0000-4000-8000-00000000A1A1"

    private func parse(_ edits: [[String: Any]]) throws -> NotesEdit.Parsed {
        try NotesEdit.parse(["id": id, "expectedContentHash": "abc", "edits": edits])
    }

    private func code(_ edits: [[String: Any]]) -> String? {
        do {
            _ = try parse(edits)
            return nil
        } catch { return (error as? NotesPrivate.Failure)?.code }
    }

    func testEachObjectEditParsesWithItsDefaults() throws {
        XCTAssertEqual(
            try parse([["op": "set_cell", "table": 1, "row": 2, "column": 0, "text": ""]]).objectEdit,
            .setCell(table: .index(1), row: 2, column: 0, text: "")
        )
        XCTAssertEqual(
            try parse([["op": "set_cell", "attachment": attachment, "row": 0, "column": 3, "text": "x"]]).objectEdit,
            .setCell(table: .attachment(attachment), row: 0, column: 3, text: "x")
        )
        let uri = "x-coredata://6B2B2A52-1111-2222-3333-444455556666/ICAttachment/p9"
        XCTAssertEqual(
            try parse([["op": "delete_attachment", "attachment": uri]]).objectEdit,
            .deleteAttachment(uri)
        )
        XCTAssertEqual(
            try parse([
                [
                    "op": "move_attachment", "attachment": attachment, "paragraph": ["containing": "Pack"],
                    "place": "before",
                ]
            ]).objectEdit,
            .moveAttachment(attachment, to: .containing("Pack"), after: false)
        )
        XCTAssertEqual(
            try parse([["op": "move_attachment", "attachment": attachment, "paragraph": ["index": 0]]]).objectEdit,
            .moveAttachment(attachment, to: .index(0), after: true)
        )
        XCTAssertEqual(
            try parse([["op": "insert_attachment", "path": "/tmp/a.png"]]).objectEdit,
            .insertAttachment(.path("/tmp/a.png"), to: nil, after: true)
        )
        XCTAssertEqual(
            try parse([
                ["op": "insert_attachment", "base64": "aGk=", "filename": "hi.txt", "paragraph": ["index": 1]]
            ]).objectEdit,
            .insertAttachment(.base64("aGk=", filename: "hi.txt"), to: .index(1), after: true)
        )
        XCTAssertTrue(try parse([["op": "delete_attachment", "attachment": attachment]]).edits.isEmpty)
    }

    func testObjectEditsGoAloneAndTheirArgumentsAreChecked() {
        let one: [String: Any] = ["op": "delete_attachment", "attachment": attachment]
        XCTAssertEqual(code([one, ["op": "delete_paragraph", "paragraph": ["index": 0]]]), "invalid_edits")
        XCTAssertEqual(code([one, one]), "invalid_edits")
        let cases: [([String: Any], String)] = [
            (
                ["op": "set_cell", "table": 0, "attachment": attachment, "row": 0, "column": 0, "text": "x"],
                "invalid_table"
            ),
            (["op": "set_cell", "row": 0, "column": 0, "text": "x"], "invalid_table"),
            (["op": "set_cell", "table": 0, "row": -1, "column": 0, "text": "x"], "invalid_row"),
            (["op": "set_cell", "table": 0, "row": 0, "column": 0], "missing_text"),
            (["op": "set_cell", "table": 0, "row": 0, "column": 0, "text": "x", "with": "y"], "unknown_property"),
            (["op": "delete_attachment", "attachment": "picture.png"], "invalid_attachment"),
            (["op": "delete_attachment", "attachment": "x-coredata://S/ICNote/p1"], "invalid_attachment"),
            (["op": "delete_attachment"], "missing_attachment"),
            (["op": "move_attachment", "attachment": attachment], "missing_paragraph"),
            (
                ["op": "move_attachment", "attachment": attachment, "paragraph": ["index": 0], "place": "middle"],
                "invalid_place"
            ),
            (["op": "insert_attachment", "path": "/tmp/a.png", "place": "before"], "invalid_arguments"),
            (["op": "insert_attachment", "path": "/tmp/a.png", "base64": "aGk="], "invalid_arguments"),
            (["op": "insert_attachment", "path": "a.png"], "invalid_path"),
            (["op": "insert_attachment", "path": "/tmp/a.png", "filename": "a.png"], "invalid_arguments"),
            (["op": "insert_attachment", "base64": "aGk="], "missing_filename"),
            (["op": "insert_attachment", "base64": "aGk=", "filename": "../a"], "invalid_filename"),
            (["op": "insert_attachment"], "invalid_arguments"),
        ]
        for (edit, expected) in cases {
            XCTAssertEqual(code([edit]), expected, "\(edit)")
        }
    }

    // MARK: Running one

    /// Answers with each state in turn, then the last one again; throws when given no states.
    private final class Reader: NotesAttachmentReading, @unchecked Sendable {
        private let states: [NotesAttachmentState]
        private let lock = NSLock()
        private var reads = 0
        init(_ states: [NotesAttachmentState]) { self.states = states }
        func state(ofNote scriptID: String) async throws -> NotesAttachmentState {
            let index = lock.withLock {
                defer { reads += 1 }
                return reads
            }
            guard !states.isEmpty else { throw NotesAttachmentGuardError(message: "no database") }
            return states[min(index, states.count - 1)]
        }
    }

    private final class Calls: @unchecked Sendable {
        var requests: [NotesPrivate.Request] = []
    }

    private final class NoteRunner: NotesScriptRunning, @unchecked Sendable {
        func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
            ["n", "Plan", "f", "Work", "", "", "Plan", "", "false", "false", "0", "iCloud"]
        }
    }

    private func row(_ id: String, marked: Bool = false) -> NotesAttachmentRow {
        NotesAttachmentRow(
            id: id,
            type: "public.jpeg",
            name: "\(id).jpg",
            url: nil,
            summary: nil,
            mediaFiles: [],
            markedForDeletion: marked
        )
    }

    private func rows(_ rows: NotesAttachmentRow...) -> NotesAttachmentState {
        NotesAttachmentState(exists: true, inRecentlyDeleted: false, rows: rows)
    }

    private struct Ran {
        var calls: Calls
        var result: [String: Any]?
        var error: Error?
        var backups: URL
    }

    /// Runs one object edit against a bridge stand-in. `plan` is what the bridge's dry run of edit_object says.
    private func run(
        _ edit: [String: Any],
        dryRun: Bool = false,
        writes: Bool = true,
        privateFeatures: Bool = true,
        states: [NotesAttachmentState],
        plan: [String: Any] = [:],
        applied: [String: Any] = ["verified": true, "changed": true]
    ) async -> Ran {
        let defaults = TestDefaults.suite(named: "NotesEditObjectTests.\(UUID().uuidString)")!
        defaults.set(privateFeatures, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(writes, in: defaults)
        let backups = FileManager.default.temporaryDirectory.appendingPathComponent("object-\(UUID().uuidString)")
        let guarded = NotesAttachmentGuard(
            reader: Reader(states),
            backups: NotesAttachmentBackupStore(root: backups),
            delays: [.zero, .zero],
            watchDelays: [],
            trashWatchDelays: []
        )
        let calls = Calls()
        let noteID = id
        let paragraphs: [[String: Any]] = [
            ["text": "Trip", "key": "a", "style": "title", "links": 0, "uti": [String]()],
            ["text": "\u{FFFC}", "key": "b", "style": "body", "links": 0, "uti": ["public.jpeg"]],
            ["text": "Pack", "key": "c", "style": "body", "links": 0, "uti": [String]()],
        ]
        do {
            let result = try await NotesPrivate.run(
                tool: "notes_edit",
                arguments: [
                    "id": id, "expectedContentHash": NotesContentHash.hash(of: "Plan"), "dryRun": dryRun,
                    "edits": [edit],
                ],
                defaults: defaults,
                bridge: { request in
                    calls.requests.append(request)
                    switch request.action {
                    case "revision": return ["id": noteID, "revision": "r1"]
                    case "edit_snapshot":
                        return [
                            "id": noteID, "identifier": "6B2B2A52-1111-2222-3333-444455556666", "revision": "r1",
                            "dataBase64": "", "dataSHA256": "sha", "paragraphs": paragraphs, "replicas": 2,
                        ]
                    case "edit_object":
                        return request.args["dryRun"] as? Bool == true ? plan : applied
                    default: return [:]
                    }
                },
                runner: NoteRunner(),
                attachmentGuard: guarded
            )
            return Ran(calls: calls, result: result, error: nil, backups: backups)
        } catch { return Ran(calls: calls, result: nil, error: error, backups: backups) }
    }

    private var deletePlan: [String: Any] {
        ["op": "delete_attachment", "attachment": ["identifier": "A1", "uti": "public.jpeg", "paragraph": 1]]
    }

    func testObjectEditsAreRefusedWhilePrivateFeaturesOrChangesAreOffEvenForADryRun() async {
        let edit: [String: Any] = ["op": "delete_attachment", "attachment": attachment]
        let off = await run(edit, privateFeatures: false, states: [rows(row("A1"))])
        XCTAssertEqual((off.error as? NotesPrivate.Failure)?.code, "private_disabled")
        XCTAssertTrue(off.calls.requests.isEmpty)
        for dryRun in [false, true] {
            let ran = await run(edit, dryRun: dryRun, writes: false, states: [rows(row("A1"))])
            XCTAssertEqual((ran.error as? NotesPrivate.Failure)?.code, "writes_disabled", "dryRun \(dryRun)")
            XCTAssertTrue(ran.calls.requests.isEmpty)
        }
    }

    func testADryRunAsksTheBridgeAndWritesNothing() async throws {
        let ran = await run(
            ["op": "move_attachment", "attachment": attachment, "paragraph": ["containing": "Pack"]],
            dryRun: true,
            states: [rows(row("A1"))],
            plan: ["op": "move_attachment", "toParagraph": 2]
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_object"])
        let request = try XCTUnwrap(ran.calls.requests.last)
        XCTAssertEqual(request.args["dryRun"] as? Bool, true)
        XCTAssertEqual(request.args["paragraph"] as? Int, 2)
        XCTAssertEqual(request.args["after"] as? Bool, true)
        XCTAssertEqual(request.args["expectedRevisions"] as? [String: String], [id: "r1"])
        XCTAssertNotNil(request.args["beforeTextSHA256"] as? String)
        XCTAssertEqual(ran.result?["dryRun"] as? Bool, true)
        XCTAssertEqual(ran.result?["planner"] as? String, "object")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.backups.path))
    }

    func testADeleteRowDryRunMintsARevisionBeforeWithTheTableDigest() async throws {
        let tableRows: [[String]] = [["a", "b"], ["c", "d"]]
        let ran = await run(
            ["op": "delete_row", "attachment": attachment, "key": "c", "value": "d"],
            dryRun: true,
            states: [rows(row("A1"))],
            plan: ["op": "delete_row", "tableBefore": tableRows, "tableAfter": [["a", "b"]]]
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_object"])
        let write = try XCTUnwrap(ran.calls.requests.last)
        XCTAssertEqual(write.args["key"] as? String, "c")
        XCTAssertEqual(write.args["value"] as? String, "d")
        let revision = try NotesEdit.decodeEditRevision(
            try XCTUnwrap(ran.result?["revisionBefore"] as? String)
        )
        XCTAssertEqual(revision.note, id)
        XCTAssertEqual(revision.table, NotesEdit.tableDigest(tableRows))
    }

    func testADeleteBacksUpFirstAndExpectsOnlyItsAttachmentToBeMarked() async throws {
        let ran = await run(
            ["op": "delete_attachment", "attachment": attachment],
            states: [rows(row("A1"), row("B2")), rows(row("A1", marked: true), row("B2"))],
            plan: deletePlan
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(
            ran.calls.requests.map(\.action),
            ["revision", "edit_snapshot", "edit_object", "edit_object"]
        )
        let write = try XCTUnwrap(ran.calls.requests.last)
        XCTAssertNil(write.args["dryRun"])
        let backup = try XCTUnwrap(ran.result?["attachmentBackup"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup))
        // The bridge copies the attachment's file into the same folder as the rows' backup.
        XCTAssertEqual(
            write.args["backupFolder"] as? String,
            URL(fileURLWithPath: backup).deletingLastPathComponent().path
        )
        XCTAssertEqual(ran.result?["attachmentsVerified"] as? Bool, true)
        XCTAssertEqual(ran.result?["planner"] as? String, "object")
        XCTAssertNotNil(ran.result?["contentHash"])
    }

    func testADeleteThatLosesAnotherAttachmentIsAnErrorAndNeverUnmarks() async {
        let ran = await run(
            ["op": "delete_attachment", "attachment": attachment],
            states: [rows(row("A1"), row("B2")), rows(row("A1", marked: true), row("B2", marked: true))],
            plan: deletePlan
        )
        let message = ran.error?.localizedDescription ?? ""
        XCTAssertTrue(message.contains("B2.jpg is marked for deletion"), message)
        XCTAssertTrue(message.contains("don't quit Notes"), message)
        XCTAssertFalse(ran.calls.requests.contains { $0.action == "attachments.unmark" })
    }

    func testAMarkOnAnAttachmentAMoveKeptIsCleared() async throws {
        let ran = await run(
            ["op": "move_attachment", "attachment": attachment, "paragraph": ["index": 0], "place": "before"],
            states: [rows(row("A1")), rows(row("A1", marked: true)), rows(row("A1"))],
            plan: ["op": "move_attachment", "attachment": ["identifier": "A1"]]
        )
        XCTAssertNil(ran.error)
        XCTAssertTrue(ran.calls.requests.contains { $0.action == "attachments.unmark" })
        XCTAssertEqual(ran.result?["marksCleared"] as? Int, 1)
        XCTAssertEqual(ran.result?["attachmentsVerified"] as? Bool, true)
        let write = try XCTUnwrap(
            ran.calls.requests.first { $0.action == "edit_object" && $0.args["dryRun"] == nil }
        )
        XCTAssertEqual(write.args["paragraph"] as? Int, 0)
        XCTAssertEqual(write.args["after"] as? Bool, false)
    }

    func testNothingIsChangedWhenTheAttachmentsCannotBeBackedUp() async {
        let ran = await run(
            ["op": "delete_attachment", "attachment": attachment],
            states: [],
            plan: deletePlan
        )
        XCTAssertNotNil(ran.error)
        XCTAssertEqual(ran.calls.requests.filter { $0.action == "edit_object" }.count, 1)
        // A note the database shows without rows has nothing to back up, so a delete is refused too.
        let empty = await run(
            ["op": "delete_attachment", "attachment": attachment],
            states: [rows()],
            plan: deletePlan
        )
        XCTAssertEqual((empty.error as? NotesPrivate.Failure)?.code, "backup_failed")
        XCTAssertEqual(empty.calls.requests.filter { $0.action == "edit_object" }.count, 1)
    }

    func testASetCellSavesTheTablesTextBesideTheBackup() async throws {
        let ran = await run(
            ["op": "set_cell", "table": 0, "row": 1, "column": 1, "text": "done"],
            states: [rows(row("T1")), rows(row("T1"))],
            plan: [
                "op": "set_cell", "attachment": ["identifier": "T1"], "tableBefore": [["a", "b"], ["c", "d"]],
            ]
        )
        XCTAssertNil(ran.error)
        let write = try XCTUnwrap(ran.calls.requests.last { $0.action == "edit_object" })
        XCTAssertEqual(write.args["table"] as? Int, 0)
        XCTAssertEqual(write.args["row"] as? Int, 1)
        XCTAssertEqual(write.args["column"] as? Int, 1)
        XCTAssertEqual(write.args["text"] as? String, "done")
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(write.args["replicaID"] as? String)))
        let file = try XCTUnwrap(ran.result?["tableBackup"] as? String)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file)))
        XCTAssertEqual((saved as? [String: Any])?["rows"] as? [[String]], [["a", "b"], ["c", "d"]])
    }

    func testInsertRowsParsesAndBacksUpTheTable() async throws {
        XCTAssertEqual(
            try parse([["op": "insert_rows", "table": 0, "rows": [["a", "b"]]]]).objectEdit,
            .insertRows(table: .index(0), rows: [["a", "b"]], at: nil)
        )
        XCTAssertEqual(
            try parse([["op": "insert_rows", "attachment": attachment, "rows": [["x"]], "at": 2]]).objectEdit,
            .insertRows(table: .attachment(attachment), rows: [["x"]], at: 2)
        )
        XCTAssertEqual(code([["op": "insert_rows", "table": 0, "rows": [["a\tb"]]]]), "invalid_rows")
        XCTAssertEqual(code([["op": "insert_rows", "table": 0, "rows": [["a"], ["b", "c"]]]]), "invalid_rows")
        XCTAssertEqual(code([["op": "insert_rows", "rows": [["a"]]]]), "invalid_table")
        XCTAssertEqual(code([["op": "insert_rows", "table": 0, "rows": [["a"]], "at": -1]]), "invalid_at")

        let ran = await run(
            ["op": "insert_rows", "table": 0, "rows": [["e", "f"]], "at": 1],
            states: [rows(row("T1")), rows(row("T1"))],
            plan: ["op": "insert_rows", "attachment": ["identifier": "T1"], "tableBefore": [["a", "b"], ["c", "d"]]]
        )
        XCTAssertNil(ran.error)
        let write = try XCTUnwrap(ran.calls.requests.last { $0.action == "edit_object" })
        XCTAssertEqual(write.args["rows"] as? [[String]], [["e", "f"]])
        XCTAssertEqual(write.args["at"] as? Int, 1)
        let file = try XCTUnwrap(ran.result?["tableBackup"] as? String)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file)))
        XCTAssertEqual((saved as? [String: Any])?["rows"] as? [[String]], [["a", "b"], ["c", "d"]])
    }

    func testAnInsertStagesBase64AndRemovesItAfterwards() async throws {
        let ran = await run(
            ["op": "insert_attachment", "base64": Data("hello".utf8).base64EncodedString(), "filename": "hi.txt"],
            states: [rows(row("A1")), rows(row("A1"), row("N1"))],
            plan: ["op": "insert_attachment", "file": "hi.txt"]
        )
        XCTAssertNil(ran.error)
        let write = try XCTUnwrap(ran.calls.requests.last { $0.action == "edit_object" })
        let path = try XCTUnwrap(write.args["path"] as? String)
        XCTAssertTrue(path.hasSuffix("/hi.txt"))
        XCTAssertNil(write.args["paragraph"])
        // The staged copy is gone once the call is over. (A path goes through NotesAttachmentFolder.resolveExisting,
        // which NotesOrganizeTests covers.)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testConfirmLetsTheDeletedAttachmentGoAndReportsAnUnreadableCheck() async throws {
        let backups = FileManager.default.temporaryDirectory.appendingPathComponent("confirm-\(UUID().uuidString)")
        let snapshot = NotesAttachmentSnapshot(
            scriptID: id,
            rows: [row("A1"), row("B2")],
            backup: backups.appendingPathComponent("x.json")
        )
        let gone = NotesAttachmentGuard(
            reader: Reader([rows(row("B2"))]),
            backups: NotesAttachmentBackupStore(root: backups),
            delays: [.zero]
        )
        let settled = try await gone.confirm(snapshot, removing: ["A1"], title: "T", action: "a", repair: nil)
        XCTAssertEqual(settled, .init(repairs: 0, warning: nil))
        let unreadable = NotesAttachmentGuard(
            reader: Reader([]),
            backups: NotesAttachmentBackupStore(root: backups),
            delays: [.zero]
        )
        let unchecked = try await unreadable.confirm(snapshot, removing: [], title: "T", action: "a", repair: nil)
        XCTAssertNotNil(unchecked.warning)
        do {
            _ = try await gone.confirm(snapshot, removing: [], title: "T", action: "a", repair: nil)
            XCTFail("expected a loss")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("A1.jpg is missing"), error.localizedDescription)
        }
    }

    // MARK: - Drawings and prune

    private func parseDrawing(_ edit: [String: Any], dryRun: Bool) throws -> NotesEdit.Parsed {
        var args: [String: Any] = ["id": id, "edits": [edit], "dryRun": dryRun]
        if !dryRun { args["expectedContentHash"] = "abc" }
        return try NotesEdit.parse(args)
    }

    private func drawingCode(_ edit: [String: Any], dryRun: Bool = true) -> String? {
        do {
            _ = try parseDrawing(edit, dryRun: dryRun)
            return nil
        } catch { return (error as? NotesPrivate.Failure)?.code }
    }

    private func strokeSpec(width: Double = 5, ink: String = "com.apple.ink.pencil") -> [String: Any] {
        [
            "inkType": ink,
            "color": ["red": 0, "green": 0, "blue": 0, "alpha": 1],
            "width": width,
            "points": [["x": 0, "y": 0], ["x": 10, "y": 0]],
        ]
    }

    private let safeLineSVG =
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"50\">"
        + "<path d=\"M10 10 L90 40\" stroke=\"#000\" stroke-width=\"2\" stroke-linecap=\"round\" "
        + "stroke-linejoin=\"round\" fill=\"none\"/></svg>"

    func testInsertDrawingParsesAStrokeObjectAndWidensThinOnes() throws {
        let parsed = try parseDrawing(
            ["op": "insert_drawing", "drawing": ["strokes": [strokeSpec(width: 1, ink: "com.apple.ink.pen")]]],
            dryRun: true
        )
        XCTAssertEqual(
            parsed.objectEdit,
            .insertDrawing(
                strokes: [
                    NotesEdit.DrawingStroke(
                        inkType: "com.apple.ink.pen",
                        color: NotesEdit.DrawingColor(red: 0, green: 0, blue: 0, alpha: 1),
                        width: 2.5,
                        points: [NotesEdit.DrawingPoint(x: 0, y: 0), NotesEdit.DrawingPoint(x: 10, y: 0)]
                    )
                ],
                shapeCount: 0,
                widenedStrokes: 1,
                svgAnalysis: nil
            )
        )
        // A pencil stroke sized 1 paints at that size (only pen, monoline and
        // fountain pen are raised), so nothing is widened.
        let pencil = try parseDrawing(
            ["op": "insert_drawing", "drawing": ["strokes": [strokeSpec(width: 1)]]],
            dryRun: true
        )
        guard case .insertDrawing(_, _, let widened, _) = try XCTUnwrap(pencil.objectEdit) else {
            return XCTFail("expected an insert_drawing edit")
        }
        XCTAssertEqual(widened, 0)
    }

    func testInsertDrawingConvertsShapesToStrokesAndRefusesBadDrawings() throws {
        let parsed = try parseDrawing(
            [
                "op": "insert_drawing",
                "drawing": [
                    "shapes": [
                        [
                            "shape": "rectangle", "frame": [0, 0, 20, 10],
                            "strokeColor": ["red": 255, "green": 0, "blue": 0, "alpha": 1],
                        ]
                    ]
                ],
            ],
            dryRun: true
        )
        guard case .insertDrawing(let strokes, let shapeCount, _, _) = try XCTUnwrap(parsed.objectEdit) else {
            return XCTFail("expected an insert_drawing edit")
        }
        XCTAssertEqual(shapeCount, 1)
        XCTAssertEqual(strokes.count, 1)
        XCTAssertEqual(strokes.first?.inkType, "com.apple.ink.monoline")
        // The default shape line width (2, a painted width) sizes to 3.
        XCTAssertEqual(strokes.first?.width, 3)
        XCTAssertEqual(strokes.first?.color.red, 255)
        XCTAssertGreaterThan(strokes.first?.points.count ?? 0, 4)

        XCTAssertEqual(
            drawingCode(["op": "insert_drawing", "svg": safeLineSVG, "drawing": ["strokes": [strokeSpec()]]]),
            "invalid_arguments"
        )
        XCTAssertEqual(drawingCode(["op": "insert_drawing"]), "invalid_arguments")
        XCTAssertEqual(
            drawingCode([
                "op": "insert_drawing", "drawing": ["strokes": [strokeSpec()]], "allow_svg_loss": ["drop-content"],
            ]),
            "invalid_arguments"
        )
        XCTAssertEqual(drawingCode(["op": "insert_drawing", "drawing": [String: Any]()]), "invalid_drawing")
        var badInk = strokeSpec()
        badInk["inkType"] = "com.apple.ink.chalk"
        XCTAssertEqual(drawingCode(["op": "insert_drawing", "drawing": ["strokes": [badInk]]]), "invalid_drawing")
        XCTAssertEqual(
            drawingCode([
                "op": "insert_drawing", "drawing": ["shapes": [["shape": "hexagon", "frame": [0, 0, 1, 1]]]],
            ]),
            "invalid_drawing"
        )
        XCTAssertEqual(
            drawingCode([
                "op": "insert_drawing",
                "drawing": ["shapes": [["shape": "ellipse", "frame": [0, 0, 1, 1], "sides": 4]]],
            ]),
            "invalid_drawing"
        )
        // Coordinates past the supported range refuse in validation: turning
        // them into segment counts used to trap (Int overflow) at parse time,
        // before any writes gate could refuse the call.
        XCTAssertEqual(
            drawingCode([
                "op": "insert_drawing",
                "drawing": ["shapes": [["shape": "rectangle", "frame": [0, 0, 1e200, 10]]]],
            ]),
            "invalid_drawing"
        )
        // Valid line endpoints pass validation; out-of-range endpoints fail.
        XCTAssertNil(
            drawingCode([
                "op": "insert_drawing",
                "drawing": [
                    "shapes": [
                        ["shape": "line", "frame": [0, 0, 10, 10], "lineStart": [0, 0], "lineEnd": [10, 10]]
                    ]
                ],
            ])
        )
        XCTAssertEqual(
            drawingCode([
                "op": "insert_drawing",
                "drawing": [
                    "shapes": [
                        ["shape": "line", "frame": [0, 0, 10, 10], "lineStart": [0, 0], "lineEnd": [1e200, 0]]
                    ]
                ],
            ]),
            "invalid_drawing"
        )
        XCTAssertEqual(drawingCode(["op": "insert_drawing", "svg": "  "]), "invalid_svg")
    }

    func testSVGTinyDashPatternRefusesOverTheWorkLimitInsteadOfTrapping() {
        // A 1e-250 dash over a 1e6-long path projects ~1e256 cycles: the
        // count conversion now refuses in the Double domain instead of
        // trapping in Int(ceil(...)) at parse time.
        let svg =
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"50\">"
            + "<path d=\"M0 0 L1000000 0\" stroke=\"#000000\" stroke-width=\"2\" stroke-linecap=\"round\" "
            + "stroke-linejoin=\"round\" fill=\"none\" stroke-dasharray=\"1e-250\"/></svg>"
        XCTAssertEqual(
            drawingCode(["op": "insert_drawing", "svg": svg]),
            "svg_complexity_limit"
        )
    }

    func testSVGLineArtIsSafeAndItsApplyNeedsThePreviewDigest() throws {
        let preview = try parseDrawing(["op": "insert_drawing", "svg": safeLineSVG], dryRun: true)
        guard case .insertDrawing(let strokes, let shapeCount, _, let analysis) = try XCTUnwrap(preview.objectEdit),
            let analysis
        else {
            return XCTFail("expected an insert_drawing edit with an analysis")
        }
        XCTAssertEqual(shapeCount, 0)
        XCTAssertEqual(analysis.classification, "safe")
        XCTAssertEqual(analysis.requiredLosses, [String]())
        XCTAssertTrue(analysis.importable)
        XCTAssertTrue(analysis.digest.hasPrefix("sha256:"))
        XCTAssertEqual(strokes.count, 1)
        // The painted width 2 becomes the monoline size that paints it: 3.
        XCTAssertEqual(strokes.first?.width, 3)
        XCTAssertEqual(strokes.first?.points.map { [$0.x, $0.y] }, [[10, 10], [90, 40]])

        let again = try parseDrawing(["op": "insert_drawing", "svg": safeLineSVG], dryRun: true)
        guard case .insertDrawing(_, _, _, let againAnalysis) = try XCTUnwrap(again.objectEdit) else {
            return XCTFail("expected an insert_drawing edit")
        }
        XCTAssertEqual(againAnalysis?.digest, analysis.digest)

        XCTAssertEqual(
            drawingCode(["op": "insert_drawing", "svg": safeLineSVG], dryRun: false),
            "svg_analysis_required"
        )
        XCTAssertEqual(
            drawingCode(
                ["op": "insert_drawing", "svg": safeLineSVG, "svg_analysis_digest": "sha256:nope"],
                dryRun: false
            ),
            "svg_analysis_conflict"
        )
        XCTAssertNil(
            drawingCode(
                ["op": "insert_drawing", "svg": safeLineSVG, "svg_analysis_digest": analysis.digest],
                dryRun: false
            )
        )
        XCTAssertEqual(
            drawingCode([
                "op": "insert_drawing", "svg": safeLineSVG, "allow_svg_loss": ["drop-content"],
                "svg_analysis_digest": analysis.digest,
            ]),
            "svg_lossy_import_refused"
        )
    }

    func testSVGFillsAndDroppedContentAreLossesThePreviewMustBind() throws {
        let filled =
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"40\">"
            + "<rect x=\"0\" y=\"0\" width=\"40\" height=\"40\" fill=\"#f00\" stroke=\"none\"/></svg>"
        let analyzed = try NotesEdit.analyzeSVG(filled)
        XCTAssertEqual(analyzed.analysis.requiredLosses, ["paint-approximation"])
        XCTAssertEqual(analyzed.analysis.classification, "lossy")
        XCTAssertFalse(analyzed.strokes.isEmpty)
        XCTAssertEqual(drawingCode(["op": "insert_drawing", "svg": filled]), "svg_lossy_import_refused")
        XCTAssertEqual(
            drawingCode([
                "op": "insert_drawing", "svg": filled, "allow_svg_loss": ["geometry-approximation"],
                "svg_analysis_digest": analyzed.analysis.digest,
            ]),
            "svg_lossy_import_refused"
        )
        let accepted = try parseDrawing(
            [
                "op": "insert_drawing", "svg": filled, "allow_svg_loss": ["paint-approximation"],
                "svg_analysis_digest": analyzed.analysis.digest,
            ],
            dryRun: true
        )
        guard case .insertDrawing(_, _, _, let analysis) = try XCTUnwrap(accepted.objectEdit) else {
            return XCTFail("expected an insert_drawing edit")
        }
        XCTAssertEqual(analysis?.acceptedLosses, ["paint-approximation"])

        let withText =
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"50\">"
            + "<path d=\"M10 10 L20 20\" stroke=\"#000\" stroke-linecap=\"round\" stroke-linejoin=\"round\" fill=\"none\"/>"
            + "<text x=\"1\" y=\"2\">Hi</text></svg>"
        let dropped = try NotesEdit.analyzeSVG(withText)
        XCTAssertEqual(dropped.analysis.requiredLosses, ["drop-content"])
        XCTAssertEqual(dropped.analysis.classification, "unsupported")
        XCTAssertTrue(dropped.analysis.importable)

        let textOnly =
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"><text x=\"1\" y=\"2\">Hi</text></svg>"
        XCTAssertEqual(drawingCode(["op": "insert_drawing", "svg": textOnly]), "svg_not_importable")
    }

    func testSVGCurvesFlattenAndUnsafeSVGIsRefused() throws {
        let curve =
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"60\">"
            + "<path d=\"M10 30 C 30 50, 70 50, 90 30\" stroke=\"black\" stroke-width=\"2\" "
            + "stroke-linecap=\"round\" stroke-linejoin=\"round\" fill=\"none\"/></svg>"
        let analyzed = try NotesEdit.analyzeSVG(curve)
        XCTAssertEqual(analyzed.analysis.classification, "safe")
        XCTAssertEqual(analyzed.strokes.count, 1)
        XCTAssertGreaterThan(analyzed.strokes.first?.points.count ?? 0, 2)
        XCTAssertEqual(analyzed.strokes.first?.points.first?.x, 10)
        XCTAssertEqual(analyzed.strokes.first?.points.last?.x, 90)

        for (svg, expected) in [
            ("<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>", "unsafe_svg"),
            ("<!DOCTYPE svg><svg xmlns=\"http://www.w3.org/2000/svg\"/>", "unsafe_svg"),
            ("<svg xmlns=\"http://www.w3.org/2000/svg\" onload=\"x()\"/>", "unsafe_svg"),
            ("<svg><path", "invalid_svg"),
            ("<html></html>", "invalid_svg"),
        ] {
            XCTAssertThrowsError(try NotesEdit.analyzeSVG(svg)) { error in
                XCTAssertEqual((error as? NotesPrivate.Failure)?.code, expected, svg)
            }
        }
    }

    func testPruneTableParsesBothSpellingsAndNeedsTwoDifferentTables() throws {
        let visible = "0A1B2C3D-0000-4000-8000-00000000B2B2"
        XCTAssertEqual(
            try parseDrawing(
                ["op": "prune_table", "orphan_attachment": attachment, "visible_table": visible],
                dryRun: true
            ).objectEdit,
            .pruneTable(orphan: attachment, visible: visible)
        )
        XCTAssertEqual(
            try parseDrawing(
                ["op": "prune_table", "orphanAttachment": attachment, "visibleTable": visible],
                dryRun: true
            ).objectEdit,
            .pruneTable(orphan: attachment, visible: visible)
        )
        XCTAssertEqual(
            drawingCode(["op": "prune_table", "orphan_attachment": attachment, "visible_table": attachment]),
            "invalid_arguments"
        )
        XCTAssertEqual(drawingCode(["op": "prune_table", "orphan_attachment": attachment]), "invalid_arguments")
        XCTAssertEqual(
            drawingCode(["op": "prune_table", "orphan_attachment": "nope", "visible_table": visible]),
            "invalid_attachment"
        )
    }

    func testEditRevisionRoundTripsPruneAndDrawingDigests() throws {
        let prune = NotesEdit.PruneDigests(revision: "r", body: "b", snapshot: "s", visible: "v", orphan: "o")
        let revision = NotesEdit.EditRevision(note: "n", folder: "f", hash: "h", prune: prune, drawing: "d")
        XCTAssertEqual(try NotesEdit.decodeEditRevision(NotesEdit.encodeEditRevision(revision)), revision)
        let plain = NotesEdit.EditRevision(note: "n", folder: "f", hash: "h", table: "t")
        XCTAssertEqual(try NotesEdit.decodeEditRevision(NotesEdit.encodeEditRevision(plain)), plain)
        XCTAssertThrowsError(try NotesEdit.decodeEditRevision("table-prune-v1:r|b|s|v|o"))
    }

    func testADrawingDryRunMintsARevisionBindingTheDrawing() async throws {
        let ran = await run(
            ["op": "insert_drawing", "drawing": ["strokes": [strokeSpec(width: 1, ink: "com.apple.ink.pen")]]],
            dryRun: true,
            states: [rows(row("A1"))],
            plan: ["op": "insert_drawing", "strokeCount": 1]
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_object"])
        let request = try XCTUnwrap(ran.calls.requests.last)
        XCTAssertEqual(request.args["dryRun"] as? Bool, true)
        XCTAssertEqual(ran.result?["widenedStrokes"] as? Int, 1)
        let token = try XCTUnwrap(ran.result?["revisionBefore"] as? String)
        XCTAssertNotNil(try NotesEdit.decodeEditRevision(token).drawing)

        let svgRan = await run(
            ["op": "insert_drawing", "svg": safeLineSVG],
            dryRun: true,
            states: [rows(row("A1"))],
            plan: ["op": "insert_drawing", "strokeCount": 1]
        )
        XCTAssertNil(svgRan.error)
        let receipt = svgRan.result?["svgAnalysis"] as? [String: Any]
        XCTAssertEqual(receipt?["classification"] as? String, "safe")
        XCTAssertEqual((receipt?["analysisDigest"] as? String)?.hasPrefix("sha256:"), true)
    }

    private func runPrune(arguments: [String: Any], plan: [String: Any]) async -> Ran {
        let defaults = TestDefaults.suite(named: "NotesEditPruneTests.\(UUID().uuidString)")!
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        let backups = FileManager.default.temporaryDirectory.appendingPathComponent("prune-\(UUID().uuidString)")
        let guarded = NotesAttachmentGuard(
            reader: Reader([rows(row("A1"), row("B2")), rows(row("A1"), row("B2"))]),
            backups: NotesAttachmentBackupStore(root: backups),
            delays: [.zero, .zero],
            watchDelays: [],
            trashWatchDelays: []
        )
        let calls = Calls()
        let noteID = id
        let paragraphs: [[String: Any]] = [
            ["text": "Trip", "key": "a", "style": "title", "links": 0, "uti": [String]()],
            ["text": "\u{FFFC}", "key": "b", "style": "body", "links": 0, "uti": ["com.apple.notes.table"]],
            ["text": "Pack", "key": "c", "style": "body", "links": 0, "uti": [String]()],
        ]
        do {
            let result = try await NotesPrivate.run(
                tool: "notes_edit",
                arguments: arguments,
                defaults: defaults,
                bridge: { request in
                    calls.requests.append(request)
                    switch request.action {
                    case "revision": return ["id": noteID, "revision": "r1"]
                    case "edit_snapshot":
                        return [
                            "id": noteID, "identifier": "6B2B2A52-1111-2222-3333-444455556666", "revision": "r1",
                            "dataBase64": "", "dataSHA256": "sha", "paragraphs": paragraphs, "replicas": 2,
                        ]
                    case "edit_object":
                        return request.args["dryRun"] as? Bool == true ? plan : ["verified": true, "changed": true]
                    default: return [:]
                    }
                },
                runner: NoteRunner(),
                attachmentGuard: guarded
            )
            return Ran(calls: calls, result: result, error: nil, backups: backups)
        } catch { return Ran(calls: calls, result: nil, error: error, backups: backups) }
    }

    func testAPruneDryRunMintsTheFiveDigestsAndApplyRechecksThem() async throws {
        let visible = "0A1B2C3D-0000-4000-8000-00000000B2B2"
        let edit: [String: Any] = ["op": "prune_table", "orphan_attachment": attachment, "visible_table": visible]
        let digests: [String: String] = [
            "revisionBefore": "rev1", "bodyDigest": "body1", "attachmentSnapshotDigest": "snap1",
            "visibleTableDigest": "vis1", "orphanTableDigest": "orp1",
        ]
        var plan: [String: Any] = digests
        plan["op"] = "prune_table"
        plan["attachment"] = ["identifier": attachment]
        let hash = NotesContentHash.hash(of: "Plan")

        let dry = await runPrune(
            arguments: ["id": id, "expectedContentHash": hash, "dryRun": true, "edits": [edit]],
            plan: plan
        )
        XCTAssertNil(dry.error)
        XCTAssertEqual(dry.result?["bodyDigest"] as? String, "body1")
        XCTAssertEqual(dry.result?["orphanTableDigest"] as? String, "orp1")
        let token = try XCTUnwrap(dry.result?["revisionBefore"] as? String)
        XCTAssertEqual(
            try NotesEdit.decodeEditRevision(token).prune,
            NotesEdit.PruneDigests(revision: "rev1", body: "body1", snapshot: "snap1", visible: "vis1", orphan: "orp1")
        )

        let applied = await runPrune(
            arguments: ["id": id, "revisionBefore": token, "edits": [edit]],
            plan: plan
        )
        XCTAssertNil(applied.error)
        let write = try XCTUnwrap(
            applied.calls.requests.last { $0.action == "edit_object" && $0.args["dryRun"] == nil }
        )
        XCTAssertEqual(write.args["pruneGuards"] as? [String: String], digests)
        XCTAssertEqual(write.args["orphanAttachment"] as? String, attachment)

        var changedPlan = plan
        changedPlan["visibleTableDigest"] = "vis2"
        let stale = await runPrune(
            arguments: ["id": id, "revisionBefore": token, "edits": [edit]],
            plan: changedPlan
        )
        XCTAssertEqual((stale.error as? NotesPrivate.Failure)?.code, "stale")
        XCTAssertEqual(stale.calls.requests.filter { $0.action == "edit_object" }.count, 1)
    }
}
