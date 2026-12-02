import CoreGraphics
import Foundation
import MCP
import SQLite3
import XCTest
import os

// MARK: - Fake Messages window

private final class FakeNode: MessagesUINode, @unchecked Sendable {
    var role: String
    var texts: [String]
    var title: String
    var isEnabled = true
    var frame: CGRect?
    var kids: [FakeNode] = []
    weak var up: FakeNode?
    var actions: [String]
    var performed: [String] = []
    var onPerform: ((FakeNode, String) -> Bool)?
    var value: String?
    var acceptsValue = true

    init(
        _ role: String,
        texts: [String] = [],
        title: String = "",
        frame: CGRect? = nil,
        actions: [String] = [],
        value: String? = nil
    ) {
        self.role = role
        self.texts = texts
        self.title = title
        self.frame = frame
        self.actions = actions
        self.value = value
    }

    @discardableResult func add(_ child: FakeNode) -> FakeNode {
        child.up = self
        kids.append(child)
        return child
    }

    var children: [any MessagesUINode] { kids }
    var parent: (any MessagesUINode)? { up }
    var actionNames: [String] { actions }
    var stringValue: String? { value }

    func perform(_ action: String) -> Bool {
        performed.append(action)
        return onPerform?(self, action) ?? true
    }

    func setStringValue(_ newValue: String) -> Bool {
        guard acceptsValue else { return false }
        value = newValue
        return true
    }
}

private final class FakeMessages: MessagesUIEnvironment, @unchecked Sendable {
    let app = FakeNode("AXApplication")
    let window: FakeNode
    let compose: FakeNode
    var focused: FakeNode?
    private(set) var opened: [String] = []
    private(set) var keys: [MessagesUIKey] = []

    init(title: String = "Jane Doe") {
        window = FakeNode("AXWindow", title: title, frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
        app.add(window)
        compose = FakeNode("AXTextArea", frame: CGRect(x: 310, y: 740, width: 680, height: 40), value: "")
        window.add(compose)
        // The conversation list shows the last message of each conversation.
        window.add(
            FakeNode("AXStaticText", texts: ["Sounds good"], frame: CGRect(x: 10, y: 120, width: 250, height: 30))
        )
    }

    /// A bubble that carries a context menu with the given items.
    @discardableResult
    func bubble(
        _ text: String,
        y: CGFloat,
        menu: [(String, Bool)] = [],
        actions: [String] = ["AXShowMenu"],
        onChoose: ((String) -> Void)? = nil
    ) -> FakeNode {
        let node = FakeNode(
            "AXGroup",
            texts: [text],
            frame: CGRect(x: 600, y: y, width: 300, height: 40),
            actions: actions
        )
        node.add(FakeNode("AXStaticText", texts: [text], frame: CGRect(x: 610, y: y + 5, width: 200, height: 30)))
        node.onPerform = { node, action in
            guard action == "AXShowMenu", !menu.isEmpty else { return true }
            let popup = FakeNode("AXMenu")
            for (title, enabled) in menu {
                let item = FakeNode("AXMenuItem", title: title, actions: ["AXPress"])
                item.isEnabled = enabled
                item.onPerform = { item, _ in
                    onChoose?(item.title)
                    return true
                }
                popup.add(item)
            }
            node.add(popup)
            return true
        }
        window.add(node)
        return node
    }

    func openConversation(_ url: String) throws { opened.append(url) }
    func application() throws -> any MessagesUINode { app }
    func focusedElement() -> (any MessagesUINode)? { focused }
    func press(_ key: MessagesUIKey) -> Bool {
        keys.append(key)
        return true
    }
    func pause(_ seconds: Double) async {}
}

private func request(
    _ action: MessagesActionKind,
    text: String = "Sounds good",
    rank: Int = 0,
    tapback: MessagesTapbackKind? = nil,
    newText: String? = nil
) -> MessagesActionRequest {
    MessagesActionRequest(
        action: action,
        openURL: "imessage://+15551234567",
        expectedTitles: ["Jane Doe", "+15551234567"],
        messageText: text,
        rankFromNewest: rank,
        tapback: tapback,
        text: newText
    )
}

// MARK: - Tests

final class MessagesActionsTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func target(
        sentSecondsAgo: TimeInterval = 30,
        isFromMe: Bool = true,
        service: String? = "iMessage",
        text: String = "Sounds good",
        editsMade: Int = 0
    ) -> MessagesActionTarget {
        MessagesActionTarget(
            guid: "G",
            text: text,
            isFromMe: isFromMe,
            date: now.addingTimeInterval(-sentSecondsAgo),
            isRetracted: false,
            service: service,
            isGroup: false,
            isPlainMessage: true,
            hasAttachments: false,
            hasAppPayload: false,
            editsMade: editsMade
        )
    }

    private func check(
        _ kind: MessagesActionKind,
        _ target: MessagesActionTarget,
        newText: String? = nil,
        tapback: MessagesTapbackKind? = nil,
        mine: MessagesTapbackKind? = nil,
        removing: Bool = false
    ) throws {
        try MessagesActionRules.check(
            kind,
            target: target,
            newText: newText,
            tapback: tapback,
            myTapback: mine,
            removing: removing,
            now: now
        )
    }

    // MARK: Eligibility

    func testUnsendWindowIsTwoMinutesLessASafetyMargin() throws {
        try check(.unsend, target(sentSecondsAgo: 100))
        try check(.unsend, target(sentSecondsAgo: 115))
        XCTAssertThrowsError(try check(.unsend, target(sentSecondsAgo: 116))) {
            XCTAssertEqual($0 as? MessagesActionError, .windowClosed(action: "Undo Send", minutes: 2, seconds: 0))
        }
        XCTAssertThrowsError(try check(.unsend, target(sentSecondsAgo: 600)))
    }

    func testEditWindowIsFifteenMinutesAndFiveEdits() throws {
        try check(.edit, target(sentSecondsAgo: 14 * 60), newText: "Sounds great")
        XCTAssertThrowsError(try check(.edit, target(sentSecondsAgo: 15 * 60), newText: "Sounds great")) {
            XCTAssertEqual($0 as? MessagesActionError, .windowClosed(action: "editing", minutes: 15, seconds: 0))
        }
        try check(.edit, target(editsMade: 4), newText: "Sounds great")
        XCTAssertThrowsError(try check(.edit, target(editsMade: 5), newText: "Sounds great")) {
            XCTAssertEqual($0 as? MessagesActionError, .tooManyEdits)
        }
        XCTAssertEqual(MessagesActionRules.editsMade(versionsOfFirstPart: 0), 0)
        XCTAssertEqual(MessagesActionRules.editsMade(versionsOfFirstPart: 1), 0)
        XCTAssertEqual(MessagesActionRules.editsMade(versionsOfFirstPart: 3), 2)
    }

    func testEditNeedsNewTextThatDiffers() {
        XCTAssertThrowsError(try check(.edit, target(), newText: "  ")) {
            XCTAssertEqual($0 as? MessagesActionError, .emptyReplacement)
        }
        XCTAssertThrowsError(try check(.edit, target(), newText: nil))
        XCTAssertThrowsError(try check(.edit, target(), newText: "Sounds good")) {
            XCTAssertEqual($0 as? MessagesActionError, .unchangedText)
        }
    }

    func testEditAndUnsendOnlyForMyOwnMessages() {
        XCTAssertThrowsError(try check(.edit, target(isFromMe: false), newText: "x")) {
            XCTAssertEqual($0 as? MessagesActionError, .notMine(action: "Editing"))
        }
        XCTAssertThrowsError(try check(.unsend, target(isFromMe: false))) {
            XCTAssertEqual($0 as? MessagesActionError, .notMine(action: "Undo Send"))
        }
    }

    func testEveryActionIsIMessageOnly() throws {
        for service in ["SMS", "RCS", nil] {
            XCTAssertThrowsError(try check(.tapback, target(service: service), tapback: .love))
            XCTAssertThrowsError(try check(.reply, target(service: service), newText: "ok"))
            XCTAssertThrowsError(try check(.edit, target(service: service), newText: "ok"))
            XCTAssertThrowsError(try check(.unsend, target(service: service)))
        }
        XCTAssertThrowsError(try check(.tapback, target(service: "RCS"), tapback: .love)) {
            XCTAssertEqual($0 as? MessagesActionError, .notIMessage(action: "Tapbacks", service: "RCS"))
        }
        try check(.tapback, target(isFromMe: false), tapback: .love)
        try check(.reply, target(isFromMe: false), newText: "ok")
    }

    func testGroupsReactionsAppMessagesAndUnsentMessagesAreRefused() {
        var group = target()
        group.isGroup = true
        XCTAssertThrowsError(try check(.unsend, group)) { XCTAssertEqual($0 as? MessagesActionError, .groupChat) }
        var reaction = target()
        reaction.isPlainMessage = false
        XCTAssertThrowsError(try check(.tapback, reaction, tapback: .love)) {
            XCTAssertEqual($0 as? MessagesActionError, .notAMessage)
        }
        var unsent = target()
        unsent.isRetracted = true
        XCTAssertThrowsError(try check(.edit, unsent, newText: "x")) {
            XCTAssertEqual($0 as? MessagesActionError, .alreadyUnsent)
        }
        var app = target()
        app.hasAppPayload = true
        XCTAssertThrowsError(try check(.reply, app, newText: "x")) {
            XCTAssertEqual($0 as? MessagesActionError, .hasAppPayload)
        }
        XCTAssertThrowsError(try check(.reply, target(text: "\u{FFFC}"), newText: "x")) {
            XCTAssertEqual($0 as? MessagesActionError, .noText)
        }
        XCTAssertNoThrow(try check(.locate, group))
    }

    func testTapbackTogglesNeedRemove() throws {
        try check(.tapback, target(), tapback: .love, mine: .like)
        XCTAssertThrowsError(try check(.tapback, target(), tapback: .like, mine: .like)) {
            XCTAssertEqual($0 as? MessagesActionError, .alreadyReacted(.like))
        }
        try check(.tapback, target(), tapback: .like, mine: .like, removing: true)
        XCTAssertThrowsError(try check(.tapback, target(), tapback: .like, mine: nil, removing: true)) {
            XCTAssertEqual($0 as? MessagesActionError, .notReacted(.like))
        }
        XCTAssertThrowsError(try check(.tapback, target(), tapback: .like, mine: .love, removing: true))
        XCTAssertThrowsError(try check(.reply, target(), newText: " "))
    }

    func testErrorsEndWithNothingWasChangedAndUseNoEmDashes() {
        let errors: [MessagesActionError] = [
            .notAMessage, .alreadyUnsent, .groupChat, .notIMessage(action: "Undo Send", service: "SMS"),
            .notMine(action: "Editing"), .windowClosed(action: "Undo Send", minutes: 2, seconds: 0),
            .unknownSendTime, .tooManyEdits, .noText, .emptyReplacement, .unchangedText,
            .alreadyReacted(.love), .notReacted(.love), .hasAppPayload,
        ]
        for error in errors {
            let text = error.localizedDescription
            XCTAssertTrue(text.hasSuffix("Nothing was changed."), text)
            XCTAssertFalse(text.contains("—"), text)
        }
    }

    func testTapbackTypesNumberLikeAssociatedMessageTypes() {
        XCTAssertEqual(MessagesTapbackKind.love.associatedType, 2000)
        XCTAssertEqual(MessagesTapbackKind.like.associatedType, 2001)
        XCTAssertEqual(MessagesTapbackKind.question.associatedType, 2005)
        for kind in MessagesTapbackKind.allCases {
            XCTAssertEqual(MessagesDecoding.tapback(type: kind.associatedType, emoji: nil)?.kind, kind.rawValue)
        }
    }

    // MARK: Matching

    func testNormalizeFoldsCaseWhitespaceAndObjectMarks() {
        XCTAssertEqual(MessagesUIMatching.normalize("  Sounds\u{00A0}GOOD \n\u{FFFC}"), "sounds good")
    }

    func testPhraseMustStandAloneInTheBubbleText() {
        XCTAssertTrue(MessagesUIMatching.contains("Sounds good", phrase: "sounds good"))
        XCTAssertTrue(MessagesUIMatching.contains("Oliver, Sounds good, Delivered", phrase: "Sounds good"))
        XCTAssertTrue(MessagesUIMatching.contains("ok, thanks", phrase: "ok"))
        XCTAssertFalse(MessagesUIMatching.contains("okay", phrase: "ok"))
        XCTAssertFalse(MessagesUIMatching.contains("book it", phrase: "ok"))
        XCTAssertFalse(MessagesUIMatching.contains("anything", phrase: ""))
        XCTAssertTrue(MessagesUIMatching.contains("book it, ok", phrase: "ok"), "a later standalone match counts")
    }

    func testTitleMatchesNamesAndPhoneNumbersByDigits() {
        XCTAssertTrue(MessagesUIMatching.titleMatches(shown: ["Jane Doe"], expected: ["jane doe"]))
        XCTAssertTrue(MessagesUIMatching.titleMatches(shown: ["+1 (555) 123-4567"], expected: ["+15551234567"]))
        XCTAssertTrue(MessagesUIMatching.titleMatches(shown: ["jane@example.com"], expected: ["Jane@Example.com"]))
        XCTAssertFalse(MessagesUIMatching.titleMatches(shown: ["+1 (555) 999-0000"], expected: ["+15551234567"]))
        XCTAssertFalse(MessagesUIMatching.titleMatches(shown: ["Someone Else"], expected: ["Jane Doe", ""]))
        XCTAssertFalse(MessagesUIMatching.titleMatches(shown: [], expected: ["Jane Doe"]))
    }

    func testMenuAndActionLabelsMatchWholeNames() {
        XCTAssertTrue(MessagesUIMatching.labelMatches("Reply…", wanted: "Reply"))
        XCTAssertTrue(MessagesUIMatching.labelMatches("Reply...", wanted: "reply"))
        XCTAssertTrue(MessagesUIMatching.labelMatches("Tapback…", wanted: "Tapback"))
        XCTAssertTrue(
            MessagesUIMatching.labelMatches("Name:Undo Send\nTarget:0x0\nSelector:(null)", wanted: "Undo Send")
        )
        XCTAssertFalse(MessagesUIMatching.labelMatches("Undo", wanted: "Undo Send"))
        XCTAssertFalse(MessagesUIMatching.labelMatches("Edit Message", wanted: "Edit"))
        XCTAssertFalse(MessagesUIMatching.labelMatches("Reply All", wanted: "Reply"))
        XCTAssertEqual(MessagesUIMatching.actionLabel("Name:Copy\nTarget:0x0"), "Copy")
        XCTAssertEqual(MessagesUIMatching.actionLabel("AXShowMenu"), "AXShowMenu")
    }

    func testTapbackButtonsMatchTheirOwnKindOnly() {
        XCTAssertTrue(MessagesUIMatching.tapbackMatches("Like", kind: .like))
        XCTAssertTrue(MessagesUIMatching.tapbackMatches("Thumbs up", kind: .like))
        XCTAssertFalse(MessagesUIMatching.tapbackMatches("Dislike", kind: .like))
        XCTAssertTrue(MessagesUIMatching.tapbackMatches("Dislike", kind: .dislike))
        XCTAssertTrue(MessagesUIMatching.tapbackMatches("Thumbs down", kind: .dislike))
        XCTAssertTrue(MessagesUIMatching.tapbackMatches("Heart", kind: .love))
        XCTAssertTrue(MessagesUIMatching.tapbackMatches("HaHa", kind: .laugh))
        XCTAssertTrue(MessagesUIMatching.tapbackMatches("Exclamation marks", kind: .emphasize))
        XCTAssertTrue(MessagesUIMatching.tapbackMatches("Question mark", kind: .question))
        XCTAssertFalse(MessagesUIMatching.tapbackMatches("Copy", kind: .love))
        XCTAssertFalse(MessagesUIMatching.tapbackMatches("", kind: .love))
    }

    func testBubblesCountOnceAndComeNewestFirst() {
        let bubbleOld = CGRect(x: 600, y: 100, width: 300, height: 40)
        let textOld = CGRect(x: 610, y: 105, width: 200, height: 30)
        let bubbleNew = CGRect(x: 600, y: 300, width: 300, height: 40)
        let textNew = CGRect(x: 610, y: 305, width: 200, height: 30)
        let order = MessagesUIMatching.bubbleOrder([textOld, bubbleOld, bubbleNew, textNew])
        XCTAssertEqual(order, [2, 1], "the larger rectangle stands for a bubble and its text, newest first")
        XCTAssertEqual(MessagesUIMatching.bubbleOrder([]), [])
    }

    // MARK: Planning, with a database

    private func makeDatabase() throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-actions-\(UUID().uuidString).db").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func date(_ secondsAgo: TimeInterval) -> Int64 {
            MessagesDecoding.nanoseconds(Date().addingTimeInterval(-secondsAgo))
        }
        let sql = """
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, display_name TEXT, chat_identifier TEXT,
                style INTEGER, service_name TEXT);
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, uncanonicalized_id TEXT, service TEXT);
            CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB,
                date INTEGER, is_from_me INTEGER, handle_id INTEGER, service TEXT, is_read INTEGER DEFAULT 0,
                date_read INTEGER DEFAULT 0, date_delivered INTEGER DEFAULT 0, is_delivered INTEGER DEFAULT 0,
                error INTEGER DEFAULT 0, associated_message_guid TEXT, associated_message_type INTEGER DEFAULT 0,
                thread_originator_guid TEXT, thread_originator_part TEXT, item_type INTEGER DEFAULT 0,
                date_edited INTEGER DEFAULT 0, date_retracted INTEGER DEFAULT 0, message_summary_info BLOB,
                cache_has_attachments INTEGER DEFAULT 0);
            CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, transfer_name TEXT,
                mime_type TEXT, total_bytes INTEGER);
            CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);

            INSERT INTO handle VALUES (1, '+15551230001', '+15551230001', 'iMessage');
            INSERT INTO chat VALUES (1, 'iMessage;-;+15551230001', NULL, '+15551230001', 45, 'iMessage');
            INSERT INTO chat_handle_join VALUES (1, 1);
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service)
                VALUES (1, 'M1', 'Dinner at 7?', \(date(600)), 0, 1, 'iMessage');
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service)
                VALUES (2, 'M2', 'Sounds good', \(date(500)), 1, 0, 'iMessage');
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service,
                thread_originator_guid, thread_originator_part)
                VALUES (3, 'M3', 'Sounds good, see you then', \(date(400)), 1, 0, 'iMessage', 'M1', '0:0:12');
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service,
                associated_message_guid, associated_message_type)
                VALUES (4, 'R1', 'Liked “Dinner at 7?”', \(date(300)), 1, 0, 'iMessage', 'p:0/M1', 2001);
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service)
                VALUES (5, 'M4', 'Sounds good', \(date(200)), 0, 1, 'iMessage');
            INSERT INTO chat_message_join VALUES (1, 1), (1, 2), (1, 3), (1, 4), (1, 5);
            """
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
            XCTFail(error.map { String(cString: $0) } ?? "sqlite error")
        }
        return path
    }

    func testFetchByMessageIdAndByRepliesTo() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        var one = MessagesStore.MessageFilter()
        one.guids = ["M2"]
        XCTAssertEqual(try store.snapshot { try store.messages(one, limit: 10) }.map(\.guid), ["M2"])
        var replies = MessagesStore.MessageFilter()
        replies.threadOriginatorGUID = "M1"
        XCTAssertEqual(try store.snapshot { try store.messages(replies, limit: 10) }.map(\.guid), ["M3"])
        var none = MessagesStore.MessageFilter()
        none.threadOriginatorGUID = "M2"
        XCTAssertEqual(try store.snapshot { try store.messages(none, limit: 10) }.count, 0)
        var reaction = MessagesStore.MessageFilter()
        reaction.guids = ["R1"]
        XCTAssertEqual(
            try store.snapshot { try store.messages(reaction, limit: 10) }.count,
            0,
            "a reaction row is not a message"
        )
    }

    func testContextResolvesIdentityRankServiceAndMyTapback() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }

        let mine = try MessageService.actionContext(guid: "M2", store: store, names: nil)
        XCTAssertEqual(mine.target.text, "Sounds good")
        XCTAssertEqual(mine.target.service, "iMessage")
        XCTAssertTrue(mine.target.isFromMe)
        XCTAssertFalse(mine.target.isGroup)
        // M3 and M4 are newer and show the phrase as well, so M2 is the third bubble from the bottom.
        XCTAssertEqual(mine.rankFromNewest, 2)
        XCTAssertEqual(mine.openURL, "imessage://+15551230001")
        XCTAssertEqual(mine.expectedTitles, ["+15551230001"])
        XCTAssertNil(mine.myTapback)

        let newest = try MessageService.actionContext(guid: "M4", store: store, names: nil)
        XCTAssertEqual(newest.rankFromNewest, 0)

        let liked = try MessageService.actionContext(guid: "M1", store: store, names: nil)
        XCTAssertEqual(liked.myTapback, .like)
        XCTAssertEqual(liked.rankFromNewest, 0)

        XCTAssertThrowsError(try MessageService.actionContext(guid: "NOPE", store: store, names: nil))
        let reaction = try MessageService.actionContext(guid: "R1", store: store, names: nil)
        XCTAssertFalse(reaction.target.isPlainMessage)
    }

    func testOpenURLUsesTheMessagesSchemeForTheService() {
        XCTAssertEqual(
            MessagesActionPlanning.openURL(handle: "+15551234567", service: "iMessage"),
            "imessage://+15551234567"
        )
        XCTAssertEqual(MessagesActionPlanning.openURL(handle: "a@b.com", service: "iMessage"), "imessage://a@b.com")
        XCTAssertEqual(MessagesActionPlanning.openURL(handle: "+15551234567", service: "SMS"), "sms://+15551234567")
        XCTAssertNil(MessagesActionPlanning.openURL(handle: "  ", service: "iMessage"))
    }

    func testOutcomeChecksReadTheDatabaseForEachAction() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        let context = try MessageService.actionContext(guid: "M2", store: store, names: nil)
        let row = context.row
        func done(
            _ kind: MessagesActionKind,
            row: MessagesStore.MessageRow,
            mine: MessagesTapbackKind? = nil,
            tapback: MessagesTapbackKind? = nil,
            removing: Bool = false,
            text: String? = nil,
            replies: [MessagesStore.MessageRow] = []
        ) -> Bool {
            MessagesActionPlanning.isDone(
                kind,
                before: context.target,
                now: row,
                myTapbackNow: mine,
                tapback: tapback,
                removing: removing,
                newText: text,
                replies: replies
            )
        }
        XCTAssertFalse(done(.unsend, row: row))
        XCTAssertFalse(done(.edit, row: row, text: "Sounds great"))
        XCTAssertTrue(done(.tapback, row: row, mine: .love, tapback: .love))
        XCTAssertFalse(done(.tapback, row: row, mine: .like, tapback: .love))
        XCTAssertTrue(done(.tapback, row: row, mine: nil, removing: true))
        XCTAssertFalse(done(.tapback, row: row, mine: .love, removing: true))
        XCTAssertFalse(done(.reply, row: row, text: "On my way"))
        let reply = try XCTUnwrap(try store.messages(guids: ["M3"]).first)
        XCTAssertTrue(done(.reply, row: row, text: "Sounds good, see you then", replies: [reply]))
        XCTAssertFalse(done(.reply, row: row, text: "Different", replies: [reply]))
    }

    // MARK: The Messages window

    func testLocateFindsTheBubbleWithoutChangingAnything() async {
        let fake = FakeMessages()
        fake.bubble("Sounds good", y: 300)
        let response = await MessagesActionRunner(ui: fake).run(request(.locate))
        XCTAssertTrue(response.ok, response.error ?? "")
        XCTAssertFalse(response.performed)
        XCTAssertEqual(fake.opened, ["imessage://+15551234567"])
        XCTAssertTrue(fake.keys.isEmpty)
        XCTAssertTrue(response.diagnostics.contains { $0.contains("1 bubble") }, "\(response.diagnostics)")
    }

    func testTheConversationListPreviewIsNotTheMessage() async {
        let fake = FakeMessages()
        // Only the sidebar preview carries the text, so no bubble exists.
        let response = await MessagesActionRunner(ui: fake).run(request(.unsend))
        XCTAssertFalse(response.ok)
        XCTAssertFalse(response.performed)
        XCTAssertTrue(response.error?.contains("isn't in the part of the conversation") == true, response.error ?? "")
    }

    func testUnsendChoosesUndoSendFromTheContextMenu() async {
        let fake = FakeMessages()
        var chosen: [String] = []
        fake.bubble(
            "Sounds good",
            y: 300,
            menu: [("Reply…", true), ("Undo Send", true), ("Edit", true)],
            onChoose: { chosen.append($0) }
        )
        let response = await MessagesActionRunner(ui: fake).run(request(.unsend))
        XCTAssertTrue(response.ok, response.error ?? "")
        XCTAssertTrue(response.performed)
        XCTAssertEqual(chosen, ["Undo Send"])
    }

    func testAGreyedOutMenuItemStopsWithoutActing() async {
        let fake = FakeMessages()
        var chosen: [String] = []
        fake.bubble("Sounds good", y: 300, menu: [("Undo Send", false)], onChoose: { chosen.append($0) })
        let response = await MessagesActionRunner(ui: fake).run(request(.unsend))
        XCTAssertFalse(response.ok)
        XCTAssertFalse(response.performed)
        XCTAssertTrue(chosen.isEmpty)
        XCTAssertTrue(response.error?.contains("greyed out") == true, response.error ?? "")
        XCTAssertEqual(fake.keys, [.escape])
    }

    func testAMissingMenuItemListsWhatTheMenuHas() async {
        let fake = FakeMessages()
        fake.bubble("Sounds good", y: 300, menu: [("Copy", true), ("Forward…", true)])
        let response = await MessagesActionRunner(ui: fake).run(request(.edit, newText: "Sounds great"))
        XCTAssertFalse(response.ok)
        XCTAssertFalse(response.performed)
        XCTAssertTrue(response.error?.contains("Copy, Forward…") == true, response.error ?? "")
    }

    func testReplyUsesACustomActionAndTypesIntoAnEmptyBox() async {
        let fake = FakeMessages()
        let node = fake.bubble(
            "Sounds good",
            y: 300,
            actions: ["AXShowMenu", "Name:Reply\nTarget:0x0\nSelector:(null)"]
        )
        let baseAction = node.onPerform
        node.onPerform = { node, action in
            if action.hasPrefix("Name:Reply") { fake.focused = fake.compose }
            return baseAction?(node, action) ?? true
        }
        let response = await MessagesActionRunner(ui: fake).run(request(.reply, newText: "Same here"))
        XCTAssertTrue(response.ok, response.error ?? "")
        XCTAssertTrue(response.performed)
        XCTAssertEqual(fake.compose.value, "Same here")
        XCTAssertEqual(fake.keys, [.returnKey])
        XCTAssertEqual(node.performed, ["Name:Reply\nTarget:0x0\nSelector:(null)"])
    }

    func testReplyLeavesAnUnsentDraftAlone() async {
        let fake = FakeMessages()
        fake.compose.value = "half-written thought"
        let node = fake.bubble("Sounds good", y: 300, actions: ["Name:Reply\nTarget:0x0"])
        node.onPerform = { _, _ in
            fake.focused = fake.compose
            return true
        }
        let response = await MessagesActionRunner(ui: fake).run(request(.reply, newText: "Same here"))
        XCTAssertFalse(response.ok)
        XCTAssertFalse(response.performed)
        XCTAssertEqual(fake.compose.value, "half-written thought")
        XCTAssertFalse(fake.keys.contains(.returnKey))
        XCTAssertTrue(response.error?.contains("draft") == true, response.error ?? "")
    }

    func testEditTypesOnlyIntoTheFieldHoldingTheOldText() async {
        let fake = FakeMessages()
        let editor = FakeNode(
            "AXTextField",
            frame: CGRect(x: 610, y: 300, width: 200, height: 30),
            value: "Sounds good"
        )
        let node = fake.bubble("Sounds good", y: 300, actions: ["Name:Edit\nTarget:0x0"])
        node.onPerform = { _, _ in
            fake.focused = editor
            return true
        }
        let response = await MessagesActionRunner(ui: fake).run(request(.edit, newText: "Sounds great"))
        XCTAssertTrue(response.ok, response.error ?? "")
        XCTAssertEqual(editor.value, "Sounds great")
        XCTAssertEqual(fake.keys, [.returnKey])

        // The same flow with focus on something else types nothing.
        let other = FakeMessages()
        let stray = FakeNode("AXTextArea", value: "other text")
        let node2 = other.bubble("Sounds good", y: 300, actions: ["Name:Edit\nTarget:0x0"])
        node2.onPerform = { _, _ in
            other.focused = stray
            return true
        }
        let refused = await MessagesActionRunner(ui: other).run(request(.edit, newText: "Sounds great"))
        XCTAssertFalse(refused.ok)
        XCTAssertFalse(refused.performed)
        XCTAssertEqual(stray.value, "other text")
        XCTAssertEqual(other.keys, [.escape])
    }

    func testATextBoxThatRefusesTheTextIsNotSent() async {
        let fake = FakeMessages()
        fake.compose.acceptsValue = false
        let node = fake.bubble("Sounds good", y: 300, actions: ["Name:Reply\nTarget:0x0"])
        node.onPerform = { _, _ in
            fake.focused = fake.compose
            return true
        }
        let response = await MessagesActionRunner(ui: fake).run(request(.reply, newText: "Same here"))
        XCTAssertFalse(response.ok)
        XCTAssertFalse(response.performed)
        XCTAssertFalse(fake.keys.contains(.returnKey))
    }

    func testTapbackPressesTheRightButtonAmongSimilarOnes() async {
        let fake = FakeMessages()
        var pressed: [String] = []
        fake.bubble(
            "Sounds good",
            y: 300,
            menu: [("Tapback…", true)],
            onChoose: { title in
                guard title == "Tapback…" else { return }
                let picker = FakeNode("AXGroup")
                for label in ["Love", "Like", "Dislike", "HaHa", "Exclamation marks", "Question mark"] {
                    let button = FakeNode("AXButton", texts: [label], actions: ["AXPress"])
                    button.onPerform = { button, _ in
                        pressed.append(button.texts[0])
                        return true
                    }
                    picker.add(button)
                }
                fake.window.add(picker)
            }
        )
        let response = await MessagesActionRunner(ui: fake).run(request(.tapback, tapback: .dislike))
        XCTAssertTrue(response.ok, response.error ?? "")
        XCTAssertTrue(response.performed)
        XCTAssertEqual(pressed, ["Dislike"])
    }

    func testTapbackWithoutPickerButtonsFailsAndListsLabels() async {
        let fake = FakeMessages()
        fake.bubble("Sounds good", y: 300, menu: [("Tapback…", true)])
        let response = await MessagesActionRunner(ui: fake).run(request(.tapback, tapback: .love))
        XCTAssertFalse(response.ok)
        XCTAssertFalse(response.performed)
        XCTAssertTrue(response.error?.contains("love button") == true, response.error ?? "")
    }

    func testIdenticalBubblesArePickedByRankFromTheBottom() async {
        let fake = FakeMessages()
        var chosen: [String] = []
        let older = fake.bubble(
            "Sounds good",
            y: 200,
            menu: [("Undo Send", true)],
            onChoose: { _ in chosen.append("older") }
        )
        let newer = fake.bubble(
            "Sounds good",
            y: 400,
            menu: [("Undo Send", true)],
            onChoose: { _ in chosen.append("newer") }
        )
        _ = await MessagesActionRunner(ui: fake).run(request(.unsend, rank: 1))
        XCTAssertEqual(chosen, ["older"])
        XCTAssertEqual(older.performed, ["AXShowMenu"])
        XCTAssertTrue(newer.performed.isEmpty)

        let tooFew = FakeMessages()
        tooFew.bubble("Sounds good", y: 200, menu: [("Undo Send", true)])
        let refused = await MessagesActionRunner(ui: tooFew).run(request(.unsend, rank: 1))
        XCTAssertFalse(refused.ok)
        XCTAssertFalse(refused.performed)
        XCTAssertTrue(refused.error?.contains("can't tell which one") == true, refused.error ?? "")
    }

    func testAWindowForAnotherConversationIsNotTouched() async {
        let fake = FakeMessages(title: "Someone Else")
        var chosen: [String] = []
        fake.bubble("Sounds good", y: 300, menu: [("Undo Send", true)], onChoose: { chosen.append($0) })
        let response = await MessagesActionRunner(ui: fake).run(request(.unsend))
        XCTAssertFalse(response.ok)
        XCTAssertFalse(response.performed)
        XCTAssertTrue(chosen.isEmpty)
        XCTAssertTrue(response.error?.contains("different conversation") == true, response.error ?? "")
    }

    // MARK: XPC and tools

    func testRequestAndResponseSurviveAJSONRoundTrip() throws {
        let original = request(.edit, rank: 2, tapback: nil, newText: "Hello")
        XCTAssertEqual(
            try JSONDecoder().decode(MessagesActionRequest.self, from: JSONEncoder().encode(original)),
            original
        )
        let response = MessagesActionResponse(ok: false, performed: true, error: "x", diagnostics: ["a"])
        XCTAssertEqual(
            try JSONDecoder().decode(MessagesActionResponse.self, from: JSONEncoder().encode(response)),
            response
        )
    }

    func testTheXPCInterfaceStillCarriesOnlyData() {
        _ = NSXPCInterface(with: HomeHelperXPC.self)
        XCTAssertEqual(HomeHelperIdentity.protocolVersion, 10)
    }

    func testActionToolsAreWriteToolsWithShortSettingsText() throws {
        let service = MessageService(confirmer: AlwaysDeclining(), automationCheck: {})
        let names = ["messages_tapback", "messages_reply", "messages_edit", "messages_unsend"]
        XCTAssertTrue(Set(names).isSubset(of: service.writeToolNames))
        for name in names {
            let tool = try XCTUnwrap(service.tools.first { $0.name == name })
            XCTAssertTrue(tool.isWrite)
            XCTAssertEqual(tool.annotations.openWorldHint, true)
            XCTAssertFalse(tool.description.contains("—"), tool.description)
            let first = try XCTUnwrap(tool.description.split(separator: ".", maxSplits: 1).first)
            XCTAssertLessThan(first.count, 100, String(first))
            let encoded = String(decoding: try JSONEncoder().encode(tool.inputSchema), as: UTF8.self)
            XCTAssertTrue(encoded.contains("\"type\":\"object\""), encoded)
            XCTAssertTrue(encoded.contains("\"messageId\""), encoded)
            XCTAssertTrue(encoded.contains("\"dryRun\""), encoded)
        }
        XCTAssertEqual(
            service.listedTools(defaults: try offDefaults()).filter { $0.name.hasPrefix("messages_t") }.map(\.name),
            ["messages_tapback_types"]
        )
    }

    func testArgumentsAreValidated() throws {
        XCTAssertThrowsError(try MessageService.ActionArguments(.unsend, [:]))
        XCTAssertThrowsError(try MessageService.ActionArguments(.tapback, ["messageId": "G"]))
        XCTAssertThrowsError(try MessageService.ActionArguments(.tapback, ["messageId": "G", "tapback": "wow"]))
        XCTAssertThrowsError(try MessageService.ActionArguments(.reply, ["messageId": "G", "text": "  "]))
        let love = try MessageService.ActionArguments(.tapback, ["messageId": "G", "tapback": "Love", "remove": true])
        XCTAssertEqual(love.tapback, .love)
        XCTAssertTrue(love.removing)
        let reply = try MessageService.ActionArguments(.reply, ["messageId": "G", "text": "Hi", "dryRun": true])
        XCTAssertEqual(reply.text, "Hi")
        XCTAssertTrue(reply.dryRun)
    }

    func testTapbackTypesReportTheNewActions() throws {
        let types = try XCTUnwrap(MessageService.tapbackTypes(observed: nil).objectValue)
        let sending = try XCTUnwrap(types["sending"]?.objectValue)
        let can = try XCTUnwrap(sending["canSend"]?.arrayValue).compactMap(\.stringValue)
        XCTAssertEqual(can, ["text", "files", "tapbacks", "threaded replies", "edits", "unsends"])
        let cannot = try XCTUnwrap(sending["cannotSend"]?.arrayValue).compactMap(\.stringValue)
        XCTAssertFalse(cannot.contains("tapbacks"))
        XCTAssertFalse(cannot.contains("edits"))
        XCTAssertTrue(cannot.contains("actions in group chats"))
    }

    private struct AlwaysDeclining: OutboundConfirming {
        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer { .declined }
    }

    private func offDefaults() throws -> UserDefaults {
        let name = "MessagesActionsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        ServiceWrites.setEnabled(false, serviceID: "MessageService", defaults: defaults)
        return defaults
    }
}
