import Foundation
import TopoText
import XCTest

final class NotesTests: XCTestCase {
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
        let values = attachmentValues(in: sample) { $0.fileName == nil ? nil : 2_048 }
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
        let image = Attachment(id: Attachment.ID("I1")!, typeIdentifier: "public.jpeg", recognizedText: "  GTA tip\n")
        XCTAssertEqual(recognizedTextProperties(of: image), ["recognizedText": "GTA tip"])
        for empty in [nil, "", " \n "] {
            let blank = Attachment(id: Attachment.ID("I2")!, typeIdentifier: "public.jpeg", recognizedText: empty)
            XCTAssertTrue(recognizedTextProperties(of: blank).isEmpty)
        }
    }

    func testRecognizedTextKeepsOnlyTheFirstReadingOfEachLine() {
        // As Notes stores it: each line, then its other readings indented by a tab.
        let stored = "rob a gas station\n\trob a gas statlon\n\trob agas station\nthen the tapes\n\tthen the tape5"
        let image = Attachment(id: Attachment.ID("I1")!, typeIdentifier: "public.png", recognizedText: stored)
        XCTAssertEqual(
            recognizedTextProperties(of: image),
            ["recognizedText": "rob a gas station\nthen the tapes"]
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
            Paragraph(runs: [scan("I1", type: "public.jpeg", recognized: "Heist payout")]),
            Paragraph(runs: [scan("I1", type: "public.jpeg", recognized: "Heist payout")]),
            Paragraph(runs: [scan("I2", type: "public.png", recognized: nil)]),
            Paragraph(runs: [attachment("T1", type: "com.apple.notes.inlinetextattachment.hashtag", text: "#gta")]),
        ])
        let listed = attachmentValues(in: content) { _ in nil }.compactMap(\.objectValue)
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed[0]["recognizedText"], "Heist payout")
        XCTAssertNil(listed[1]["recognizedText"])

        let imageText = imageTextValues(in: content).compactMap(\.objectValue)
        XCTAssertEqual(imageText.count, 1)
        XCTAssertEqual(imageText[0]["@id"], .string("I1"))
        XCTAssertEqual(imageText[0]["kind"], "image")
        XCTAssertEqual(imageText[0]["recognizedText"], "Heist payout")
    }

    func testAttachmentsMarkedForDeletionAreLeftOutAndCounted() {
        let content = Content(paragraphs: [
            Paragraph(runs: [scan("I1", type: "public.png", recognized: nil)]),
            Paragraph(runs: [scan("I2", type: "public.png", recognized: nil)]),
        ])
        let listed = attachmentValues(in: content) { _ in nil }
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
        let listed = attachmentValues(in: content) { _ in nil }.compactMap(\.objectValue)
        XCTAssertEqual(listed[0]["handwritingText"], "buy milk")
        XCTAssertNil(listed[0]["recognizedText"])
        let imageText = imageTextValues(in: content).compactMap(\.objectValue)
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
}
