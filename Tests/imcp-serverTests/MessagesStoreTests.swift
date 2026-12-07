import CoreGraphics
import Foundation
import ImageIO
import MCP
import SQLite3
import UniformTypeIdentifiers
import XCTest
import os

private typealias SendError = MessageService.SendError
private typealias AttachmentSendRequest = MessageService.AttachmentSendRequest

final class MessagesStoreTests: XCTestCase {
    // MARK: - attributedBody

    /// Messages archives the body with NSArchiver, as a typedstream; so does this test.
    /// NSArchiver is deprecated, and warnings fail the build, so it is called by name.
    private func archived(_ string: NSAttributedString) -> Data {
        let archiver = NSClassFromString("NSArchiver") as! NSObject.Type
        let selector = NSSelectorFromString("archivedDataWithRootObject:")
        return archiver.perform(selector, with: string)!.takeUnretainedValue() as! Data
    }

    private func key(_ name: String) -> NSAttributedString.Key { NSAttributedString.Key(name) }

    func testBodyTextIsTheWholeStringEvenWhenItLooksLikeAKey() throws {
        let text = "Check the DNS settings, NSA said Attribute 42"
        let body = try XCTUnwrap(MessagesDecoding.body(from: archived(NSAttributedString(string: text))))
        XCTAssertEqual(body.text, text)
        XCTAssertEqual(body.partCount, 1)
    }

    func testBodyReadsMentionsLinksAttachmentsAndTranscripts() throws {
        let string = NSMutableAttributedString(string: "Hey @Jane see https://apple.com \u{FFFC} ok")
        let all = NSRange(location: 0, length: string.length)
        string.addAttribute(key("__kIMMessagePartAttributeName"), value: NSNumber(value: 0), range: all)
        string.addAttribute(
            key("__kIMMentionConfirmedMention"),
            value: "+15551234567" as NSString,
            range: NSRange(location: 4, length: 5)
        )
        string.addAttribute(
            key("__kIMLinkAttributeName"),
            value: NSURL(string: "https://apple.com")!,
            range: NSRange(location: 14, length: 17)
        )
        let attachmentRange = NSRange(location: 32, length: 1)
        string.addAttribute(key("__kIMMessagePartAttributeName"), value: NSNumber(value: 1), range: attachmentRange)
        string.addAttribute(
            key("__kIMFileTransferGUIDAttributeName"),
            value: "at_1_0A1B2C3D-0000-0000-0000-000000000001" as NSString,
            range: attachmentRange
        )
        string.addAttribute(key("IMAudioTranscription"), value: "Call me back" as NSString, range: attachmentRange)

        let body = try XCTUnwrap(MessagesDecoding.body(from: archived(string)))
        XCTAssertEqual(body.text, string.string)
        XCTAssertEqual(body.mentions, [.init(handle: "+15551234567", text: "@Jane")])
        XCTAssertEqual(body.links, ["https://apple.com"])
        XCTAssertEqual(body.attachmentGUIDs, ["at_1_0A1B2C3D-0000-0000-0000-000000000001"])
        XCTAssertEqual(body.transcriptions, ["Call me back"])
        XCTAssertEqual(body.partCount, 2)
        XCTAssertEqual(
            MessagesDecoding.displayText(body.text, attachmentGUIDs: Set(body.attachmentGUIDs)),
            "Hey @Jane see https://apple.com  ok"
        )
    }

    func testBodyOfGarbageIsNil() {
        XCTAssertNil(MessagesDecoding.body(from: Data("not a typedstream".utf8)))
    }

    // MARK: - Tapbacks and replies

    func testTapbackTypesMapToKindsAndRemovals() {
        let expected: [(Int, String, String?)] = [
            (2000, "love", "❤️"), (2001, "like", "👍"), (2002, "dislike", "👎"),
            (2003, "laugh", "😂"), (2004, "emphasize", "‼️"), (2005, "question", "❓"),
            (2007, "sticker", nil), (1000, "sticker", nil),
        ]
        for (type, kind, emoji) in expected {
            XCTAssertEqual(
                MessagesDecoding.tapback(type: type, emoji: nil),
                .init(kind: kind, emoji: emoji, isRemoval: false)
            )
        }
        XCTAssertEqual(
            MessagesDecoding.tapback(type: 2006, emoji: "🔥"),
            .init(kind: "emoji", emoji: "🔥", isRemoval: false)
        )
        XCTAssertEqual(
            MessagesDecoding.tapback(type: 3006, emoji: "🔥"),
            .init(kind: "emoji", emoji: "🔥", isRemoval: true)
        )
        XCTAssertEqual(MessagesDecoding.tapback(type: 3000, emoji: nil)?.isRemoval, true)
        XCTAssertEqual(MessagesDecoding.tapback(type: 3000, emoji: nil)?.kind, "love")
        XCTAssertNil(MessagesDecoding.tapback(type: 0, emoji: nil))
        XCTAssertNil(MessagesDecoding.tapback(type: 2008, emoji: nil))
        XCTAssertNil(MessagesDecoding.tapback(type: 4000, emoji: nil))
    }

    func testAssociatedGUIDsPointAtAMessageAndPart() {
        XCTAssertEqual(MessagesDecoding.associatedTarget("p:2/ABC-DEF")?.guid, "ABC-DEF")
        XCTAssertEqual(MessagesDecoding.associatedTarget("p:2/ABC-DEF")?.part, 2)
        XCTAssertEqual(MessagesDecoding.associatedTarget("bp:ABC-DEF")?.guid, "ABC-DEF")
        XCTAssertEqual(MessagesDecoding.associatedTarget("bp:ABC-DEF")?.part, 0)
        XCTAssertEqual(MessagesDecoding.associatedTarget("ABC-DEF")?.guid, "ABC-DEF")
        XCTAssertNil(MessagesDecoding.associatedTarget(""))
        XCTAssertNil(MessagesDecoding.associatedTarget(nil))
        XCTAssertEqual(MessagesDecoding.threadPart("1:0:12"), 1)
        XCTAssertNil(MessagesDecoding.threadPart(nil))
    }

    func testLaterReactionsReplaceEarlierOnesAndRemovalsTakeThemAway() {
        func event(_ guid: String, _ sender: String, _ type: Int, part: Int = 0) -> ReactionEvent {
            ReactionEvent(
                guid: guid,
                targetGUID: "T",
                part: part,
                sender: sender,
                date: nil,
                tapback: MessagesDecoding.tapback(type: type, emoji: nil)!
            )
        }
        let current = MessagesDecoding.currentReactions([
            event("1", "+1555", 2000),
            event("2", "+1555", 2003),  // replaces the love
            event("3", "me", 2001),
            event("4", "me", 3001),  // takes the like away
            event("5", "+1666", 2004, part: 1),
        ])
        XCTAssertEqual(current["T"]?.map(\.guid), ["2", "5"])
    }

    // MARK: - Services

    func testRCSIsDetectedFromTheServiceOrTheConversationGUID() {
        XCTAssertEqual(MessagesDecoding.serviceName("rcs"), "RCS")
        XCTAssertEqual(MessagesDecoding.serviceName("RCS"), "RCS")
        XCTAssertEqual(MessagesDecoding.serviceName("iMessage"), "iMessage")
        XCTAssertEqual(MessagesDecoding.serviceName("SMS"), "SMS")
        XCTAssertNil(MessagesDecoding.serviceName("any"))
        XCTAssertNil(MessagesDecoding.serviceName(""))
        XCTAssertEqual(MessagesDecoding.chatService(serviceName: nil, guid: "RCS;-;+15551234567"), "RCS")
        XCTAssertEqual(MessagesDecoding.chatService(serviceName: "SMS", guid: "RCS;-;+15551234567"), "SMS")
        XCTAssertNil(MessagesDecoding.chatService(serviceName: nil, guid: "any;-;+15551234567"))
    }

    func testEffectsHaveTheirNames() {
        XCTAssertEqual(MessagesDecoding.effectName("com.apple.MobileSMS.expressivesend.loud"), "Loud")
        XCTAssertEqual(MessagesDecoding.effectName("com.apple.messages.effect.CKConfettiEffect"), "Confetti")
        XCTAssertEqual(MessagesDecoding.effectName("com.example.new"), "com.example.new")
        XCTAssertNil(MessagesDecoding.effectName(nil))
    }

    // MARK: - Edits and previews

    func testEditHistoryAndUnsentPartsAreRead() throws {
        let plist: [String: Any] = [
            "ec": [
                "0": [
                    ["d": 754_000_000.0, "t": archived(NSAttributedString(string: "Helo"))],
                    ["d": 754_000_060.0, "t": archived(NSAttributedString(string: "Hello"))],
                ]
            ],
            "rp": [1],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let info = try XCTUnwrap(MessagesDecoding.editInfo(summaryInfo: data))
        XCTAssertEqual(info.edits.map(\.text), ["Helo", "Hello"])
        XCTAssertEqual(info.edits.map(\.part), [0, 0])
        XCTAssertEqual(info.edits.first?.date, Date(timeIntervalSinceReferenceDate: 754_000_000))
        XCTAssertEqual(info.unsentParts, [1])
    }

    func testDatesOfAnyUnitAreRead() {
        let date = Date(timeIntervalSinceReferenceDate: 754_000_000)
        XCTAssertEqual(MessagesDecoding.appleDate(754_000_000), date)
        XCTAssertEqual(MessagesDecoding.appleDate(754_000_000_000), date)
        XCTAssertEqual(MessagesDecoding.date(754_000_000_000_000_000), date)
        XCTAssertNil(MessagesDecoding.date(0))
    }

    /// Stands in for the link plug-in's payload classes, which are keyed archives.
    @objc(IMCPTestLinkPayload) private final class LinkPayload: NSObject, NSCoding {
        let metadata: LinkMetadata
        init(metadata: LinkMetadata) { self.metadata = metadata }
        func encode(with coder: NSCoder) { coder.encode(metadata, forKey: "richLinkMetadata") }
        required init?(coder: NSCoder) { nil }
    }

    @objc(IMCPTestLinkMetadata) private final class LinkMetadata: NSObject, NSCoding {
        func encode(with coder: NSCoder) {
            coder.encode("Apple" as NSString, forKey: "title")
            coder.encode("Discover the innovative world of Apple." as NSString, forKey: "summary")
            coder.encode(NSURL(string: "https://www.apple.com/")!, forKey: "URL")
        }
        override init() {}
        required init?(coder: NSCoder) { nil }
    }

    func testLinkPreviewIsReadWithoutDecodingArchivedClasses() throws {
        let data = try NSKeyedArchiver.archivedData(
            withRootObject: LinkPayload(metadata: LinkMetadata()),
            requiringSecureCoding: false
        )
        let preview = try XCTUnwrap(MessagesDecoding.linkPreview(payload: data))
        XCTAssertEqual(preview.title, "Apple")
        XCTAssertEqual(preview.summary, "Discover the innovative world of Apple.")
        XCTAssertEqual(preview.url, "https://www.apple.com/")
    }

    // MARK: - Images

    func testHEICImagesBecomeJPEG() throws {
        XCTAssertTrue(MessagesDecoding.needsImageConversion(mimeType: "image/heic", name: nil))
        XCTAssertTrue(MessagesDecoding.needsImageConversion(mimeType: nil, name: "IMG_0001.HEIC"))
        XCTAssertFalse(MessagesDecoding.needsImageConversion(mimeType: "image/jpeg", name: "a.jpg"))

        let context = try XCTUnwrap(
            CGContext(
                data: nil,
                width: 8,
                height: 8,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try XCTUnwrap(context.makeImage())
        let heic = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(heic, UTType.heic.identifier as CFString, 1, nil)
        else { throw XCTSkip("This Mac can't encode HEIC") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw XCTSkip("This Mac can't encode HEIC") }

        let jpeg = try XCTUnwrap(MessagesDecoding.jpegData(fromImage: heic as Data))
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8])
        XCTAssertNil(MessagesDecoding.jpegData(fromImage: Data("no image".utf8)))
    }

    // MARK: - Store

    /// A chat.db with the tables iMCP reads. Some newer columns are left out on purpose,
    /// as an older macOS lacks them, and the store must read them as NULL.
    private func makeDatabase() throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-\(UUID().uuidString).db").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func exec(_ sql: String) {
            var error: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
                XCTFail(error.map { String(cString: $0) } ?? "sqlite error")
            }
        }
        exec(
            """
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
                date_edited INTEGER DEFAULT 0, date_retracted INTEGER DEFAULT 0, message_summary_info BLOB, cache_has_attachments INTEGER DEFAULT 0);
            CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, transfer_name TEXT,
                mime_type TEXT, total_bytes INTEGER);
            CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);

            INSERT INTO handle VALUES (1, '+15551230001', '+15551230001', 'iMessage');
            INSERT INTO handle VALUES (2, '+15551230002', '+15551230002', 'RCS');
            INSERT INTO chat VALUES (1, 'iMessage;+;chat100', 'Climbing', 'chat100', 43, 'iMessage');
            INSERT INTO chat VALUES (2, 'RCS;-;+15551230002', NULL, '+15551230002', 45, NULL);
            INSERT INTO chat_handle_join VALUES (1, 1), (1, 2), (2, 2);

            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service, is_read)
                VALUES (1, 'M1', 'Who is in for Saturday?', 100000000000000000, 0, 1, 'iMessage', 1);
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service, is_read, is_delivered,
                thread_originator_guid, thread_originator_part)
                VALUES (2, 'M2', 'Me!', 100000001000000000, 1, 0, 'iMessage', 1, 1, 'M1', '0:0:23');
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service,
                associated_message_guid, associated_message_type)
                VALUES (3, 'R1', 'Loved “Who is in for Saturday?”', 100000002000000000, 0, 2, 'RCS', 'p:0/M1', 2000);
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service,
                associated_message_guid, associated_message_type)
                VALUES (4, 'R2', 'Liked “Me!”', 100000003000000000, 1, 0, 'iMessage', 'p:0/M2', 2001);
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service,
                associated_message_guid, associated_message_type)
                VALUES (5, 'R3', 'Removed a like from “Me!”', 100000004000000000, 1, 0, 'iMessage', 'p:0/M2', 3001);
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service, item_type)
                VALUES (6, 'G1', NULL, 100000005000000000, 1, 0, 'iMessage', 2);
            INSERT INTO message (ROWID, guid, text, attributedBody, date, is_from_me, handle_id, service, is_read)
                VALUES (7, 'S1', NULL, ?, 100000006000000000, 0, 2, 'rcs', 0);
            INSERT INTO message (ROWID, guid, text, date, is_from_me, handle_id, service, is_read,
                cache_has_attachments)
                VALUES (8, 'A1', '\u{FFFC}', 100000007000000000, 0, 2, 'rcs', 0, 1);
            INSERT INTO attachment VALUES (1, 'ATT1', '~/Library/Messages/Attachments/ab/01/x/IMG_1.HEIC',
                'IMG_1.HEIC', 'image/heic', 2048);
            INSERT INTO message_attachment_join VALUES (8, 1);
            INSERT INTO chat_message_join VALUES (1, 1), (1, 2), (1, 3), (1, 4), (1, 5), (1, 6), (2, 7), (2, 8);
            """
        )
        // The RCS message keeps its text only in attributedBody.
        var stmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "UPDATE message SET attributedBody = ? WHERE guid = 'S1'", -1, &stmt, nil),
            SQLITE_OK
        )
        let body = archived(NSAttributedString(string: "Running LATE, sorry"))
        _ = body.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32($0.count), nil) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        sqlite3_finalize(stmt)
        return path
    }

    func testMessagesLeaveOutReactionsAndGroupEvents() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        let rows = try store.snapshot { try store.messages(.init(), limit: 50) }
        XCTAssertEqual(rows.map(\.guid), ["A1", "S1", "M2", "M1"])
        XCTAssertEqual(rows.first { $0.guid == "S1" }?.body.text, "Running LATE, sorry")
        XCTAssertEqual(rows.first { $0.guid == "S1" }?.serviceName, "RCS")
        XCTAssertEqual(rows.first { $0.guid == "M2" }?.threadOriginatorGUID, "M1")
        XCTAssertEqual(rows.first { $0.guid == "M2" }?.isFromMe, true)
        XCTAssertEqual(rows.first { $0.guid == "M1" }?.date, Date(timeIntervalSinceReferenceDate: 100_000_000))
    }

    func testThreadRootFindsRepliesOnlyInTheRootsConversation() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        var filter = MessagesStore.MessageFilter()
        filter.threadOriginatorGUID = "M1"
        filter.chatGUIDs = ["iMessage;+;chat100"]
        XCTAssertEqual(try store.snapshot { try store.messages(filter, limit: 50) }.map(\.guid), ["M2"])
        filter.chatGUIDs = ["RCS;-;+15551230002"]
        XCTAssertEqual(try store.snapshot { try store.messages(filter, limit: 50) }.map(\.guid), [])
    }

    func testReactionsAttachToTheirTargetWithWhoReacted() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        let events = try store.reactions(to: ["M1", "M2"])
        let current = MessagesDecoding.currentReactions(events)
        XCTAssertEqual(current["M1"]?.map(\.sender), ["+15551230002"])
        XCTAssertEqual(current["M1"]?.first?.tapback.kind, "love")
        XCTAssertNil(current["M2"], "the like was removed")
        XCTAssertEqual(try store.replyCounts(of: ["M1", "M2"]), ["M1": 1])
    }

    func testSearchFindsTextKeptOnlyInTheAttributedBody() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        var filter = MessagesStore.MessageFilter()
        filter.search = "running late"
        XCTAssertEqual(try store.messages(filter, limit: 10).map(\.guid), ["S1"])
        filter.search = "saturday"
        XCTAssertEqual(try store.messages(filter, limit: 10).map(\.guid), ["M1"])
        filter.search = "100%"
        XCTAssertEqual(try store.messages(filter, limit: 10).map(\.guid), [])
    }

    func testFiltersByConversationPeopleAndReadState() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        var filter = MessagesStore.MessageFilter()
        filter.chatGUIDs = ["iMessage;+;chat100"]
        XCTAssertEqual(try store.messages(filter, limit: 10).map(\.guid), ["M2", "M1"])

        filter = .init()
        filter.handles = try store.handles(matching: ["(555) 123-0001"])
        XCTAssertEqual(filter.handles, ["+15551230001"])
        // Their message, and mine in a conversation with them.
        XCTAssertEqual(try store.messages(filter, limit: 10).map(\.guid), ["M2", "M1"])

        filter = .init()
        filter.isRead = false
        XCTAssertEqual(try store.messages(filter, limit: 10).map(\.guid), ["A1", "S1"])
        filter.isRead = nil
        filter.isFromMe = true
        XCTAssertEqual(try store.messages(filter, limit: 10).map(\.guid), ["M2"])
    }

    func testChatsHaveParticipantsUnreadCountsAndTheirLastRealMessage() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        let chats = try store.snapshot { try store.chats() }
        XCTAssertEqual(chats.map(\.guid), ["RCS;-;+15551230002", "iMessage;+;chat100"])

        let rcs = chats[0]
        XCTAssertFalse(rcs.isGroup)
        XCTAssertEqual(rcs.service, "RCS")
        XCTAssertEqual(rcs.unreadCount, 2)
        XCTAssertEqual(rcs.lastMessage?.guid, "A1")

        let group = chats[1]
        XCTAssertTrue(group.isGroup)
        XCTAssertEqual(group.displayName, "Climbing")
        XCTAssertEqual(group.participants, ["+15551230001", "+15551230002"])
        XCTAssertEqual(group.unreadCount, 0)
        XCTAssertEqual(group.lastMessage?.guid, "M2", "reactions and the rename are not the last message")
    }

    func testFetchedMessagesCarryReactionsRepliesAndAttachmentsButNoPaths() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        let rows = try store.messages(.init(), limit: 10)
        let described = try MessageService.describe(rows, in: store, includeAttachments: true, names: nil)
        let byID = Dictionary(uniqueKeysWithValues: described.map { ($0["@id"]!.stringValue!, $0) })

        let original = try XCTUnwrap(byID["M1"])
        XCTAssertEqual(original["replyCount"], .int(1))
        let reaction = try XCTUnwrap(original["reaction"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(reaction["kind"], "love")
        XCTAssertEqual(reaction["agent"]?.objectValue?["@id"], "+15551230002")

        let reply = try XCTUnwrap(byID["M2"]?["replyTo"]?.objectValue)
        XCTAssertEqual(reply["@id"], "M1")
        XCTAssertEqual(reply["text"], "Who is in for Saturday?")
        XCTAssertEqual(byID["M2"]?["sender"]?.objectValue?["@id"], "me")
        XCTAssertEqual(byID["M2"]?["isFromMe"], true)

        XCTAssertEqual(byID["S1"]?["service"], "RCS")
        let attachment = try XCTUnwrap(byID["A1"]?["attachment"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(attachment["@id"], "ATT1")
        XCTAssertEqual(attachment["name"], "IMG_1.HEIC")
        XCTAssertEqual(byID["A1"]?["text"], "")
        let encoded = String(
            decoding: try JSONEncoder().encode(Value.array(described.map { .object($0) })),
            as: UTF8.self
        )
        XCTAssertFalse(encoded.contains("Library/Messages"), "results must never name a file on this Mac")

        let first = described.first { $0["isPartOf"]?.objectValue?["participant"] != nil }
        XCTAssertNotNil(first, "the first message of a conversation describes it")
    }

    // MARK: - Sending files

    func testAttachmentRequestsTakeBytesAndAPlainFileName() throws {
        let content = Data("hello".utf8).base64EncodedString()
        let request = try AttachmentSendRequest(
            arguments: ["chatId": "iMessage;+;chat100", "name": "../../notes/report.pdf", "base64": .string(content)]
        )
        XCTAssertEqual(request.name, "report.pdf")
        XCTAssertEqual(request.content, Data("hello".utf8))
        XCTAssertEqual(request.destination, .chat("iMessage;+;chat100"))
        XCTAssertEqual(request.mimeType, "application/pdf")

        XCTAssertNil(AttachmentSendRequest.fileName(".hidden"))
        XCTAssertNil(AttachmentSendRequest.fileName("/"))
        XCTAssertEqual(AttachmentSendRequest.fileName("a:b.txt"), "a-b.txt")

        let invalid: [[String: Value]] = [
            ["recipient": "+15551234567", "base64": .string(content)],
            ["recipient": "+15551234567", "name": "a.txt"],
            ["recipient": "+15551234567", "name": "a.txt", "base64": ""],
            ["name": "a.txt", "base64": .string(content)],
            ["chatId": "iMessage;+;chat100", "service": "SMS", "name": "a.txt", "base64": .string(content)],
        ]
        for arguments in invalid {
            XCTAssertThrowsError(try AttachmentSendRequest(arguments: arguments), "\(arguments)")
        }
    }

    func testAttachmentEventsPassTheFileAsAFileURL() throws {
        let request = AttachmentSendRequest(
            destination: .recipient("+15551234567", .RCS),
            name: "a.jpg",
            content: Data([1])
        )
        let url = URL(fileURLWithPath: "/tmp/x/a.jpg")
        let event = request.subroutine(file: url).event()
        let parameters = try XCTUnwrap(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
        XCTAssertEqual(event.paramDescriptor(forKeyword: 0x736E_616D)?.stringValue, "sendfiletoparticipant")
        XCTAssertEqual(parameters.atIndex(1)?.fileURLValue, url)
        XCTAssertEqual(parameters.atIndex(2)?.stringValue, "+15551234567")
        XCTAssertTrue(MessageService.sendScriptSource.contains("on sendFileToChat(theFile, chatID)"))
        XCTAssertTrue(
            MessageService.sendScriptSource.contains("on sendFileToParticipant(theFile, recipientHandle, serviceType)")
        )
    }

    func testStagedFilesGetAFolderOfTheirOwnAndAreFoundAfterSending() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let request = AttachmentSendRequest(
            destination: .chat("iMessage;+;chat100"),
            name: "a.jpg",
            content: Data([1, 2])
        )
        let staged = try MessageService.stage(request, in: directory)
        XCTAssertEqual(staged.lastPathComponent, "a.jpg")
        XCTAssertEqual(try Data(contentsOf: staged), Data([1, 2]))
        XCTAssertNotEqual(try MessageService.stage(request, in: directory), staged)

        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        let message = try XCTUnwrap(store.messages(guids: ["M2"]).first)
        func attachment(_ filename: String, _ name: String) -> MessagesStore.AttachmentRow {
            .init(
                messageRowID: message.rowID,
                guid: UUID().uuidString,
                filename: filename,
                transferName: name,
                mimeType: nil,
                uti: nil,
                totalBytes: 2,
                isSticker: false,
                createdAt: nil
            )
        }
        let folder = staged.deletingLastPathComponent().lastPathComponent
        let found = MessageService.sentAttachmentMessage(
            for: request,
            staged: staged,
            among: [(message, [attachment("~/Library/Messages/Attachments/iMCP/\(folder)/a.jpg", "a.jpg")])]
        )
        XCTAssertEqual(found?.guid, "M2")
        let ambiguous = MessageService.sentAttachmentMessage(
            for: request,
            staged: staged,
            among: [(message, [attachment("/other/a.jpg", "a.jpg")]), (message, [attachment("/x/a.jpg", "a.jpg")])]
        )
        XCTAssertNil(ambiguous)
    }

    // MARK: - Allow tools that make changes and the confirmation

    private final class Recording: OutboundConfirming, @unchecked Sendable {
        private let answer: OutboundConfirmationAnswer
        private let asked = OSAllocatedUnfairLock(initialState: [OutboundConfirmationRequest]())
        var requests: [OutboundConfirmationRequest] { asked.withLock { $0 } }
        init(_ answer: OutboundConfirmationAnswer) { self.answer = answer }
        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            asked.withLock { $0.append(request) }
            return answer
        }
    }

    private func writesDefaults(enabled: Bool?) throws -> UserDefaults {
        let name = "MessagesStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        if let enabled {
            ServiceWrites.setEnabled(enabled, serviceID: "MessageService", defaults: defaults)
        }
        return defaults
    }

    private let fileArguments: [String: Value] = [
        "recipient": "+15551234567",
        "name": "photo.jpg",
        "base64": .string(Data([0xFF, 0xD8, 0xFF]).base64EncodedString()),
    ]

    func testReadToolsAreReadOnlyAndFileSendingIsAWrite() throws {
        let service = MessageService(confirmer: Recording(.approved), automationCheck: {})
        for name in [
            "messages_chats", "messages_fetch", "messages_attachment_read", "messages_attachments",
            "messages_export", "messages_tapback_types",
        ] {
            let tool = try XCTUnwrap(service.tools.first { $0.name == name }, name)
            XCTAssertEqual(tool.annotations.readOnlyHint, true, name)
        }
        let send = try XCTUnwrap(service.tools.first { $0.name == "messages_send_attachment" })
        XCTAssertEqual(send.annotations.readOnlyHint, false)
        XCTAssertEqual(send.annotations.destructiveHint, true)
        XCTAssertTrue(send.description.contains("doesn't read files on this Mac by path"), send.description)
        let text = try XCTUnwrap(service.tools.first { $0.name == "messages_send" })
        XCTAssertTrue(text.description.contains("tapback"), text.description)
    }

    func testWithWritesOffFileSendingIsHiddenAndRefusedWithoutAsking() async throws {
        let confirmer = Recording(.approved)
        let service = MessageService(confirmer: confirmer, automationCheck: {})
        let defaults = try writesDefaults(enabled: nil)
        let listed = Set(service.listedTools(defaults: defaults).map(\.name))
        XCTAssertFalse(listed.contains("messages_send_attachment"))
        XCTAssertTrue(listed.contains("messages_chats"))
        do {
            _ = try await service.call(tool: "messages_send_attachment", with: fileArguments, defaults: defaults)
            XCTFail("expected the call to be refused")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "messages_send_attachment"))
        }
        XCTAssertTrue(confirmer.requests.isEmpty)
    }

    /// A decline can't reach Messages or write the file, so this runs the real tool.
    func testDeclinedFileSendAsksOnceAndShowsTheFile() async throws {
        let confirmer = Recording(.declined)
        let service = MessageService(confirmer: confirmer, automationCheck: {})
        do {
            _ = try await service.call(
                tool: "messages_send_attachment",
                with: fileArguments,
                defaults: try writesDefaults(enabled: true)
            )
            XCTFail("expected a decline")
        } catch {
            XCTAssertEqual(error as? OutboundConfirmationError, .declined(action: "Send Attachment"))
        }
        let request = try XCTUnwrap(confirmer.requests.first)
        XCTAssertEqual(confirmer.requests.count, 1)
        XCTAssertEqual(request.details.map(\.label), ["To", "Service", "File", "Type", "Size"])
        XCTAssertEqual(request.details.map(\.value).prefix(4), ["+15551234567", "iMessage", "photo.jpg", "image/jpeg"])
    }

    // MARK: - More reads

    func testAttachmentKindsFilterMessagesInSQLAndSwift() throws {
        XCTAssertEqual(MessagesDecoding.attachmentKind(mimeType: "image/heic", uti: nil, isSticker: false), .image)
        XCTAssertEqual(MessagesDecoding.attachmentKind(mimeType: "image/png", uti: nil, isSticker: true), .sticker)
        XCTAssertEqual(
            MessagesDecoding.attachmentKind(mimeType: nil, uti: "com.apple.coreaudio-format", isSticker: false),
            .audio
        )
        XCTAssertEqual(MessagesDecoding.attachmentKind(mimeType: "video/quicktime", uti: nil, isSticker: false), .video)
        XCTAssertEqual(MessagesDecoding.attachmentKind(mimeType: "application/pdf", uti: nil, isSticker: false), .file)

        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        var filter = MessagesStore.MessageFilter()
        filter.attachmentKinds = [.image]
        XCTAssertEqual(try store.messages(filter, limit: 10).map(\.guid), ["A1"])
        filter.attachmentKinds = [.video, .file, .sticker]
        XCTAssertEqual(try store.messages(filter, limit: 10).map(\.guid), [])
    }

    func testGroupEventsAppearOnlyWhenAskedFor() throws {
        XCTAssertEqual(MessagesDecoding.eventType(itemType: 1, actionType: 0, groupTitle: nil), "participantAdded")
        XCTAssertEqual(MessagesDecoding.eventType(itemType: 1, actionType: 1, groupTitle: nil), "participantRemoved")
        XCTAssertEqual(MessagesDecoding.eventType(itemType: 2, actionType: 0, groupTitle: "Crag Rats"), "renamed")
        XCTAssertEqual(MessagesDecoding.eventType(itemType: 3, actionType: 0, groupTitle: nil), "participantLeft")
        XCTAssertNil(MessagesDecoding.eventType(itemType: 0, actionType: 0, groupTitle: nil))

        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        var filter = MessagesStore.MessageFilter()
        filter.chatGUIDs = ["iMessage;+;chat100"]
        filter.includeEvents = true
        let rows = try store.messages(filter, limit: 10)
        XCTAssertEqual(rows.map(\.guid), ["G1", "M2", "M1"], "reactions stay out")
        // This chat.db has no group_title column, so the rename reads as a removed name.
        let described = try MessageService.describe(rows, in: store, includeAttachments: false, names: nil)
        XCTAssertEqual(described.first?["event"], "nameRemoved")
    }

    func testAutomaticServiceFollowsHistory() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        XCTAssertEqual(try store.historyService(for: ["+15551230002"])?.service, "RCS")
        XCTAssertEqual(try store.historyService(for: ["+15551230001"])?.service, "iMessage")
        XCTAssertNil(try store.historyService(for: ["+15559999999"]))

        let request = OutboundConfirmationRequest(action: "Send Message", clientName: nil, details: [], body: "Hi")
        let explained = MessageService.explaining(request, serviceReason: "Chose RCS because of history.")
        XCTAssertEqual(explained.details.map(\.label), ["Service choice"])
        XCTAssertEqual(explained.body, "Hi")
        XCTAssertEqual(MessageService.explaining(request, serviceReason: nil).details.count, 0)

        let send = try XCTUnwrap(MessageService.shared.tools.first { $0.name == "messages_send" })
        let encoded = String(decoding: try JSONEncoder().encode(send.inputSchema), as: UTF8.self)
        XCTAssertTrue(encoded.contains("\"auto\""), encoded)
    }

    func testTapbackTypesReportAppleSupportHistoryAndWhatCantBeSent() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        let counts = try store.reactionCounts()
        XCTAssertEqual(counts["RCS"], ["love": 1])
        XCTAssertEqual(counts["iMessage"], ["like": 1])

        let types = try XCTUnwrap(MessageService.tapbackTypes(observed: counts).objectValue)
        let services = try XCTUnwrap(types["@graph"]?.arrayValue).compactMap(\.objectValue)
        XCTAssertEqual(services.map { $0["service"] }, ["iMessage", "RCS", "SMS"])
        XCTAssertEqual(services[0]["tapback"]?.arrayValue?.count, 6)
        XCTAssertEqual(services[1]["observed"]?.objectValue?["love"], .int(1))
        let cannot = try XCTUnwrap(types["sending"]?.objectValue?["cannotSend"]?.arrayValue)
        XCTAssertTrue(cannot.contains("tapbacks"))
        XCTAssertTrue(cannot.contains("threaded replies"))
        XCTAssertTrue(cannot.contains("edits"))
        XCTAssertTrue(cannot.contains("unsends"))
        let can = try XCTUnwrap(types["sending"]?.objectValue?["canSend"]?.arrayValue)
        XCTAssertEqual(can, ["text", "files"])
    }

    // MARK: - App messages and stickers

    func testPollsReadOptionsAndVotesFromTheirDataURL() throws {
        let json: [String: Any] = [
            "item": [
                "orderedPollOptions": [
                    ["optionIdentifier": "A", "creatorHandle": "+15551230001", "text": "Saturday"],
                    ["optionIdentifier": "B", "creatorHandle": "+15551230001", "text": "Sunday"],
                ],
                "votes": [["participantHandle": "+15551230002", "voteOptionIdentifier": "B"]],
            ]
        ]
        let encoded = try JSONSerialization.data(withJSONObject: json).base64EncodedString()
        let poll = try XCTUnwrap(MessagesDecoding.poll(url: "data:,\(encoded)?v=1"))
        XCTAssertEqual(poll.options.map(\.text), ["Saturday", "Sunday"])
        XCTAssertEqual(poll.votes, [.init(handle: "+15551230002", optionID: "B")])
        XCTAssertNil(MessagesDecoding.poll(url: "https://example.com"))
    }

    func testAppBalloonsCheckInsAndStickersAreNamed() throws {
        XCTAssertEqual(MessagesDecoding.appKind("com.apple.messages.Polls")?.kind, "poll")
        XCTAssertEqual(
            MessagesDecoding.appKind(
                "com.apple.messages.MSMessageExtensionBalloonPlugin:0000000000:com.apple.SafetyMonitorApp.SafetyMonitorMessages"
            )?.kind,
            "checkIn"
        )
        XCTAssertEqual(MessagesDecoding.appKind("com.example.game")?.name, "com.example.game")
        XCTAssertNil(MessagesDecoding.appKind(nil))

        let expected = try XCTUnwrap(MessagesDecoding.checkIn(url: "sms:?estimatedEndTime=1764547200.0&messageType=1"))
        XCTAssertEqual(expected.status, "expected")
        XCTAssertEqual(expected.date, Date(timeIntervalSince1970: 1_764_547_200))
        XCTAssertEqual(MessagesDecoding.checkIn(url: "sms:?sendDate=1764547200")?.status, "checkedIn")
        XCTAssertNil(MessagesDecoding.checkIn(url: "https://example.com"))

        func plist(_ value: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        }
        XCTAssertEqual(
            MessagesDecoding.stickerSource(userInfo: try plist(["pid": "com.apple.messages.genmoji"])),
            "genmoji"
        )
        XCTAssertEqual(
            MessagesDecoding.stickerSource(userInfo: try plist(["pid": "com.apple.Jellyfish.Animoji"])),
            "memoji"
        )
        XCTAssertEqual(
            MessagesDecoding.stickerSource(userInfo: try plist(["pid": "com.example.stickers"])),
            "appSticker"
        )
        XCTAssertEqual(MessagesDecoding.attributionName(try plist(["name": "Stickerpack"])), "Stickerpack")
    }

    /// Stands in for an app message's payload: its own keys, and a userInfo dictionary.
    @objc(IMCPTestAppPayload) private final class AppPayload: NSObject, NSCoding {
        func encode(with coder: NSCoder) {
            coder.encode("Table for 4 at 7:30" as NSString, forKey: "ldtext")
            coder.encode("OpenTable" as NSString, forKey: "an")
            coder.encode(["caption": "Reservation", "subcaption": "Friday"] as NSDictionary, forKey: "userInfo")
        }
        override init() {}
        required init?(coder: NSCoder) { nil }
    }

    func testAppMessagesReadTitlesAndCaptionsFromKeyedArchives() throws {
        let data = try NSKeyedArchiver.archivedData(withRootObject: AppPayload(), requiringSecureCoding: false)
        let message = try XCTUnwrap(MessagesDecoding.appMessage(payload: data))
        XCTAssertEqual(message.title, "Table for 4 at 7:30")
        XCTAssertEqual(message.appName, "OpenTable")
        XCTAssertEqual(message.caption, "Reservation")
        XCTAssertEqual(message.subtitle, "Friday")
    }

    // MARK: - Export

    func testMarkdownExportReadsLikeTheConversation() throws {
        let store = try MessagesStore(path: try makeDatabase(), immutable: false)
        defer { store.close() }
        var filter = MessagesStore.MessageFilter()
        filter.chatGUIDs = ["iMessage;+;chat100"]
        let rows = try store.messages(filter, limit: 10)
        let described = try MessageService.describe(
            Array(rows.reversed()),
            in: store,
            includeAttachments: true,
            names: nil
        )
        let chat = try XCTUnwrap(store.chatRows(guids: ["iMessage;+;chat100"]).values.first)
        let markdown = MessageService.markdown(
            conversation: MessageService.conversationObject(chat, names: nil),
            messages: described
        )
        XCTAssertTrue(markdown.hasPrefix("# Climbing\n"), markdown)
        XCTAssertTrue(markdown.contains("- Participants: +15551230001, +15551230002"), markdown)
        XCTAssertTrue(markdown.contains("Who is in for Saturday?"), markdown)
        XCTAssertTrue(markdown.contains("Reactions: ❤️ +15551230002"), markdown)
        XCTAssertTrue(markdown.contains("> ↪ +15551230001: Who is in for Saturday?"), markdown)
        XCTAssertLessThan(
            try XCTUnwrap(markdown.range(of: "Who is in for Saturday?")).lowerBound,
            try XCTUnwrap(markdown.range(of: "**Me**")).lowerBound,
            "oldest first"
        )
        XCTAssertEqual(MessageService.exportFileName("Crag/Rats: 2026"), "Crag-Rats- 2026.md")
    }

    func testListingReportsTheFileSizeOnDiskAndFallsBackToTheDatabaseCount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a.bin")
        try Data(count: 112_750).write(to: file)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bin")
        try Data(count: 9).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }

        func attachment(_ guid: String, _ filename: String?) -> MessagesStore.AttachmentRow {
            .init(
                messageRowID: 1,
                guid: guid,
                filename: filename,
                transferName: nil,
                mimeType: nil,
                uti: nil,
                totalBytes: 111_180,
                isSticker: false,
                createdAt: nil
            )
        }
        let rows = [
            attachment("onDisk", file.path),
            attachment("missing", root.appendingPathComponent("gone.bin").path),
            attachment("outside", outside.path),
            attachment("noPath", nil),
        ]

        let sizes = MessageService.onDiskSizes(of: rows, under: root.resolvingSymlinksInPath().path)
        XCTAssertEqual(sizes, ["onDisk": 112_750], "Only a readable file inside the root has a size")

        let listed = MessageService.attachmentObject(rows[0], onDiskSize: sizes["onDisk"])
        XCTAssertEqual(listed.objectValue?["contentSize"]?.intValue, 112_750)
        let fallback = MessageService.attachmentObject(rows[1], onDiskSize: sizes["missing"])
        XCTAssertEqual(fallback.objectValue?["contentSize"]?.intValue, 111_180)
    }
}

final class MessagesFileStagingTests: XCTestCase {
    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testTheFolderIsFixedUnderTheHomeFolder() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        XCTAssertEqual(
            MessagesFileStaging.directory(home: home).path,
            "/Users/someone/Library/Messages/Attachments/iMCP"
        )
    }

    func testNamesThatCouldLeaveTheirFolderAreRefused() {
        for name in ["", ".", "..", "../x", "a/b", "a:b", "bad\0name", String(repeating: "a", count: 256)] {
            XCTAssertFalse(MessagesFileStaging.isValidName(name), name)
        }
        for name in ["photo.jpg", "my file (1).png", "..hidden"] {
            XCTAssertTrue(MessagesFileStaging.isValidName(name), name)
        }
        let directory = makeDirectory()
        XCTAssertThrowsError(try MessagesFileStaging.stage(name: "../x", content: Data(), in: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testRemoveOnlyTouchesAFolderThatStageMade() throws {
        let directory = makeDirectory()
        let staged = try MessagesFileStaging.stage(name: "a.png", content: Data([1]), in: directory)
        XCTAssertEqual(
            MessagesFileStaging.stagedFolder(of: staged.path, in: directory)?.lastPathComponent,
            staged.deletingLastPathComponent().lastPathComponent
        )
        // Not directly in a UUID folder under the staging directory.
        for path in [
            directory.path,
            directory.appendingPathComponent("a.png").path,
            staged.deletingLastPathComponent().path,
            staged.deletingLastPathComponent().appendingPathComponent("x/y.png").path,
            staged.deletingLastPathComponent().appendingPathComponent("../../outside.png").path,
            "/etc/hosts",
        ] {
            XCTAssertThrowsError(try MessagesFileStaging.remove(path: path, in: directory), path)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        try MessagesFileStaging.remove(path: staged.path, in: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    func testStagingSweepsOldFoldersAndKeepsNewOnesAndStrangers() throws {
        let directory = makeDirectory()
        let old = try MessagesFileStaging.stage(name: "old.png", content: Data([1]), in: directory)
        let stranger = directory.appendingPathComponent("not-a-uuid", isDirectory: true)
        try FileManager.default.createDirectory(at: stranger, withIntermediateDirectories: true)
        // An hour and a minute later, a new file is staged: the old folder goes, the stranger stays.
        let later = Date().addingTimeInterval(MessagesFileStaging.retention + 60)
        let fresh = try MessagesFileStaging.stage(name: "new.png", content: Data([2]), in: directory, now: later)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stranger.path))
        // Within the hour nothing is swept.
        let soon = try MessagesFileStaging.stage(name: "soon.png", content: Data([3]), in: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: soon.path))
    }

    func testRequestsRoundTripAndReportErrorsAsResponses() throws {
        let request = StageFileRequest(operation: .stage, name: "a.png", content: Data([1, 2, 3]))
        XCTAssertEqual(try JSONDecoder().decode(StageFileRequest.self, from: JSONEncoder().encode(request)), request)
        let directory = makeDirectory()
        let staged = MessagesFileStaging.perform(request, in: directory)
        let path = try XCTUnwrap(staged.path)
        XCTAssertNil(staged.error)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data([1, 2, 3]))
        XCTAssertNil(MessagesFileStaging.perform(.init(operation: .remove, path: path), in: directory).error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertNotNil(MessagesFileStaging.perform(.init(operation: .stage, name: "a.png"), in: directory).error)
        XCTAssertNotNil(MessagesFileStaging.perform(.init(operation: .remove, path: "/etc/hosts"), in: directory).error)
    }

    func testTheHelperInterfaceStillCarriesOnlyDataAndClosures() {
        _ = NSXPCInterface(with: HomeHelperXPC.self)
    }
}
