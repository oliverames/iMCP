import Foundation
import TopoText
import XCTest

final class NotesTests: XCTestCase {
    func testAFolderlessLockedFetchRowHasNoFolder() {
        let row = NotesService.folderlessLockedProperties(
            NotesLockedFolderlessNote(
                identifier: "0F3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10",
                title: "Secret",
                snippet: "a preview",
                created: Date(timeIntervalSinceReferenceDate: 0),
                modified: Date(timeIntervalSinceReferenceDate: 100),
                passwordHint: "the year"
            )
        )
        XCTAssertEqual(row["@id"]?.stringValue, "0F3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10")
        XCTAssertEqual(row["name"]?.stringValue, "Secret")
        XCTAssertEqual(row["abstract"]?.stringValue, "a preview")
        XCTAssertEqual(row["dateCreated"]?.stringValue, "2001-01-01T00:00:00Z")
        XCTAssertEqual(row["dateModified"]?.stringValue, "2001-01-01T00:01:40Z")
        XCTAssertEqual(row["passwordHint"]?.stringValue, "the year")
        XCTAssertEqual(row["isLocked"]?.boolValue, true)
        XCTAssertNil(row["isPartOf"])
        let bare = NotesService.folderlessLockedProperties(
            NotesLockedFolderlessNote(
                identifier: "X",
                title: "",
                snippet: nil,
                created: nil,
                modified: nil,
                passwordHint: nil
            )
        )
        XCTAssertEqual(bare["name"]?.stringValue, "New Note")
        XCTAssertNil(bare["abstract"])
        XCTAssertNil(bare["dateCreated"])
        XCTAssertEqual(bare["url"]?.stringValue, "notes://showNote?identifier=X")
    }

    func testATombstonedFetchRowIsMarkedTombstoned() {
        let row = NotesService.tombstonedProperties(
            NotesTombstonedNote(
                identifier: "0F3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10",
                title: "Deleted secret",
                snippet: "a preview",
                created: Date(timeIntervalSinceReferenceDate: 0),
                modified: Date(timeIntervalSinceReferenceDate: 100),
                folderTitle: "Work",
                isLocked: true
            )
        )
        XCTAssertEqual(row["@id"]?.stringValue, "0F3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10")
        XCTAssertEqual(row["name"]?.stringValue, "Deleted secret")
        XCTAssertEqual(row["abstract"]?.stringValue, "a preview")
        XCTAssertEqual(row["dateCreated"]?.stringValue, "2001-01-01T00:00:00Z")
        XCTAssertEqual(row["dateModified"]?.stringValue, "2001-01-01T00:01:40Z")
        XCTAssertEqual(row["folder"]?.stringValue, "Work")
        XCTAssertEqual(row["tombstoned"]?.boolValue, true)
        XCTAssertEqual(row["deleted"]?.boolValue, true)
        let bare = NotesService.tombstonedProperties(
            NotesTombstonedNote(
                identifier: "X",
                title: "",
                snippet: nil,
                created: nil,
                modified: nil,
                folderTitle: nil,
                isLocked: false
            )
        )
        XCTAssertEqual(bare["name"]?.stringValue, "New Note")
        XCTAssertNil(bare["abstract"])
        XCTAssertNil(bare["folder"])
        XCTAssertEqual(bare["url"]?.stringValue, "notes://showNote?identifier=X")
    }

    func testAlignedSyncFieldsCarryTheEngineSyncStatusShape() {
        // Pending wins over local activity, as the engine's sync-status ordered its states.
        let pending = NotesService.alignedSyncFields(
            total: ["uploadPending": 3, "unknown": 1],
            secondsSinceLocalChange: 1.23456
        )
        XCTAssertEqual(pending["status"]?.stringValue, "ok")
        XCTAssertEqual(pending["state"]?.stringValue, "pending")
        XCTAssertEqual(pending["pendingUpload"]?.intValue, 3)
        XCTAssertEqual(pending["unclassifiedCloudStates"]?.intValue, 1)
        XCTAssertEqual(pending["secondsSinceLocalChange"]?.doubleValue, 1.235)
        XCTAssertEqual(pending["recentLocalActivity"]?.boolValue, true)
        XCTAssertEqual(pending["uploadVerified"]?.boolValue, false)
        XCTAssertEqual(pending["downloadVerified"]?.boolValue, false)
        XCTAssertEqual(pending["warnings"]?.arrayValue?.count, 2)

        let quiet = NotesService.alignedSyncFields(
            total: ["uploadPending": 0, "unknown": 0],
            secondsSinceLocalChange: 42
        )
        XCTAssertEqual(quiet["state"]?.stringValue, "no_pending_observed")
        XCTAssertEqual(quiet["recentLocalActivity"]?.boolValue, false)
        XCTAssertTrue(quiet["warnings"]?.arrayValue?.isEmpty == true)

        let unknown = NotesService.alignedSyncFields(total: nil, secondsSinceLocalChange: nil)
        XCTAssertEqual(unknown["state"]?.stringValue, "unknown")
        XCTAssertEqual(unknown["pendingUpload"]?.intValue, 0)
        XCTAssertTrue(unknown["secondsSinceLocalChange"]?.isNull == true)
        XCTAssertTrue(unknown["recentLocalActivity"]?.isNull == true)
        XCTAssertEqual(unknown["warnings"]?.arrayValue?.count, 1)
    }

    private typealias Attachment = TopoText.Note.Attachment
    private typealias Content = TopoText.Note.Content
    private typealias Paragraph = TopoText.Note.Paragraph
    private typealias Run = TopoText.Note.TextRun

    private func attachment(_ id: String, type: String, text: String? = nil, url: String? = nil) -> Run {
        Run(
            text: "\u{FFFC}",
            attachment: Attachment(
                id: Attachment.ID(id)!,
                typeIdentifier: type,
                displayText: text,
                title: "Title \(id)",
                url: url.flatMap(URL.init(string:)),
                fileName: type == "public.jpeg" ? "\(id).jpg" : nil
            )
        )
    }

    private var sample: Content {
        let linked = Run(text: "docs", link: "https://example.com/docs")
        return Content(paragraphs: [
            Paragraph(style: .init(kind: .title), runs: [Run(text: "Trip plan")]),
            Paragraph(
                runs: [
                    Run(text: "Book "),
                    attachment("T1", type: "com.apple.notes.inlinetextattachment.hashtag", text: "#Travel"),
                    Run(text: " and "),
                    attachment("T2", type: "com.apple.notes.inlinetextattachment.hashtag", text: "#travel"),
                    Run(text: " "),
                    linked,
                ]
            ),
            Paragraph(style: .init(kind: .checklist), runs: [Run(text: "Passport")]),
            Paragraph(runs: [attachment("I1", type: "public.jpeg")]),
            Paragraph(runs: [attachment("TB", type: "com.apple.notes.table")]),
            Paragraph(runs: [attachment("W1", type: "public.url", url: "https://example.org/a")]),
        ])
    }

    func testTraitsReadTagsFeaturesWordsAndLinks() {
        let traits = NoteTraits(content: sample)
        // The tag appears twice with different case, and counts once.
        XCTAssertEqual(traits.tags, ["#Travel"])
        XCTAssertEqual(traits.features, [.attachment, .checklist, .table, .link, .image])
        XCTAssertEqual(traits.links, ["https://example.com/docs", "https://example.org/a"])
        // "Trip plan", "Book  and  docs" (tags are not words), "Passport".
        XCTAssertEqual(traits.wordCount, 2 + 3 + 1)
    }

    func testFilterAppliesEveryCondition() {
        let traits = NoteTraits(content: sample)
        // Tags come from the database's tag records, the same ones `keywords` uses.
        let tags = [TopoText.Note.Tag("#Travel")!]
        XCTAssertTrue(
            NoteFilter(tags: ["#travel"], features: [.table, .checklist]).matches(tags: tags)
        )
        XCTAssertTrue(NoteFilter(tags: ["#travel"]).matches(tags: tags))
        XCTAssertFalse(NoteFilter(tags: ["travel", "work"]).matches(tags: tags))
        XCTAssertFalse(NoteFilter(features: [.drawing]).matches(traits))
        XCTAssertTrue(NoteFilter(minimumWords: 6, maximumWords: 6).matches(traits))
        XCTAssertFalse(NoteFilter(minimumWords: 7).matches(traits))
        XCTAssertFalse(NoteFilter(maximumWords: 5).matches(traits))
        XCTAssertTrue(NoteFilter().isEmpty)
        XCTAssertFalse(NoteFilter(isPinned: true).needsContents)
        // A tag filter reads tag records, not the note's text.
        XCTAssertTrue(NoteFilter(tags: ["a"]).needsTags)
        XCTAssertFalse(NoteFilter(tags: ["a"]).needsContents)
    }

    func testFilterMatchesFlagsAndCreationRange() {
        let day = Date(timeIntervalSinceReferenceDate: 100_000)
        let filter = NoteFilter(isPinned: true, createdStart: day, createdEnd: day.addingTimeInterval(60))
        XCTAssertTrue(filter.matches(isPinned: true, isLocked: false, creationDate: day))
        XCTAssertFalse(filter.matches(isPinned: false, isLocked: false, creationDate: day))
        // The end of the range is exclusive, and a note without a date can't be in a range.
        XCTAssertFalse(filter.matches(isPinned: true, isLocked: false, creationDate: day.addingTimeInterval(60)))
        XCTAssertFalse(filter.matches(isPinned: true, isLocked: false, creationDate: nil))
        XCTAssertFalse(NoteFilter(isLocked: false).matches(isPinned: false, isLocked: true, creationDate: nil))
    }

    func testFilterBySharing() {
        let shared = TopoText.Note.ID("ABC-1")!
        let own = TopoText.Note.ID("ABC-2")!
        var filter = NoteFilter()
        XCTAssertTrue(filter.matches(sharingOf: own))
        filter.isShared = true
        filter.sharedNoteIDs = [shared.description.uppercased()]
        XCTAssertFalse(filter.isEmpty)
        XCTAssertFalse(filter.needsContents)
        XCTAssertEqual([shared, own].map { filter.matches(sharingOf: $0) }, [true, false])
        filter.isShared = false
        XCTAssertEqual([shared, own].map { filter.matches(sharingOf: $0) }, [false, true])
    }

    func testFilterByQuickNote() {
        let quick = TopoText.Note.ID("ABC-1")!
        let ordinary = TopoText.Note.ID("ABC-2")!
        var filter = NoteFilter()
        XCTAssertTrue(filter.isEmpty)
        XCTAssertTrue(filter.matches(quickNoteOf: ordinary))
        filter.isQuickNote = true
        filter.quickNoteIDs = [quick.description.uppercased()]
        XCTAssertFalse(filter.isEmpty)
        XCTAssertFalse(filter.needsContents)
        XCTAssertEqual([quick, ordinary].map { filter.matches(quickNoteOf: $0) }, [true, false])
        filter.isQuickNote = false
        XCTAssertEqual([quick, ordinary].map { filter.matches(quickNoteOf: $0) }, [false, true])
    }

    func testNormalizedTag() {
        XCTAssertEqual(NoteFilter.normalizedTag(" ##Groceries "), "Groceries")
        XCTAssertNil(NoteFilter.normalizedTag("#"))
    }

    func testAttachmentValuesLeaveOutInlineTextAndReportSizes() {
        let values = attachmentValues(in: sample) { $0.fileName == nil ? nil : 2_048 }.values
        XCTAssertEqual(values.count, 3)
        let image = values.compactMap(\.objectValue).first { $0["kind"] == "image" }
        XCTAssertEqual(image?["name"], "I1.jpg")
        XCTAssertEqual(image?["encodingFormat"], "public.jpeg")
        XCTAssertEqual(image?["contentSize"], .int(2_048))
        let web = values.compactMap(\.objectValue).first { $0["kind"] == "webLink" }
        XCTAssertEqual(web?["url"], "https://example.org/a")
        XCTAssertNil(web?["contentSize"])
    }

    func testLinkCardsCarryUrlAndMarkdownAppendsThem() {
        let cards = noteLinkCards(in: sample)
        XCTAssertEqual(cards.map(\.url), ["https://example.org/a"])
        let card = NoteLinkCard(
            id: "W1",
            url: "https://www.threads.com/share/x",
            title: "Ann [x] on Threads",
            summary: nil
        )
        XCTAssertEqual(
            NotesLinkCardMarkdown.appending([card], to: "# Title\n"),
            "# Title\n\n[Ann \\[x\\] on Threads](https://www.threads.com/share/x)"
        )
        // A card whose address the text already holds is not repeated.
        XCTAssertEqual(
            NotesLinkCardMarkdown.appending([card], to: "[a](https://www.threads.com/share/x)"),
            "[a](https://www.threads.com/share/x)"
        )
    }
    private func scan(_ id: String, type: String, recognized: String?) -> Run {
        Run(
            text: "\u{FFFC}",
            attachment: Attachment(id: Attachment.ID(id)!, typeIdentifier: type, recognizedText: recognized)
        )
    }

    func testRecognizedTextIsLabeledTrimmedAndOmittedWhenEmpty() {
        let image = Attachment(id: Attachment.ID("I1")!, typeIdentifier: "public.jpeg", recognizedText: "  Receipt\n")
        XCTAssertEqual(recognizedTextProperties(of: image), ["recognizedText": "Receipt"])
        for empty in [nil, "", " \n "] {
            let blank = Attachment(id: Attachment.ID("I2")!, typeIdentifier: "public.jpeg", recognizedText: empty)
            XCTAssertTrue(recognizedTextProperties(of: blank).isEmpty)
        }
    }

    func testRecognizedTextKeepsOnlyTheFirstReadingOfEachLine() {
        // As Notes stores it: each line, then its other readings indented by a tab.
        let stored =
            "pick up the dry cleaning\n\tpick up the dry c1eaning\n\tpick upthe dry cleaning\nthen the bank\n\tthen the bark"
        let image = Attachment(id: Attachment.ID("I1")!, typeIdentifier: "public.png", recognizedText: stored)
        XCTAssertEqual(
            recognizedTextProperties(of: image),
            ["recognizedText": "pick up the dry cleaning\nthen the bank"]
        )
        let onlyAlternates = Attachment(id: Attachment.ID("I2")!, recognizedText: "\tstray reading")
        XCTAssertTrue(recognizedTextProperties(of: onlyAlternates).isEmpty)
    }

    func testRecognizedTextIsCutAndFlaggedPastTheLimit() {
        let long = Attachment(id: Attachment.ID("I1")!, recognizedText: String(repeating: "a", count: 25))
        let cut = recognizedTextProperties(of: long, limit: 10)
        XCTAssertEqual(cut["recognizedText"], .string(String(repeating: "a", count: 10)))
        XCTAssertEqual(cut["recognizedTextTruncated"], true)
        let exact = recognizedTextProperties(of: long, limit: 25)
        XCTAssertNil(exact["recognizedTextTruncated"])
    }

    func testAttachmentValuesAndImageTextCarryRecognizedText() {
        let content = Content(paragraphs: [
            Paragraph(runs: [scan("I1", type: "public.jpeg", recognized: "Invoice total")]),
            Paragraph(runs: [scan("I1", type: "public.jpeg", recognized: "Invoice total")]),
            Paragraph(runs: [scan("I2", type: "public.png", recognized: nil)]),
            Paragraph(runs: [attachment("T1", type: "com.apple.notes.inlinetextattachment.hashtag", text: "#bills")]),
        ])
        let listedResult = attachmentValues(in: content) { _ in nil }
        let listed = listedResult.values.compactMap(\.objectValue)
        XCTAssertFalse(listedResult.recognizedTextTruncated)
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed[0]["recognizedText"], "Invoice total")
        XCTAssertNil(listed[1]["recognizedText"])

        let imageTextResult = imageTextValues(in: content)
        let imageText = imageTextResult.values.compactMap(\.objectValue)
        XCTAssertFalse(imageTextResult.truncated)
        XCTAssertEqual(imageText.count, 1)
        XCTAssertEqual(imageText[0]["@id"], .string("I1"))
        XCTAssertEqual(imageText[0]["kind"], "image")
        XCTAssertEqual(imageText[0]["recognizedText"], "Invoice total")
    }

    func testAttachmentsMarkedForDeletionAreLeftOutAndCounted() {
        let content = Content(paragraphs: [
            Paragraph(runs: [scan("I1", type: "public.png", recognized: nil)]),
            Paragraph(runs: [scan("I2", type: "public.png", recognized: nil)]),
        ])
        let listed = attachmentValues(in: content) { _ in nil }.values
        XCTAssertEqual(listed.count, 2)
        let (kept, omitted) = withoutMarkedAttachments(listed, markedIDs: ["I2"])
        XCTAssertEqual(omitted, 1)
        XCTAssertEqual(kept.compactMap { $0.objectValue?["@id"] }, [.string("I1")])
        // Nothing marked, or ids that match no attachment, leaves the list alone.
        XCTAssertEqual(withoutMarkedAttachments(listed, markedIDs: []).kept.count, 2)
        XCTAssertEqual(withoutMarkedAttachments(listed, markedIDs: ["OTHER"]).omitted, 0)
    }

    func testHandwritingTextIsLabeledSeparatelyFromRecognizedText() {
        let drawing = Attachment(
            id: Attachment.ID("D1")!,
            typeIdentifier: "com.apple.paper",
            recognizedText: "Sketch label",
            handwritingText: "  buy milk\n\tbuy m1lk\neggs "
        )
        XCTAssertEqual(handwritingTextProperties(of: drawing), ["handwritingText": "buy milk\neggs"])
        XCTAssertEqual(recognizedTextProperties(of: drawing), ["recognizedText": "Sketch label"])
        let blank = Attachment(id: Attachment.ID("D2")!, handwritingText: " \n")
        XCTAssertTrue(handwritingTextProperties(of: blank).isEmpty)
        let long = Attachment(id: Attachment.ID("D3")!, handwritingText: String(repeating: "a", count: 25))
        let cut = handwritingTextProperties(of: long, limit: 10)
        XCTAssertEqual(cut["handwritingText"], .string(String(repeating: "a", count: 10)))
        XCTAssertEqual(cut["handwritingTextTruncated"], true)
    }

    func testAttachmentValuesAndImageTextCarryHandwritingText() {
        let drawing = Run(
            text: "\u{FFFC}",
            attachment: Attachment(
                id: Attachment.ID("D1")!,
                typeIdentifier: "com.apple.paper",
                handwritingText: "buy milk"
            )
        )
        let content = Content(paragraphs: [Paragraph(runs: [drawing])])
        let listed = attachmentValues(in: content) { _ in nil }.values.compactMap(\.objectValue)
        XCTAssertEqual(listed[0]["handwritingText"], "buy milk")
        XCTAssertNil(listed[0]["recognizedText"])
        let imageText = imageTextValues(in: content).values.compactMap(\.objectValue)
        XCTAssertEqual(imageText.count, 1)
        XCTAssertEqual(imageText[0]["@id"], .string("D1"))
        XCTAssertEqual(imageText[0]["handwritingText"], "buy milk")
    }

    // MARK: - Where a query matched

    private var matchFixture: Content {
        Content(paragraphs: [
            Paragraph(runs: [Run(text: "Road trip")]),
            Paragraph(runs: [
                Run(text: "Pack the "),
                attachment("T1", type: "com.apple.notes.inlinetextattachment.hashtag", text: "#Café"),
            ]),
            Paragraph(runs: [scan("I1", type: "public.jpeg", recognized: "Heist payout\n\tHeist payoul")]),
        ])
    }

    func testMatchedInReportsTheTitle() {
        XCTAssertEqual(noteMatchFields(query: "road", title: "Road trip", content: nil), [.title])
        // Without readable contents only the title can be checked.
        XCTAssertEqual(noteMatchFields(query: "pack", title: "Road trip", content: nil), [])
    }

    func testMatchedInReportsTheBodyIncludingTags() {
        XCTAssertEqual(noteMatchFields(query: "pack the", title: "Trip", content: matchFixture), [.text])
        XCTAssertEqual(noteMatchFields(query: "#café", title: "Trip", content: matchFixture), [.text])
    }

    func testMatchedInReportsTextThatOnlyAnImageHolds() {
        XCTAssertEqual(noteMatchFields(query: "heist", title: "Trip", content: matchFixture), [.imageText])
        // Every reading counts, not only the first.
        XCTAssertEqual(noteMatchFields(query: "payoul", title: "Trip", content: matchFixture), [.imageText])
        // Nothing explains it: text that spans the body and the image is no field's alone.
        XCTAssertEqual(noteMatchFields(query: "café heist", title: "Trip", content: matchFixture), [])
    }

    func testMatchedInReportsHandwritingOverEveryReading() {
        let drawing = Run(
            text: "\u{FFFC}",
            attachment: Attachment(
                id: Attachment.ID("D1")!,
                typeIdentifier: "com.apple.paper",
                handwritingText: "buy milk\n\tbuy m1lk"
            )
        )
        let content = Content(paragraphs: [Paragraph(runs: [Run(text: "Groceries")]), Paragraph(runs: [drawing])])
        XCTAssertEqual(noteMatchFields(query: "milk", title: "List", content: content), [.handwriting])
        XCTAssertEqual(noteMatchFields(query: "m1lk", title: "List", content: content), [.handwriting])
        XCTAssertEqual(noteMatchFields(query: "grocer", title: "List", content: content), [.text])
        XCTAssertEqual(noteMatchFields(query: "milk", title: "Milk", content: content), [.title, .handwriting])
    }

    func testMatchedInFoldsCaseAndDiacriticsAndTrimsTheQuery() {
        XCTAssertEqual(noteMatchFields(query: "  CAFE ", title: "Trip", content: matchFixture), [.text])
        XCTAssertEqual(noteMatchFields(query: "Héist", title: "Café", content: matchFixture), [.imageText])
        XCTAssertEqual(noteMatchFields(query: "cafe", title: "Café", content: matchFixture), [.title, .text])
        XCTAssertEqual(noteMatchFields(query: " ", title: "Café", content: matchFixture), [])
    }

    func testSearchKeepsTheContentsItReadForTheReturnedNotes() throws {
        let source = FakeSource(count: 3, matchEvery: 1)
        source.contentForNotes = matchFixture
        let page = try searchNotes(
            TopoText.Note.FetchRequest(query: "x", limit: 2),
            filter: NoteFilter(features: [.image]),
            scanLimit: 100,
            contentReadLimit: 100,
            in: source
        )
        XCTAssertEqual(Set(page.contents.keys), Set(page.notes.map(\.id)))
    }

    func testWholeResultLimitCapsRecognizedTextAcrossAttachments() {
        let content = Content(paragraphs: [
            Paragraph(runs: [scan("I1", type: "public.jpeg", recognized: String(repeating: "a", count: 8))]),
            Paragraph(runs: [scan("I2", type: "public.jpeg", recognized: String(repeating: "b", count: 8))]),
            Paragraph(runs: [scan("I3", type: "public.jpeg", recognized: String(repeating: "c", count: 8))]),
        ])

        let imageText = imageTextValues(in: content, limit: 10, totalLimit: 12)
        XCTAssertTrue(imageText.truncated)
        let imageObjects = imageText.values.compactMap(\.objectValue)
        XCTAssertEqual(imageObjects.count, 2)
        XCTAssertEqual(imageObjects[0]["recognizedText"], .string(String(repeating: "a", count: 8)))
        XCTAssertNil(imageObjects[0]["recognizedTextTruncated"])
        XCTAssertEqual(imageObjects[1]["recognizedText"], .string(String(repeating: "b", count: 4)))
        XCTAssertEqual(imageObjects[1]["recognizedTextTruncated"], true)

        let attachments = attachmentValues(in: content, recognizedTextLimit: 10, recognizedTextTotalLimit: 12) { _ in
            nil
        }
        XCTAssertTrue(attachments.recognizedTextTruncated)
        let attachmentObjects = attachments.values.compactMap(\.objectValue)
        // Every attachment stays in the list; only the text past the total limit is left out.
        XCTAssertEqual(attachmentObjects.count, 3)
        XCTAssertEqual(attachmentObjects[0]["recognizedText"], .string(String(repeating: "a", count: 8)))
        XCTAssertEqual(attachmentObjects[1]["recognizedText"], .string(String(repeating: "b", count: 4)))
        XCTAssertEqual(attachmentObjects[1]["recognizedTextTruncated"], true)
        XCTAssertNil(attachmentObjects[2]["recognizedText"])
    }

    func testWholeResultLimitFlagsOnlyWhenTextIsLeftOut() {
        let exact = Content(paragraphs: [
            Paragraph(runs: [scan("I1", type: "public.jpeg", recognized: String(repeating: "a", count: 6))]),
            Paragraph(runs: [scan("I2", type: "public.jpeg", recognized: String(repeating: "b", count: 6))]),
            Paragraph(runs: [scan("I3", type: "public.png", recognized: nil)]),
        ])
        XCTAssertFalse(imageTextValues(in: exact, limit: 10, totalLimit: 12).truncated)
        XCTAssertFalse(
            attachmentValues(in: exact, recognizedTextLimit: 10, recognizedTextTotalLimit: 12) { _ in nil }
                .recognizedTextTruncated
        )

        let overflow = Content(paragraphs: [
            Paragraph(runs: [scan("I1", type: "public.jpeg", recognized: String(repeating: "a", count: 6))]),
            Paragraph(runs: [scan("I2", type: "public.jpeg", recognized: String(repeating: "b", count: 6))]),
            Paragraph(runs: [scan("I3", type: "public.png", recognized: "left out")]),
        ])
        let imageOverflow = imageTextValues(in: overflow, limit: 10, totalLimit: 12)
        XCTAssertTrue(imageOverflow.truncated)
        XCTAssertEqual(imageOverflow.values.count, 2)
        let attachmentOverflow = attachmentValues(
            in: overflow,
            recognizedTextLimit: 10,
            recognizedTextTotalLimit: 12
        ) { _ in nil }
        XCTAssertTrue(attachmentOverflow.recognizedTextTruncated)
        XCTAssertEqual(attachmentOverflow.values.count, 3)
        XCTAssertNil(attachmentOverflow.values[2].objectValue?["recognizedText"])

        // Cutting one attachment at the per-attachment limit does not flag the whole-result limit.
        let singleLong = Content(paragraphs: [
            Paragraph(runs: [scan("I1", type: "public.jpeg", recognized: String(repeating: "a", count: 15))])
        ])
        let singleResult = imageTextValues(in: singleLong, limit: 10, totalLimit: 20)
        XCTAssertFalse(singleResult.truncated)
        XCTAssertEqual(singleResult.values[0].objectValue?["recognizedTextTruncated"], true)
    }

    func testFolderPathStopsAtUnknownParentsAndLoops() {
        let a = TopoText.Folder.ID("A")!
        let b = TopoText.Folder.ID("B")!
        let c = TopoText.Folder.ID("C")!
        let nodes = [
            FolderNode(id: a, name: "Work", parentID: nil),
            FolderNode(id: b, name: "Plans", parentID: a),
            FolderNode(id: c, name: "Orphan", parentID: TopoText.Folder.ID("missing")!),
        ]
        XCTAssertEqual(folderPath(of: b, in: nodes), "Work/Plans")
        XCTAssertEqual(folderPath(of: c, in: nodes), "Orphan")
        XCTAssertNil(folderPath(of: TopoText.Folder.ID("Z")!, in: nodes))
        let loop = [FolderNode(id: a, name: "A", parentID: b), FolderNode(id: b, name: "B", parentID: a)]
        XCTAssertEqual(folderPath(of: a, in: loop), "B/A")
    }

    func testFoldersDeletedIntoRecentlyDeletedAreFoundAtAnyDepth() {
        let work = TopoText.Folder.ID("W")!
        let trash = TopoText.Folder.ID("T")!
        let gone = TopoText.Folder.ID("G")!
        let deeper = TopoText.Folder.ID("D")!
        let loopA = TopoText.Folder.ID("LA")!
        let loopB = TopoText.Folder.ID("LB")!
        let nodes = [
            FolderNode(id: work, name: "Work", parentID: nil),
            FolderNode(id: trash, name: "Recently Deleted", parentID: nil, isRecentlyDeleted: true),
            FolderNode(id: gone, name: "Old", parentID: trash),
            FolderNode(id: deeper, name: "Older", parentID: gone),
            FolderNode(id: loopA, name: "A", parentID: loopB),
            FolderNode(id: loopB, name: "B", parentID: loopA),
        ]
        XCTAssertEqual(foldersInRecentlyDeleted(nodes), [gone, deeper])
        XCTAssertEqual(foldersInRecentlyDeleted([]), [])
    }

    func testStatisticsCountRecentlyDeletedApart() {
        var statistics = NoteStatistics()
        let early = Date(timeIntervalSinceReferenceDate: 1_000)
        let late = Date(timeIntervalSinceReferenceDate: 9_000)
        statistics.add(
            isPinned: true,
            isLocked: false,
            isRecentlyDeleted: false,
            account: "iCloud",
            modificationDate: late
        )
        statistics.add(
            isPinned: false,
            isLocked: true,
            isRecentlyDeleted: false,
            account: "iCloud",
            modificationDate: early
        )
        statistics.add(
            isPinned: true,
            isLocked: false,
            isRecentlyDeleted: true,
            account: "iCloud",
            modificationDate: nil
        )
        let object = statistics.value.objectValue
        XCTAssertEqual(object?["numberOfItems"], .int(2))
        XCTAssertEqual(object?["numberOfPinnedItems"], .int(1))
        XCTAssertEqual(object?["numberOfLockedItems"], .int(1))
        XCTAssertEqual(object?["numberOfRecentlyDeletedItems"], .int(1))
        XCTAssertEqual(object?["numberOfItemsByAccount"]?.objectValue?["iCloud"], .int(2))
        XCTAssertEqual(object?["oldestDateModified"], .string(early.formatted(.iso8601)))
        XCTAssertNil(object?["description"])
    }

    func testNoteURLUsesTheIdentifier() {
        XCTAssertEqual(
            noteURL(for: TopoText.Note.ID("ABC-123")!),
            "notes://showNote?identifier=ABC-123"
        )
    }

    // MARK: - Search

    private struct FakeNote: FilterableNote {
        var id: TopoText.Note.ID
        var isPinned = false
        var isLocked = false
        var creationDate: Date?
    }

    /// Notes numbered 0..<count, newest first. Every `matchEvery`th note matches the text query.
    /// An unreadable note is reported as unreadable and matches only if its number does,
    /// as a note whose text can't be read can't match a text query.
    private final class FakeSource: NoteSearchSource {
        let count: Int
        let matchEvery: Int
        var unreadable: Set<Int> = []
        var tagsAvailable = true
        var contentForNotes: TopoText.Note.Content?
        var requests: [TopoText.Note.FetchRequest] = []
        var scanned = 0

        init(count: Int, matchEvery: Int) {
            self.count = count
            self.matchEvery = matchEvery
        }

        private func position(of cursor: TopoText.Note.FetchRequest.Cursor?) -> Int {
            guard let cursor else { return 0 }
            return Int(cursor.description.split(separator: ":")[2])!
        }

        func search(_ request: TopoText.Note.FetchRequest) throws -> SearchPage<FakeNote> {
            requests.append(request)
            var index = position(of: request.cursor)
            var notes: [FakeNote] = []
            var ids: [TopoText.Note.ID] = []
            var examined = 0
            while index < count, examined < request.scanLimit, notes.count < request.limit {
                examined += 1
                if unreadable.contains(index) { ids.append(.init("N\(index)")!) }
                if index % matchEvery == 0 {
                    notes.append(FakeNote(id: .init("N\(index)")!))
                }
                index += 1
            }
            scanned += examined
            return SearchPage(
                notes: notes,
                nextCursor: index < count ? .init("s:1:\(index)") : nil,
                scannedNoteCount: examined,
                unreadableNoteIDs: ids
            )
        }

        func tags(for ids: [TopoText.Note.ID]) throws -> [TopoText.Note.ID: [TopoText.Note.Tag]]? {
            tagsAvailable ? [:] : nil
        }

        func content(for id: TopoText.Note.ID) throws -> TopoText.Note.Content {
            if let contentForNotes { return contentForNotes }
            throw NotesError.noteNotFound(id)
        }
    }

    func testSearchNeverScansPastTheBudgetWithASparseFilter() throws {
        // Matches are sparse and the filter rejects them all, so the search keeps asking for more.
        let source = FakeSource(count: 20_000, matchEvery: 300)
        let request = TopoText.Note.FetchRequest(query: "x", limit: 30)
        let page = try searchNotes(
            request,
            filter: NoteFilter(isPinned: true),
            scanLimit: 2_500,
            contentReadLimit: 500,
            in: source
        )
        XCTAssertLessThanOrEqual(source.scanned, 2_500)
        XCTAssertEqual(page.stoppedEarly, .metadataScan)
        XCTAssertNotNil(page.nextCursor)
    }

    func testSearchKeepsUnreadableNotesOnceWhetherOrNotTheyMatch() throws {
        // N0 matches and N3 doesn't; both are reported, and only N0 is returned.
        let source = FakeSource(count: 10, matchEvery: 1_000)
        source.unreadable = [0, 3]
        let page = try searchNotes(
            TopoText.Note.FetchRequest(query: "x", limit: 10),
            filter: NoteFilter(),
            scanLimit: 100,
            contentReadLimit: 500,
            in: source
        )
        XCTAssertEqual(page.unreadableNoteIDs.map(\.description), ["N0", "N3"])
        XCTAssertEqual(page.notes.map(\.id.description), ["N0"])
    }

    func testSearchReportsAnUnreadableNoteOnceWhenItsContentsAreNeeded() throws {
        let source = FakeSource(count: 10, matchEvery: 1_000)
        source.unreadable = [0]
        // The filter needs contents, and the fake can't supply them, so N0 is
        // unreadable both in the search and when its contents are read.
        let page = try searchNotes(
            TopoText.Note.FetchRequest(query: "x", limit: 10),
            filter: NoteFilter(minimumWords: 1),
            scanLimit: 100,
            contentReadLimit: 500,
            in: source
        )
        XCTAssertEqual(page.unreadableNoteIDs.map(\.description), ["N0"])
        XCTAssertTrue(page.notes.isEmpty)
    }

    func testSearchCarriesTheCursorOfThePage() throws {
        let source = FakeSource(count: 100, matchEvery: 1)
        let page = try searchNotes(
            TopoText.Note.FetchRequest(limit: 5),
            filter: NoteFilter(),
            scanLimit: 2_000,
            contentReadLimit: 500,
            in: source
        )
        XCTAssertEqual(page.notes.count, 5)
        XCTAssertEqual(page.nextCursor?.description, "s:1.0:5")
        let next = try searchNotes(
            TopoText.Note.FetchRequest(limit: 5, cursor: page.nextCursor),
            filter: NoteFilter(),
            scanLimit: 2_000,
            contentReadLimit: 500,
            in: source
        )
        XCTAssertEqual(next.notes.first?.id.description, "N5")
    }

    func testTagFilterFailsWhenTagRecordsCannotBeRead() {
        let source = FakeSource(count: 10, matchEvery: 1)
        source.tagsAvailable = false
        XCTAssertThrowsError(
            try searchNotes(
                TopoText.Note.FetchRequest(limit: 5),
                filter: NoteFilter(tags: ["a"]),
                scanLimit: 100,
                contentReadLimit: 500,
                in: source
            )
        ) { XCTAssertTrue($0 is NoteTagsUnavailableError) }
    }

    // MARK: - Tier 1 native coverage (engines#10)

    private func textTerm(_ field: String, _ value: String) -> BooleanNoteQuery {
        .term(BooleanNoteTerm(field: field, op: "contains", value: .text(value)))
    }

    private func dayDate(_ year: Int, _ month: Int, _ day: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day))!
    }

    func testBooleanQueryPrecedenceAndGrouping() throws {
        XCTAssertEqual(
            try parseBooleanNoteQuery("alpha OR beta gamma"),
            .or(textTerm("text", "alpha"), .and(textTerm("text", "beta"), textTerm("text", "gamma")))
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("alpha beta"),
            .and(textTerm("text", "alpha"), textTerm("text", "beta"))
        )
        XCTAssertEqual(try parseBooleanNoteQuery("NOT alpha"), .not(textTerm("text", "alpha")))
        XCTAssertEqual(try parseBooleanNoteQuery("-alpha"), .not(textTerm("text", "alpha")))
        XCTAssertEqual(
            try parseBooleanNoteQuery("(alpha OR beta) gamma"),
            .and(.or(textTerm("text", "alpha"), textTerm("text", "beta")), textTerm("text", "gamma"))
        )
    }

    func testBooleanQueryFieldsFacetsAndLiterals() throws {
        XCTAssertEqual(try parseBooleanNoteQuery("title:Trip"), textTerm("title", "Trip"))
        XCTAssertEqual(
            try parseBooleanNoteQuery("folder:\"Work Notes\""),
            .term(BooleanNoteTerm(field: "folder", op: "eq", value: .text("Work Notes")))
        )
        XCTAssertEqual(try parseBooleanNoteQuery("\"has: 3\""), textTerm("text", "has: 3"))
        XCTAssertEqual(
            try parseBooleanNoteQuery("https://example.com"),
            textTerm("text", "https://example.com")
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("pinned"),
            .term(BooleanNoteTerm(field: "pinned", op: "bool", value: .bool(true)))
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("pinned:false"),
            .term(BooleanNoteTerm(field: "pinned", op: "bool", value: .bool(false)))
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("tag:#Travel"),
            .term(BooleanNoteTerm(field: "tag", op: "eq", value: .text("Travel")))
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("has:image"),
            .term(BooleanNoteTerm(field: "has_image", op: "bool", value: .bool(true)))
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("checklist:done"),
            .term(BooleanNoteTerm(field: "checklist_done", op: "bool", value: .bool(true)))
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("words:>250"),
            .term(BooleanNoteTerm(field: "words", op: ">", value: .int(250)))
        )
        XCTAssertTrue(try parseBooleanNoteQuery("tag:x OR has:image").usesField("tag"))
        XCTAssertFalse(try parseBooleanNoteQuery("tag:x OR has:image").usesField("words"))
    }

    func testBooleanQueryRefusesMalformedQueries() {
        for (query, message) in [
            ("", "empty query"),
            ("(alpha", "missing closing parenthesis"),
            ("alpha)", "unexpected token: ')'"),
            ("\"unterminated", "unterminated quoted string"),
            (
                "has:bogus",
                "unknown facet has:'bogus'; choose from attachment, audio, checklist, drawing, image, "
                    + "link, map, pdf, scan, table, url, video"
            ),
            ("checklist:maybe", "unknown checklist state 'maybe'; choose from done, open"),
            ("pinned:maybe", "invalid boolean value 'maybe' (use true/false)"),
            ("words:>x", "invalid number filter '>x'; use e.g. words:>250"),
            ("created:2025-13-01", "invalid date '2025-13-01'; use YYYY-MM-DD"),
        ] {
            XCTAssertThrowsError(try parseBooleanNoteQuery(query), query) { error in
                XCTAssertEqual((error as? NotesSearchQueryError)?.message, message, query)
            }
        }
    }

    func testBooleanDateSpans() throws {
        XCTAssertEqual(
            try parseBooleanNoteQuery("created:2025"),
            .and(
                .term(BooleanNoteTerm(field: "created", op: ">=", value: .day(dayDate(2025, 1, 1)))),
                .term(BooleanNoteTerm(field: "created", op: "<", value: .day(dayDate(2026, 1, 1))))
            )
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("created:>2025"),
            .term(BooleanNoteTerm(field: "created", op: ">=", value: .day(dayDate(2026, 1, 1))))
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("modified:<=2025-03"),
            .term(BooleanNoteTerm(field: "modified", op: "<", value: .day(dayDate(2025, 4, 1))))
        )
        XCTAssertEqual(
            try parseBooleanNoteQuery("modified:2025-03-15"),
            .term(BooleanNoteTerm(field: "modified", op: "=", value: .day(dayDate(2025, 3, 15))))
        )
    }

    func testBooleanEvaluatorAgainstOneNote() throws {
        var view = BooleanNoteView()
        view.title = "Trip Plan"
        view.body = "Book the flights and hotel"
        view.folder = "Personal"
        view.folderIdentifier = "FOLDER-UUID-1"
        view.account = "iCloud"
        view.accountIdentifier = "ACC-1"
        view.tags = ["#Travel", "work"]
        view.pinned = true
        view.hasLink = true
        view.attachmentKinds = ["image"]
        view.checklistOpen = true
        view.words = 42
        view.created = Calendar.current.date(
            from: DateComponents(year: 2025, month: 3, day: 15, hour: 12)
        )
        view.modified = Calendar.current.date(
            from: DateComponents(year: 2026, month: 1, day: 2, hour: 9)
        )
        func matches(_ query: String) throws -> Bool {
            try parseBooleanNoteQuery(query).evaluate(view: view)
        }
        XCTAssertTrue(try matches("trip"))
        XCTAssertTrue(try matches("body:hotel"))
        XCTAssertFalse(try matches("body:trip"))
        XCTAssertFalse(try matches("title:hotel"))
        XCTAssertTrue(try matches("folder:personal"))
        XCTAssertTrue(try matches("folder:FOLDER-UUID-1"))
        XCTAssertTrue(try matches("account:acc-1"))
        XCTAssertTrue(try matches("tag:travel"))
        XCTAssertFalse(try matches("tag:#missing"))
        XCTAssertTrue(try matches("pinned"))
        XCTAssertFalse(try matches("pinned:false"))
        XCTAssertTrue(try matches("has:image"))
        XCTAssertFalse(try matches("has:pdf"))
        XCTAssertTrue(try matches("checklist:open"))
        XCTAssertFalse(try matches("checklist:done"))
        XCTAssertTrue(try matches("words:>40"))
        XCTAssertFalse(try matches("words:>100"))
        XCTAssertTrue(try matches("created:2025-03"))
        XCTAssertTrue(try matches("created:>=2025-03-15"))
        XCTAssertFalse(try matches("created:>2025-03-15"))
        XCTAssertTrue(try matches("modified:2026"))
        XCTAssertTrue(try matches("trip OR missingword"))
        XCTAssertFalse(try matches("trip AND NOT hotel"))
        view.words = nil
        XCTAssertFalse(try matches("words:>1"))
    }

    func testHexFloatMatchesPythonFormatting() {
        for (value, text) in [
            (0.0, "0x0.0p+0"),
            (1.0, "0x1.0000000000000p+0"),
            (0.5, "0x1.0000000000000p-1"),
            (978307200.0, "0x1.d27e440000000p+29"),
            (790000000.25, "0x1.78b38c0200000p+29"),
            (123456789.12345679, "0x1.d6f34547e6b75p+26"),
            (-541228980.0, "-0x1.0213fda000000p+29"),
        ] {
            XCTAssertEqual(hexFloatString(value), text)
            XCTAssertEqual(parseHexFloat(text) ?? .nan, value, accuracy: 0.000001)
        }
        XCTAssertNil(parseHexFloat("hello"))
        XCTAssertNil(parseHexFloat("0xzz"))
        XCTAssertNil(parseHexFloat("0x1p"))
        XCTAssertNil(parseHexFloat(""))
        XCTAssertEqual(
            appleCheckpointToken(for: Date(timeIntervalSinceReferenceDate: 978307200)),
            "apple:0x1.d27e440000000p+29"
        )
        XCTAssertNil(appleCheckpointToken(for: nil))
    }

    func testRecentChangePagingAndBounds() throws {
        func date(_ seconds: Double) -> Date {
            Date(timeIntervalSinceReferenceDate: seconds)
        }
        let rows = [
            RecentChangeRow(id: "A", modified: date(100)),
            RecentChangeRow(id: "B", modified: date(200)),
            RecentChangeRow(id: "C", modified: date(200)),
            RecentChangeRow(id: "D", modified: nil),
            RecentChangeRow(id: "E", modified: date(50)),
        ]
        XCTAssertEqual(
            try recentChangePage(rows: rows, limit: 10, since: nil, changedAfter: nil).map(\.id),
            ["C", "B", "A", "E", "D"]
        )
        XCTAssertEqual(
            try recentChangePage(rows: rows, limit: 10, since: 100, changedAfter: nil).map(\.id),
            ["C", "B"]
        )
        XCTAssertEqual(
            try recentChangePage(rows: rows, limit: 10, since: 200, changedAfter: nil).map(\.id),
            []
        )
        XCTAssertThrowsError(
            try recentChangePage(rows: rows, limit: 10, since: 0, changedAfter: .start)
        ) { error in
            XCTAssertEqual(
                (error as? RecentChangeError)?.message,
                "Use either since or changed_after, not both"
            )
        }
        // Oldest-first paging with this tool's own cursors reaches every row once,
        // even where timestamps repeat.
        var collected: [String] = []
        var bound: RecentChangeBound = .start
        for _ in 0 ..< 10 {
            let page = try recentChangePage(rows: rows, limit: 2, since: nil, changedAfter: bound)
            if page.isEmpty { break }
            collected.append(contentsOf: page.map(\.id))
            let last = page[page.count - 1]
            bound = try recentChangeBound(
                from: changeCursorToken(id: last.id, modified: last.modified)
            )
        }
        XCTAssertEqual(collected, ["D", "E", "A", "B", "C"])
        XCTAssertEqual(Set(collected).count, collected.count)
        XCTAssertEqual(
            try recentChangePage(rows: rows, limit: 10, since: nil, changedAfter: .timestamp(200))
                .map(\.id),
            []
        )
        // Bounds parse as the engine writes them.
        XCTAssertEqual(try recentChangeBound(from: "start"), .start)
        guard
            case .timestamp(let engineTimestamp) =
                try recentChangeBound(from: "notesctl-changes-v1:0x1.0000000000000p+8:42")
        else {
            return XCTFail("engine cursor should read as its timestamp")
        }
        XCTAssertEqual(engineTimestamp, 256, accuracy: 0.000001)
        guard
            case .timestamp(let checkpoint) =
                try recentChangeBound(from: "apple:0x1.d27e440000000p+29")
        else {
            return XCTFail("checkpoint should read as its timestamp")
        }
        XCTAssertEqual(checkpoint, 978307200, accuracy: 0.001)
        XCTAssertEqual(try appleSeconds(fromSinceText: "2001-01-01T00:00:00Z"), 0, accuracy: 0.001)
        XCTAssertThrowsError(try recentChangeBound(from: "notesctl-changes-v1:0xzz:12")) { error in
            XCTAssertTrue((error as? RecentChangeError)?.message.contains("Invalid change cursor") ?? false)
        }
        XCTAssertThrowsError(try recentChangeBound(from: "imcp-changes-v1:0x1.0000000000000p+0:")) { error in
            XCTAssertTrue((error as? RecentChangeError)?.message.contains("Invalid change cursor") ?? false)
        }
        XCTAssertThrowsError(try appleSeconds(fromSinceText: "not-a-date")) { error in
            XCTAssertTrue((error as? RecentChangeError)?.message.contains("Invalid since value") ?? false)
        }
    }

    func testFirstImageIndexPicksTheLeadVisual() {
        XCTAssertEqual(firstImageIndex(kinds: ["drawing", "table", "image", "image"]), 2)
        XCTAssertEqual(firstImageIndex(kinds: ["table", "scannedDocument", "drawing"]), 1)
        XCTAssertEqual(firstImageIndex(kinds: ["drawing", "scannedDocument"]), 0)
        XCTAssertNil(firstImageIndex(kinds: ["table", "file"]))
        XCTAssertNil(firstImageIndex(kinds: []))
    }

    func testChecklistCounts() {
        let content = Content(paragraphs: [
            Paragraph(
                style: .init(kind: .checklist, isChecked: true),
                runs: [Run(text: "Done")]
            ),
            Paragraph(style: .init(kind: .checklist), runs: [Run(text: "Open")]),
            Paragraph(runs: [Run(text: "Body")]),
        ])
        let counts = checklistCounts(in: content)
        XCTAssertEqual(counts.total, 2)
        XCTAssertEqual(counts.done, 1)
    }

    func testNoteDeepLinkValue() {
        let value = noteDeepLinkValue(identifier: "ABC-123", title: "Trip")
        XCTAssertEqual(value.objectValue?["deepLink"]?.stringValue, "applenotes://showNote?identifier=ABC-123")
        XCTAssertEqual(value.objectValue?["identifier"]?.stringValue, "ABC-123")
        XCTAssertEqual(value.objectValue?["name"]?.stringValue, "Trip")
        XCTAssertEqual(
            noteDeepLinkValue(identifier: "ABC-123", title: "").objectValue?["name"]?.stringValue,
            "New Note"
        )
    }

    // MARK: - Tier 2 body reads

    func testNoteBlocksShapeParagraphsRunsAndChecklistStamps() {
        let content = Content(paragraphs: [
            Paragraph(style: .init(kind: .title), runs: [Run(text: "Trip")]),
            Paragraph(runs: [
                Run(text: "Book "),
                Run(text: "flights", isBold: true, link: "https://example.com/f"),
                attachment("T1", type: "com.apple.notes.inlinetextattachment.hashtag", text: "#Travel"),
                Run(text: " now"),
                attachment("I1", type: "public.jpeg"),
            ]),
            Paragraph(runs: []),
            Paragraph(runs: []),
            Paragraph(style: .init(kind: .checklist, isChecked: true), runs: [Run(text: "Passport")]),
            Paragraph(style: .init(kind: .checklist), runs: []),
            Paragraph(style: .init(kind: .checklist), runs: [Run(text: "Visa")]),
            Paragraph(
                style: .init(kind: .heading, indent: 2, isBlockQuote: true, alignment: .center),
                runs: [Run(text: "Head")]
            ),
        ])
        let blocks = noteBlocks(in: content, identifier: "NOTE-1", folderIdentifier: "FOLD-1")
            .map { $0.objectValue ?? [:] }
        XCTAssertEqual(blocks.count, 6)
        XCTAssertEqual(blocks[0]["style"]?.stringValue, "title")
        XCTAssertEqual(blocks[0]["text"]?.stringValue, "Trip")
        XCTAssertEqual(blocks[0]["lineBreaksBefore"]?.intValue, 0)
        XCTAssertEqual(blocks[1]["text"]?.stringValue, "Book flights#Travel now[attachment]")
        let runs = blocks[1]["runs"]?.arrayValue?.compactMap(\.objectValue) ?? []
        XCTAssertEqual(runs.count, 5)
        XCTAssertEqual(runs[1]["bold"]?.boolValue, true)
        XCTAssertEqual(runs[1]["link"]?.stringValue, "https://example.com/f")
        XCTAssertEqual(runs[2]["attachmentMarker"]?.boolValue, true)
        XCTAssertEqual(runs[2]["attachmentIdentifier"]?.stringValue, "T1")
        XCTAssertEqual(
            runs[2]["attachmentUti"]?.stringValue,
            "com.apple.notes.inlinetextattachment.hashtag"
        )
        XCTAssertEqual(runs[2]["text"]?.stringValue, "#Travel")
        XCTAssertEqual(runs[4]["attachmentIdentifier"]?.stringValue, "I1")
        XCTAssertEqual(blocks[2]["style"]?.stringValue, "checklist")
        XCTAssertEqual(blocks[2]["checked"]?.boolValue, true)
        XCTAssertEqual(blocks[2]["index"]?.intValue, 0)
        XCTAssertEqual(blocks[2]["identifier"]?.stringValue, "NOTE-1")
        XCTAssertEqual(blocks[2]["folderIdentifier"]?.stringValue, "FOLD-1")
        XCTAssertEqual(blocks[2]["folder_identifier"]?.stringValue, "FOLD-1")
        XCTAssertEqual(blocks[2]["lineBreaksBefore"]?.intValue, 2)
        XCTAssertEqual(blocks[3]["text"]?.stringValue, "")
        XCTAssertNil(blocks[3]["index"])
        XCTAssertEqual(blocks[4]["index"]?.intValue, 2)
        XCTAssertEqual(blocks[5]["style"]?.stringValue, "heading")
        XCTAssertEqual(blocks[5]["indent"]?.intValue, 2)
        XCTAssertEqual(blocks[5]["alignment"]?.stringValue, "center")
        XCTAssertEqual(blocks[5]["blockQuote"]?.boolValue, true)
    }

    func testNoteTableValuesDecodeCellsInBodyOrder() {
        func cell(_ text: String) -> Content {
            Content(paragraphs: [Paragraph(runs: [Run(text: text)])])
        }
        let table = TopoText.Note.Table(rows: [[cell("A1"), cell("B1")], [cell("A2"), Content()]])
        let attachment = Attachment(
            id: Attachment.ID("TB1")!,
            typeIdentifier: "com.apple.notes.table",
            table: table
        )
        let content = Content(paragraphs: [
            Paragraph(runs: [Run(text: "\u{FFFC}", attachment: attachment)])
        ])
        let values = noteTableValues(in: content)
        XCTAssertEqual(values.count, 1)
        let object = values[0].objectValue
        XCTAssertEqual(object?["@id"]?.stringValue, "TB1")
        XCTAssertEqual(object?["rowCount"]?.intValue, 2)
        XCTAssertEqual(object?["columnCount"]?.intValue, 2)
        let rows = object?["rows"]?.arrayValue?.compactMap { $0.arrayValue?.compactMap { $0.stringValue } }
        XCTAssertEqual(rows, [["A1", "B1"], ["A2", ""]])
        XCTAssertTrue(noteTableValues(in: sample).isEmpty)
    }

    func testNoteLinkEntriesNameInlineCardAndNoteLinks() {
        func chip(_ id: String, _ label: String, _ token: String) -> Run {
            Run(
                text: "\u{FFFC}",
                attachment: Attachment(
                    id: Attachment.ID(id)!,
                    typeIdentifier: "com.apple.notes.inlinetextattachment.link",
                    displayText: label,
                    tokenIdentifier: token
                )
            )
        }
        let content = Content(paragraphs: [
            Paragraph(runs: [
                Run(text: "site", link: "https://example.com"),
                Run(text: "site", link: "https://example.com"),
                attachment("T1", type: "com.apple.notes.inlinetextattachment.hashtag", text: "#Travel"),
                attachment("W1", type: "public.url", url: "https://example.org/a"),
                chip("L1", "Other Note", "applenotes://showNote?identifier=TARGET-1"),
                chip("L2", "Section Head", "applenotes://showNote?identifier=TARGET-2&paragraphID=PARA-1"),
            ])
        ])
        let entries = noteLinkEntries(in: content, noteIdentifier: "NOTE-1", includeInlineLinks: true)
            .map { $0.objectValue ?? [:] }
        XCTAssertEqual(entries.map { $0["kind"]?.stringValue }, ["inline", "card", "note", "section"])
        XCTAssertEqual(entries[0]["url"]?.stringValue, "https://example.com")
        XCTAssertEqual(entries[0]["title"]?.stringValue, "site")
        XCTAssertEqual(entries[0]["noteIdentifier"]?.stringValue, "NOTE-1")
        XCTAssertEqual(entries[1]["url"]?.stringValue, "https://example.org/a")
        XCTAssertEqual(entries[1]["attachmentIdentifier"]?.stringValue, "W1")
        XCTAssertEqual(entries[2]["targetNote"]?.stringValue, "TARGET-1")
        XCTAssertEqual(entries[2]["title"]?.stringValue, "Other Note")
        XCTAssertNil(entries[2]["paragraphId"])
        XCTAssertEqual(entries[3]["paragraphId"]?.stringValue, "PARA-1")
        XCTAssertEqual(entries[3]["section"]?.stringValue, "Section Head")
        let scoped = noteLinkEntries(in: content, noteIdentifier: "NOTE-1", includeInlineLinks: false)
            .map { $0.objectValue?["kind"]?.stringValue }
        XCTAssertEqual(scoped, ["card", "note", "section"])
    }

    func testParseNoteLinkTokenReadsBothStoredShapes() {
        let shown = parseNoteLinkToken("applenotes://showNote?identifier=ABC&paragraphID=P1")
        XCTAssertEqual(shown.target, "ABC")
        XCTAssertEqual(shown.paragraphID, "P1")
        let noteForm = parseNoteLinkToken("applenotes:note/abc-123?ownerIdentifier=zz")
        XCTAssertEqual(noteForm.target, "ABC-123")
        XCTAssertNil(noteForm.paragraphID)
        let web = parseNoteLinkToken("https://example.com")
        XCTAssertNil(web.target)
        XCTAssertNil(web.paragraphID)
    }

    // MARK: - Tier 3 public writes

    func testMarkdownFromNoteBlocksRendersComposeBlocks() throws {
        let blocks: [Any] = [
            ["type": "title", "text": "Trip"],
            [
                "type": "body",
                "runs": [
                    ["text": "Book "],
                    ["text": "flights", "bold": true],
                    ["text": " to ", "italic": true],
                    ["text": "Paris", "link": "https://example.com/paris"],
                ] as [Any],
            ],
            [
                "type": "bulleted",
                "items": ["One", ["text": "Two", "runs": [["text": "Two", "bold": true]]]] as [Any],
            ],
            ["type": "checklist", "items": [["text": "Passport", "checked": true], "Visa"] as [Any]],
            ["type": "checklist", "items": ["A", "B"], "checked": [true, false]],
            ["type": "numbered", "items": ["First", "Second"]],
            ["type": "quote", "text": "Quoted"],
            ["type": "code", "text": "let x = 1"],
            ["type": "code", "runs": [["text": "let y = 2"]]],
            ["type": "divider"],
            ["type": "link", "url": "https://example.org", "mode": "hyperlink", "text": "Example"],
            ["type": "link", "url": "https://example.net"],
            ["type": "table", "rows": [["A", "B"], ["1", "2"]]],
            "bare string",
        ]
        XCTAssertEqual(
            try markdownFromNoteBlocks(blocks),
            [
                "# Trip",
                "Book **flights*** to *[Paris](https://example.com/paris)",
                "- One",
                "- **Two**",
                "- [x] Passport",
                "- [ ] Visa",
                "- [x] A",
                "- [ ] B",
                "1. First",
                "2. Second",
                "> Quoted",
                "```",
                "let x = 1",
                "let y = 2",
                "```",
                "---",
                "[Example](https://example.org)",
                "https://example.net",
                "| A | B |",
                "| --- | --- |",
                "| 1 | 2 |",
                "bare string",
            ].joined(separator: "\n")
        )
        XCTAssertEqual(
            try markdownFromNoteBlocks([
                [
                    "type": "body",
                    "runs": [["noteLink": "abc12345-1234-1234-1234-1234567890ab"]] as [Any],
                ] as Any
            ]),
            "[ABC12345-1234-1234-1234-1234567890AB](applenotes://showNote?identifier=ABC12345-1234-1234-1234-1234567890AB)"
        )
    }

    func testMarkdownFromNoteBlocksRefusesBadBlocks() {
        let cases: [([Any], String)] = [
            ([["type": "attachment", "file": "/tmp/x.png"]], "(attachment): files can't be added from blocks"),
            ([["type": "bogus"]], "unknown block type 'bogus'"),
            ([["type": "body"]], "requires exactly one of 'text' or 'runs'"),
            (
                [["type": "body", "text": "x", "runs": [["text": "x"]]]],
                "requires exactly one of 'text' or 'runs'"
            ),
            (
                [["type": "checklist", "items": [["text": "a", "checked": true]], "checked": [true]]],
                "use either top-level 'checked' or per-item 'checked', not both"
            ),
            (
                [["type": "body", "runs": [["text": "x", "bold": "yes"]]]],
                "run 'bold' must be a boolean"
            ),
            (
                [["type": "title", "text": "A"], ["type": "title", "text": "B"]],
                "blocks may contain at most one title block"
            ),
            (
                [["type": "checklist", "items": [["text": "a\nb"]]]],
                "cannot contain CR, LF"
            ),
        ]
        for (blocks, message) in cases {
            XCTAssertThrowsError(try markdownFromNoteBlocks(blocks)) { error in
                XCTAssertTrue(
                    (error as? NoteBlocksError)?.message.contains(message) ?? false,
                    "\(message) in \(String(describing: error))"
                )
            }
        }
    }

    func testSniffImageMimeTypeAndLimits() {
        XCTAssertEqual(sniffImageMimeType(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])), "image/png")
        XCTAssertEqual(sniffImageMimeType(Data([0xFF, 0xD8, 0xFF, 0xE0])), "image/jpeg")
        XCTAssertEqual(sniffImageMimeType(Data("GIF89a".utf8)), "image/gif")
        XCTAssertEqual(sniffImageMimeType(Data([0x49, 0x49, 0x2A, 0x00])), "image/tiff")
        XCTAssertEqual(sniffImageMimeType(Data("BMxxxx".utf8)), "image/bmp")
        XCTAssertEqual(
            sniffImageMimeType(Data([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50])),
            "image/webp"
        )
        XCTAssertEqual(
            sniffImageMimeType(Data([0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63])),
            "image/heic"
        )
        XCTAssertEqual(sniffImageMimeType(Data("%PDF-1.7".utf8)), "application/pdf")
        XCTAssertNil(sniffImageMimeType(Data("hello".utf8)))
        XCTAssertNil(sniffImageMimeType(Data()))
        XCTAssertEqual(
            sha256Hex(Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(noteImageByteLimit(original: true, requested: nil), 8 * 1024 * 1024)
        XCTAssertEqual(noteImageByteLimit(original: true, requested: 100 * 1024 * 1024), 8 * 1024 * 1024)
        XCTAssertEqual(noteImageByteLimit(original: true, requested: 1024), 1024)
        XCTAssertEqual(noteImageByteLimit(original: false, requested: nil), 25 * 1024 * 1024)
        XCTAssertEqual(noteImageByteLimit(original: false, requested: 1024), 1024)
    }

    func testAttachmentBytesValueAndFallbackPaths() {
        // The engine's fetch-attachment limits and shape.
        XCTAssertEqual(noteAttachmentBytesDefaultLimit, 8 * 1024 * 1024)
        XCTAssertEqual(noteAttachmentBytesMaximumLimit, 25 * 1024 * 1024)
        let value = noteAttachmentBytesValue(
            noteIdentifier: "N1",
            attachmentIdentifier: "A1",
            kind: "audio",
            uti: "public.mp3",
            filename: "memo.m4a",
            data: Data("abc".utf8)
        )
        let object = value.objectValue ?? [:]
        XCTAssertEqual(object["status"]?.stringValue, "ok")
        XCTAssertEqual(object["noteIdentifier"]?.stringValue, "N1")
        XCTAssertEqual(object["attachmentIdentifier"]?.stringValue, "A1")
        XCTAssertEqual(object["kind"]?.stringValue, "audio")
        XCTAssertEqual(object["uti"]?.stringValue, "public.mp3")
        XCTAssertEqual(object["filename"]?.stringValue, "memo.m4a")
        XCTAssertEqual(object["bytes"]?.intValue, 3)
        XCTAssertEqual(
            object["sha256"]?.stringValue,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(object["encoding"]?.stringValue, "base64")
        XCTAssertEqual(object["data"]?.stringValue, "YWJj")
        XCTAssertEqual(object["original"]?.boolValue, true)

        // A preview fallback is never the original; a Media file is.
        XCTAssertTrue(
            isNoteAttachmentFallback(URL(fileURLWithPath: "/store/Accounts/A/FallbackImages/X/1/FallbackImage.png"))
        )
        XCTAssertTrue(
            isNoteAttachmentFallback(URL(fileURLWithPath: "/store/Accounts/A/FallbackPDFs/X.pdf"))
        )
        XCTAssertFalse(
            isNoteAttachmentFallback(URL(fileURLWithPath: "/store/Accounts/A/Media/M1/1/song.m4a"))
        )
    }

    // MARK: - Drawing SVG (from the engine's drawing_svg.py)

    /// One drawing object in the shape the bridge returns, as the engine's
    /// PencilKit helper writes it: a drawable stroke, a one-point stroke the
    /// engine does not export, and a stroke with no color or width.
    private var drawingObject: [String: Any] {
        [
            "strokes": [
                [
                    "inkType": "com.apple.ink.pen",
                    "color": ["red": 255, "green": 0, "blue": 0, "alpha": 1] as [String: Any],
                    "width": 2.5,
                    "points": [
                        ["x": 10, "y": 20] as [String: Any],
                        ["x": 30.5, "y": 40] as [String: Any],
                        ["x": 50, "y": 20.25] as [String: Any],
                    ],
                ] as [String: Any],
                [
                    "inkType": "com.apple.ink.marker",
                    "color": ["red": 0, "green": 128, "blue": 255, "alpha": 0.5] as [String: Any],
                    "width": 4,
                    "points": [["x": 5, "y": 5] as [String: Any]],
                ] as [String: Any],
                [
                    "points": [
                        ["x": 0, "y": 0] as [String: Any],
                        ["x": 100, "y": 100] as [String: Any],
                    ]
                ] as [String: Any],
            ] as [Any]
        ]
    }

    func testDrawingSVGMatchesTheEngineOutputForAStoredDrawing() {
        // The exact string the engine's drawing_to_svg returns for this
        // object: the box covers both exported paths plus half each width.
        let expected = """
            <svg xmlns="http://www.w3.org/2000/svg" version="1.1" width="102" height="102" viewBox="-1 -1 102 102">
            <path d="M 10 20 L 30.5 40 L 50 20.25" fill="none" stroke="rgba(255,0,0,1)" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/>
            <path d="M 0 0 L 100 100" fill="none" stroke="rgba(0,0,0,1)" stroke-width="1" stroke-linecap="round" stroke-linejoin="round"/>
            </svg>
            """
        XCTAssertEqual(NotesDrawingSVG.svg(drawing: drawingObject), expected)
    }

    func testDrawingSVGWithNothingToExportHasNoSize() {
        let bare = "<svg xmlns=\"http://www.w3.org/2000/svg\" version=\"1.1\">\n</svg>"
        XCTAssertEqual(NotesDrawingSVG.svg(drawing: ["strokes": [Any]()]), bare)
        XCTAssertEqual(NotesDrawingSVG.svg(drawing: [:]), bare)
        let shortStroke: [String: Any] = [
            "strokes": [
                [
                    "width": 3,
                    "points": [["x": 1, "y": 2] as [String: Any]],
                ] as [String: Any]
            ] as [Any]
        ]
        XCTAssertEqual(NotesDrawingSVG.svg(drawing: shortStroke), bare)
    }

    func testDrawingSVGFormatsCoordinatesToThreeDecimals() {
        // The engine interpolates each JSON value's own repr; this formats to
        // three decimals (see NotesDrawingSVG), so 1.23456 prints as 1.235.
        let drawing: [String: Any] = [
            "strokes": [
                [
                    "width": 3,
                    "color": ["red": 10, "green": 20, "blue": 30, "alpha": 0.25] as [String: Any],
                    "points": [
                        ["x": 1.23456, "y": 2.0] as [String: Any],
                        ["x": 3, "y": 4.56789] as [String: Any],
                    ],
                ] as [String: Any]
            ] as [Any]
        ]
        let svg = NotesDrawingSVG.svg(drawing: drawing)
        XCTAssertTrue(svg.contains("M 1.235 2 L 3 4.568"), svg)
        XCTAssertTrue(svg.contains("stroke=\"rgba(10,20,30,0.25)\""), svg)
    }

    func testDrawingSVGTreatsNonFiniteNumbersAsZero() {
        let drawing: [String: Any] = [
            "strokes": [
                [
                    "width": Double.nan,
                    "points": [
                        ["x": Double.infinity, "y": 0] as [String: Any],
                        ["x": 10, "y": 10] as [String: Any],
                    ],
                ] as [String: Any]
            ] as [Any]
        ]
        let svg = NotesDrawingSVG.svg(drawing: drawing)
        XCTAssertTrue(svg.contains("M 0 0 L 10 10"), svg)
        XCTAssertTrue(svg.contains("stroke-width=\"0\""), svg)
    }

    func testDrawingSVGWithHugeStoredCoordinatesExportsWithoutBox() {
        // A crafted or synced drawing can carry points past Int64 range: the
        // stroke box used to trap converting them. It now exports boxless.
        let drawing: [String: Any] = [
            "strokes": [
                [
                    "width": 2,
                    "points": [
                        ["x": 1e30, "y": 0] as [String: Any],
                        ["x": 1e30, "y": 10] as [String: Any],
                    ],
                ] as [String: Any]
            ] as [Any]
        ]
        let svg = NotesDrawingSVG.svg(drawing: drawing)
        XCTAssertTrue(
            svg.hasPrefix("<svg xmlns=\"http://www.w3.org/2000/svg\" version=\"1.1\">"),
            svg
        )
    }

    func testJoinedDrawingSVGStacksDocumentsWithTheEngineGap() {
        // The exact string the engine's join_svg_documents returns for these
        // two documents: 102 wide, 102 + 16 + 12 tall.
        let first = NotesDrawingSVG.svg(drawing: drawingObject)
        let secondDrawing: [String: Any] = [
            "strokes": [
                [
                    "width": 2,
                    "color": ["red": 1, "green": 2, "blue": 3, "alpha": 1] as [String: Any],
                    "points": [
                        ["x": 0, "y": 0] as [String: Any],
                        ["x": 10, "y": 10] as [String: Any],
                    ],
                ] as [String: Any]
            ] as [Any]
        ]
        let second = NotesDrawingSVG.svg(drawing: secondDrawing)
        let expected = """
            <svg xmlns="http://www.w3.org/2000/svg" version="1.1" width="102" height="130" viewBox="0 0 102 130">
            <g transform="translate(0 0)">
            \(first)
            </g>
            <g transform="translate(0 118)">
            \(second)
            </g>
            </svg>
            """
        XCTAssertEqual(NotesDrawingSVG.joinedSVG(documents: [first, second]), expected)
    }

    func testJoinedDrawingSVGPassesThroughZeroOrOneDocument() {
        XCTAssertEqual(NotesDrawingSVG.joinedSVG(documents: []), "")
        let one = NotesDrawingSVG.svg(drawing: drawingObject)
        XCTAssertEqual(NotesDrawingSVG.joinedSVG(documents: [one]), one)
    }

    func testMoveRevisionTokenRoundTripsAndRefusesForeignTokens() throws {
        let revision = MoveRevision(
            note: "x-coredata://X/ICNote/p1",
            folder: "x-coredata://X/ICFolder/p2",
            hash: "abc123"
        )
        XCTAssertEqual(try decodeMoveRevision(encodeMoveRevision(revision)), revision)
        for token in ["not-a-token", "", Data("{}".utf8).base64EncodedString()] {
            XCTAssertThrowsError(try decodeMoveRevision(token)) { error in
                XCTAssertTrue(
                    (error as? MoveRevisionError)?.message.contains("not a token from a dry-run move") ?? false
                )
            }
        }
    }

    func testFirstReadingsStripsAlternateReadingsWithCRLF() {
        let crlf = "Hello world\r\n\tHelo world\r\nSecond line\r\n\tSecnd line\r\n"
        XCTAssertEqual(firstReadings(of: crlf), "Hello world\nSecond line")
    }
}
