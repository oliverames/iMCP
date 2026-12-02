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

    func testTheCallNeedsAHashAndBetweenOneAndTwentyEdits() throws {
        let one: [String: Any] = ["op": "delete_paragraph", "paragraph": ["index": 0]]
        do {
            _ = try NotesEdit.parse(["id": id, "edits": [one]])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? NotesPrivate.Failure)?.code, "missing_expectedContentHash")
        }
        XCTAssertEqual(code([]), "invalid_edits")
        XCTAssertEqual(code(Array(repeating: one, count: 21)), "invalid_edits")
        XCTAssertEqual(try parse(Array(repeating: one, count: 20)).edits.count, 20)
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
                    "op": "insert_paragraphs", "paragraphs": [["text": "a", "style": "heading"]],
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
        // Anything that is not the boolean true is a write, as validation would refuse it anyway.
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_edit", arguments: ["dryRun": 1]))
        XCTAssertTrue(NotesPrivate.isWrite(tool: "notes_edit", arguments: ["dryRun": "true"]))
    }

    // MARK: The tool

    private func schema(_ tool: Tool) throws -> [String: Any] {
        let data = try JSONEncoder().encode(tool.inputSchema)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testTheSchemaIsAnObjectWithFlatEditsAndRequiredHash() throws {
        let defaults = suite()
        NotesWriteTools.setWritesEnabled(true, in: defaults)
        let tool = NotesPrivateTools.edit(defaults: defaults)
        let root = try schema(tool)
        XCTAssertEqual(root["type"] as? String, "object")
        XCTAssertEqual(Set(root["required"] as? [String] ?? []), ["id", "expectedContentHash", "edits"])
        XCTAssertEqual(Set((root["properties"] as? [String: Any] ?? [:]).keys), NotesEdit.allowedProperties)
        let edits = try XCTUnwrap((root["properties"] as? [String: Any])?["edits"] as? [String: Any])
        XCTAssertEqual(edits["minItems"] as? Int, 1)
        XCTAssertEqual(edits["maxItems"] as? Int, 20)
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
        XCTAssertEqual(hunks, [["location": 9, "length": 0, "afterLocation": 9, "afterLength": 6]])
        XCTAssertEqual(ran.result?["verified"] as? Bool, true)
        XCTAssertEqual(ran.result?["dryRun"] as? Bool, false)
        XCTAssertEqual(ran.result?["contentHash"] as? String, NotesContentHash.hash(of: "Plan"))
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

    // MARK: set_style

    private func restyleCall(
        edits: [[String: Any]],
        dryRun: Bool = false,
        writes: Bool = true,
        before: [String] = ["Trip", "Pack", "\u{FFFC}", "Tail"]
    ) async -> (calls: Calls, result: [String: Any]?, error: Error?) {
        let defaults = suite()
        defaults.set(true, forKey: NotesPrivate.settingKey)
        NotesWriteTools.setWritesEnabled(writes, in: defaults)
        let calls = Calls()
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
                            "paragraphs": before.map { self.entry($0) },
                        ]
                    default: return ["verified": true, "changed": true]
                    }
                },
                runner: NoteRunner(),
                editor: StubEditor(result: .failure(NotesPrivate.Failure(code: "unused", message: "unused")))
            )
            return (calls, result, nil)
        } catch { return (calls, nil, error) }
    }

    func testSetStyleParsesAnAnchorAStyleAndClearBold() throws {
        let parsed = try parse([
            ["op": "set_style", "paragraph": ["containing": "Trip"], "style": "heading", "clear_bold": true]
        ])
        XCTAssertEqual(
            parsed.restyle,
            NotesEdit.Restyle(paragraph: .containing("Trip"), style: "heading", clearBold: true)
        )
        XCTAssertTrue(parsed.edits.isEmpty)
        XCTAssertEqual(
            try parse([["op": "set_style", "paragraph": ["index": 2], "style": "dashed"]]).restyle,
            NotesEdit.Restyle(paragraph: .index(2), style: "dashed", clearBold: false)
        )
        for name in NotesEdit.paragraphStyleNames {
            XCTAssertNotNil(try parse([["op": "set_style", "paragraph": ["index": 0], "style": name]]).restyle, name)
        }
        XCTAssertEqual(code([["op": "set_style", "paragraph": ["index": 0], "style": "huge"]]), "invalid_style")
        XCTAssertEqual(code([["op": "set_style", "paragraph": ["index": 0]]]), "invalid_style")
        XCTAssertEqual(code([["op": "set_style", "style": "body"]]), "missing_paragraph")
        XCTAssertEqual(
            code([["op": "set_style", "paragraph": ["index": 0], "style": "body", "with": "x"]]),
            "unknown_property"
        )
    }

    func testSetStyleCannotBeMixedWithOtherEdits() {
        let style: [String: Any] = ["op": "set_style", "paragraph": ["index": 0], "style": "heading"]
        let text: [String: Any] = ["op": "replace_paragraph", "paragraph": ["index": 1], "with": "x"]
        XCTAssertEqual(code([style, text]), "set_style_alone")
        XCTAssertEqual(code([text, style]), "set_style_alone")
        XCTAssertEqual(code([style, style]), "set_style_alone")
    }

    func testARestyleOfAnAttachmentParagraphIsRefusedBeforeAnyWrite() async {
        let ran = await restyleCall(edits: [["op": "set_style", "paragraph": ["index": 2], "style": "heading"]])
        XCTAssertEqual((ran.error as? NotesPrivate.Failure)?.code, "edit_would_touch_attachment")
        XCTAssertFalse(ran.calls.requests.map(\.action).contains("edit_restyle"))
    }

    func testARestyleNextToAnAttachmentParagraphIsSentToTheBridgeAlone() async throws {
        let ran = await restyleCall(edits: [
            ["op": "set_style", "paragraph": ["containing": "Pack"], "style": "heading", "clear_bold": true]
        ])
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot", "edit_restyle"])
        let request = ran.calls.requests[2]
        XCTAssertEqual(request.args["paragraph"] as? Int, 1)
        XCTAssertEqual(request.args["expectedText"] as? String, "Pack")
        XCTAssertEqual(request.args["style"] as? String, "heading")
        XCTAssertEqual(request.args["clearBold"] as? Bool, true)
        XCTAssertEqual(request.args["baseDataSHA256"] as? String, "sha")
        XCTAssertEqual(request.args["expectedRevisions"] as? [String: String], [id: "r1"])
        XCTAssertEqual(
            request.args["beforeTextSHA256"] as? String,
            NotesEdit.textHash(["Trip", "Pack", "\u{FFFC}", "Tail"].map { paragraph($0) })
        )
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(request.args["replicaID"] as? String)))
        XCTAssertEqual(ran.result?["styleBefore"] as? String, "body")
        XCTAssertEqual(ran.result?["styleAfter"] as? String, "heading")
    }

    func testTitleIsForTheFirstParagraphOnlyAndClearsBold() async throws {
        let first = await restyleCall(edits: [
            ["op": "set_style", "paragraph": ["index": 0], "style": "title", "clear_bold": true]
        ])
        XCTAssertNil(first.error)
        XCTAssertEqual(first.calls.requests.last?.action, "edit_restyle")
        XCTAssertEqual(first.calls.requests.last?.args["style"] as? String, "title")
        XCTAssertEqual(first.calls.requests.last?.args["clearBold"] as? Bool, true)
        let later = await restyleCall(edits: [["op": "set_style", "paragraph": ["index": 1], "style": "title"]])
        XCTAssertEqual((later.error as? NotesPrivate.Failure)?.code, "title_not_first")
        XCTAssertFalse(later.calls.requests.map(\.action).contains("edit_restyle"))
    }

    func testARestyleDryRunWritesNothingAndNeedsNoWritePermission() async {
        let ran = await restyleCall(
            edits: [["op": "set_style", "paragraph": ["index": 0], "style": "title"]],
            dryRun: true,
            writes: false
        )
        XCTAssertNil(ran.error)
        XCTAssertEqual(ran.calls.requests.map(\.action), ["revision", "edit_snapshot"])
        XCTAssertEqual(ran.result?["changed"] as? Bool, true)
        XCTAssertEqual(ran.result?["styleAfter"] as? String, "title")
    }

    func testARestyleToTheSameStyleWritesNothingUnlessBoldIsCleared() async {
        let same = await restyleCall(edits: [["op": "set_style", "paragraph": ["index": 0], "style": "body"]])
        XCTAssertEqual(same.calls.requests.map(\.action), ["revision", "edit_snapshot"])
        XCTAssertEqual(same.result?["changed"] as? Bool, false)
        let bold = await restyleCall(edits: [
            ["op": "set_style", "paragraph": ["index": 0], "style": "body", "clear_bold": true]
        ])
        XCTAssertEqual(bold.calls.requests.last?.action, "edit_restyle")
    }

    func testARestyleNamesAMissingOrAmbiguousParagraphWithoutWriting() async {
        for (anchor, expected) in [
            (["index": 9] as [String: Any], "paragraph_not_found"), (["containing": "zzz"], "paragraph_not_found"),
            (["containing": "a"], "ambiguous_paragraph"),
        ] {
            let ran = await restyleCall(edits: [["op": "set_style", "paragraph": anchor, "style": "heading"]])
            XCTAssertEqual((ran.error as? NotesPrivate.Failure)?.code, expected)
            XCTAssertFalse(ran.calls.requests.map(\.action).contains("edit_restyle"))
        }
    }

    func testAnEditAsksTheBridgeToLinkAddressesUnlessTheCallTurnsItOff() async throws {
        let on = await call(dryRun: false, writes: true)
        XCTAssertEqual(on.calls.requests.last?.args["linkify"] as? Bool, true)
        let off = await call(dryRun: false, writes: true, extra: ["linkify": false])
        XCTAssertEqual(off.calls.requests.last?.args["linkify"] as? Bool, false)
        let bad = await call(dryRun: false, writes: true, extra: ["linkify": "no"])
        XCTAssertEqual((bad.error as? NotesPrivate.Failure)?.code, "invalid_linkify")
    }
}
