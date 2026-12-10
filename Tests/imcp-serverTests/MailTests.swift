import Foundation
import Envelope
import MCP
import SQLite3
import XCTest

final class MailTests: XCTestCase {
    func testPackageErrorsPreserveToolGuidance() throws {
        XCTAssertThrowsError(try MailService.shared.mailboxID(from: "INBOX")) { error in
            let description = String(describing: MailToolError(underlying: error))
            XCTAssertTrue(description.contains("@id"))
            XCTAssertTrue(description.contains("\"V10:12\""))
            XCTAssertTrue(description.contains("url field"))
        }
        XCTAssertEqual(try MailService.shared.mailboxID(from: "V10:12").description, "V10:12")
        XCTAssertThrowsError(try MailService.shared.mailboxID(from: "12"))
        XCTAssertEqual(
            String(
                describing: MailToolError(underlying: Envelope.Message.FetchRequest.ValidationError.limitOutOfRange)
            ),
            "Invalid argument: limit must be 1 through 100"
        )
        XCTAssertTrue(MailToolError(underlying: Envelope.MailError.databaseBusy).localizedDescription.contains("iMCP"))
    }

    func testSearchPageValueWithoutCount() {
        let value = Envelope.Store.SearchResult.pageValue(records: [], nextCursor: nil, indexedMessageCount: nil)
        let localIndex = value.objectValue?["localIndex"]?.objectValue
        XCTAssertEqual(localIndex?["indexedMessageCount"], .null)
        XCTAssertEqual(localIndex?["syncStatus"], "unknown")
        XCTAssertTrue(localIndex?["description"]?.stringValue?.contains("could not be counted") ?? false)
        XCTAssertEqual(value.objectValue?["itemListElement"], .array([]))
        XCTAssertEqual(value.objectValue?["nextCursor"], .null)
    }

    func testSearchPageValueWithCount() {
        let value = Envelope.Store.SearchResult.pageValue(records: [], nextCursor: nil, indexedMessageCount: 42)
        let localIndex = value.objectValue?["localIndex"]?.objectValue
        XCTAssertEqual(localIndex?["indexedMessageCount"], .int(42))
        XCTAssertTrue(localIndex?["description"]?.stringValue?.contains("before search filters") ?? false)
    }

    func testCompositionEncodingAndFailure() throws {
        let composition = MailComposition(
            to: "a@example.com,b@example.com",
            cc: "c@example.com",
            bcc: "d@example.com",
            subject: "A & B?#% café",
            body: "one\ntwo &+?#%"
        )
        let url = try composition.url
        XCTAssertTrue(url.absoluteString.hasPrefix("mailto:a%40example.com,b%40example.com?cc=c%40example.com&bcc="))
        XCTAssertTrue(url.absoluteString.contains("subject=A%20%26%20B%3F%23%25%20caf%C3%A9"))
        XCTAssertTrue(url.absoluteString.contains("body=one%0D%0Atwo%20%26%2B%3F%23%25"))
        XCTAssertThrowsError(try MailComposition(to: "a@example.com\r\nBcc: x@example.com").url)
        XCTAssertThrowsError(try MailComposition(subject: "Hi\nBcc: x").url)
        XCTAssertThrowsError(try composition.open(using: { _ in false })) { error in
            XCTAssertEqual(error as? MailError, .composeFailed)
            XCTAssertEqual(
                String(describing: error),
                "The default email app could not open the compose URL."
            )
        }
        var opened: URL?
        try composition.open {
            opened = $0; return true
        }
        XCTAssertEqual(opened, url)
        XCTAssertEqual(try MailComposition().url.absoluteString, "mailto:")
    }

    func testMailboxRoleHeuristic() {
        XCTAssertEqual(MailMailboxRole.heuristic(name: "INBOX", url: "imap://u/INBOX"), .inbox)
        XCTAssertEqual(MailMailboxRole.heuristic(name: "Inbox", url: nil), .inbox)
        XCTAssertEqual(MailMailboxRole.heuristic(name: "Drafts", url: "imap://u/Drafts"), .drafts)
        XCTAssertEqual(MailMailboxRole.heuristic(name: "Sent Messages", url: nil), .sent)
        XCTAssertEqual(MailMailboxRole.heuristic(name: "Spam", url: nil), .junk)
        XCTAssertEqual(MailMailboxRole.heuristic(name: "Deleted Messages", url: nil), .trash)
        XCTAssertEqual(MailMailboxRole.heuristic(name: "Archive", url: nil), .archive)
        XCTAssertEqual(
            MailMailboxRole.heuristic(name: "All Mail", url: "imap://u/[Gmail]/All%20Mail"),
            .allMail
        )
        XCTAssertEqual(MailMailboxRole.heuristic(name: "INBOX.mbox", url: "file:///M/V10/ABC/INBOX.mbox"), .inbox)
        XCTAssertEqual(MailMailboxRole.heuristic(name: "Receipts", url: "imap://u/Receipts"), nil)
        XCTAssertEqual(MailMailboxRole.heuristic(name: "Receipts/2026", url: "imap://u/Receipts/2026"), nil)
        XCTAssertEqual(MailMailboxRole.heuristic(name: nil, url: nil), nil)
    }

    func testMailViewsMatchByRoleAndReadState() {
        let roles = MailViews.rolesByMailboxRowID([(1, .inbox), (2, .archive), (3, nil)])
        XCTAssertEqual(roles, [1: .inbox, 2: .archive])
        XCTAssertTrue(
            MailViews.matches(MailViews.Row(mailboxRowID: 1, isRead: true), view: .inbox, rolesByRowID: roles)
        )
        XCTAssertFalse(
            MailViews.matches(MailViews.Row(mailboxRowID: 2, isRead: false), view: .inbox, rolesByRowID: roles)
        )
        XCTAssertFalse(
            MailViews.matches(MailViews.Row(mailboxRowID: 3, isRead: false), view: .inbox, rolesByRowID: roles)
        )
        XCTAssertTrue(
            MailViews.matches(MailViews.Row(mailboxRowID: 9, isRead: false), view: .recent, rolesByRowID: roles)
        )
        XCTAssertTrue(
            MailViews.matches(MailViews.Row(mailboxRowID: 9, isRead: false), view: .unread, rolesByRowID: roles)
        )
        XCTAssertFalse(
            MailViews.matches(MailViews.Row(mailboxRowID: 9, isRead: true), view: .unread, rolesByRowID: roles)
        )
        XCTAssertEqual(MailView.drafts.role, .drafts)
        XCTAssertNil(MailView.recent.role)
    }

    func testMailLinksExtraction() {
        let text =
            "See https://example.com/a, then (https://example.com/b). "
            + "Mail HTTP://EXAMPLE.COM/C \"https://example.com/a\" and end https://x.test/d)."
        XCTAssertEqual(
            MailLinks.urls(in: text),
            ["https://example.com/a", "https://example.com/b", "HTTP://EXAMPLE.COM/C", "https://x.test/d"]
        )
        XCTAssertEqual(MailLinks.urls(in: "no links mailto:a@example.com"), [])
        XCTAssertEqual(MailLinks.urls(in: "https://a.test https://b.test", limit: 1), ["https://a.test"])
        XCTAssertEqual(MailLinks.urls(in: "https://a.test", limit: 0), [])
    }

    func testMailTextTruncation() {
        XCTAssertEqual(MailTextTruncation.truncated("abcdef", maxChars: 3).text, "abc")
        XCTAssertTrue(MailTextTruncation.truncated("abcdef", maxChars: 3).truncated)
        XCTAssertEqual(MailTextTruncation.truncated("abc", maxChars: 3).text, "abc")
        XCTAssertFalse(MailTextTruncation.truncated("abc", maxChars: 3).truncated)
        XCTAssertFalse(MailTextTruncation.truncated("abc", maxChars: nil).truncated)
    }

    func testMailAccountListGroupsByAccount() {
        let accounts = MailAccountList.list(from: [
            MailAccountList.Row(accountID: "B", email: nil, mailboxID: "V10:3"),
            MailAccountList.Row(accountID: "A", email: "a@example.com", mailboxID: "V10:1"),
            MailAccountList.Row(accountID: nil, email: nil, mailboxID: "V10:9"),
            MailAccountList.Row(accountID: "A", email: "other@example.com", mailboxID: "V10:2"),
            MailAccountList.Row(accountID: "B", email: "b@example.com", mailboxID: "V10:4"),
        ])
        XCTAssertEqual(accounts.map(\.id), ["A", "B"])
        XCTAssertEqual(accounts.first?.email, "a@example.com")
        XCTAssertEqual(accounts.first?.mailboxIDs, ["V10:1", "V10:2"])
        // The first address the index names for an account wins; a later one does not replace it.
        XCTAssertEqual(accounts.last?.email, "b@example.com")
        XCTAssertEqual(accounts.last?.value.objectValue?["mailboxCount"], .int(2))
    }

    func testMailStatusReportShaping() {
        let ready = MailStatus.report(readable: true, indexPresent: true, storeName: "V10", mailboxCount: 7)
        XCTAssertEqual(ready.objectValue?["ok"], .bool(true))
        XCTAssertEqual(ready.objectValue?["store"]?.objectValue?["readable"], .bool(true))
        XCTAssertEqual(ready.objectValue?["store"]?.objectValue?["indexPresent"], .bool(true))
        XCTAssertEqual(ready.objectValue?["store"]?.objectValue?["version"], .string("V10"))
        XCTAssertEqual(ready.objectValue?["mailboxes"], .int(7))
        XCTAssertEqual(ready.objectValue?["accessLevel"], .string("read"))
        let features = ready.objectValue?["features"]?.objectValue
        XCTAssertEqual(features?["messageSearch"]?.objectValue?["available"], .bool(true))
        XCTAssertEqual(features?["compose"]?.objectValue?["available"], .bool(true))
        XCTAssertEqual(features?["timeSensitive"]?.objectValue?["available"], .bool(false))
        XCTAssertEqual(features?["categories"]?.objectValue?["available"], .bool(false))
        XCTAssertTrue(features?["categories"]?.objectValue?["reason"]?.stringValue?.contains("Envelope") ?? false)
        XCTAssertEqual(ready.objectValue?["writes"]?.objectValue?["available"], .bool(true))
        XCTAssertTrue(
            ready.objectValue?["writes"]?.objectValue?["reason"]?.stringValue?.contains("Automation") ?? false
        )
        XCTAssertEqual(ready.objectValue?["capabilityHost"]?.objectValue?["available"], .bool(false))
        let checks = ready.objectValue?["checks"]?.arrayValue
        XCTAssertEqual(checks?.first?.objectValue?["status"], .string("ok"))

        let unreadable = MailStatus.report(readable: false, indexPresent: false, storeName: nil, mailboxCount: nil)
        XCTAssertEqual(unreadable.objectValue?["ok"], .bool(false))
        XCTAssertEqual(unreadable.objectValue?["mailboxes"], .null)
        let downFeatures = unreadable.objectValue?["features"]?.objectValue
        XCTAssertEqual(downFeatures?["messageSearch"]?.objectValue?["available"], .bool(false))
        XCTAssertTrue(
            downFeatures?["messageSearch"]?.objectValue?["reason"]?.stringValue?.contains("not readable") ?? false
        )
        // Compose needs no folder access, so it stays available when reading does not.
        XCTAssertEqual(downFeatures?["compose"]?.objectValue?["available"], .bool(true))
        XCTAssertEqual(unreadable.objectValue?["checks"]?.arrayValue?.first?.objectValue?["status"], .string("failed"))
    }

    func testMailStoreStatsShaping() {
        let value = MailStoreStats.value(
            indexedMessageCount: 4,
            mailboxes: [
                MailStoreStats.MailboxRow(
                    id: "V10:1",
                    name: "INBOX",
                    role: .inbox,
                    indexedMessageCount: 3,
                    unreadCount: 2,
                    deletedCount: 1
                ),
                MailStoreStats.MailboxRow(
                    id: "V10:2",
                    name: "Archive",
                    role: .archive,
                    indexedMessageCount: nil,
                    unreadCount: nil,
                    deletedCount: nil
                ),
            ],
            accountCount: 1,
            totals: MailIndexTotals(total: 6, unread: 3, flagged: nil, deleted: 1)
        )
        XCTAssertEqual(value.objectValue?["indexedMessageCount"], .int(4))
        XCTAssertEqual(value.objectValue?["mailboxCount"], .int(2))
        XCTAssertEqual(value.objectValue?["accountCount"], .int(1))
        let counts = value.objectValue?["counts"]?.objectValue
        XCTAssertEqual(counts?["total"], .int(6))
        XCTAssertEqual(counts?["unread"], .int(3))
        XCTAssertEqual(counts?["flagged"], .null)
        XCTAssertEqual(counts?["deleted"], .int(1))
        let mailboxes = value.objectValue?["mailboxes"]?.arrayValue
        XCTAssertEqual(mailboxes?.first?.objectValue?["role"], .string("inbox"))
        XCTAssertEqual(mailboxes?.first?.objectValue?["unreadCount"], .int(2))
        XCTAssertEqual(mailboxes?.first?.objectValue?["deletedCount"], .int(1))
        XCTAssertEqual(mailboxes?.last?.objectValue?["indexedMessageCount"], .null)
        XCTAssertTrue(
            value.objectValue?["unavailable"]?.objectValue?["flagged"]?.stringValue?
                .contains("flagged column") ?? false
        )
        // Without reader totals the counts are null and the gap is named.
        let bare = MailStoreStats.value(indexedMessageCount: nil, mailboxes: [], accountCount: 0)
        XCTAssertEqual(bare.objectValue?["counts"], .null)
        XCTAssertTrue(
            bare.objectValue?["unavailable"]?.objectValue?["unread"]?.stringValue?
                .contains("direct index reader") ?? false
        )
    }
}

/// Tests that run the Mail tools against a synthetic Mail folder.
final class MailIndexTests: XCTestCase {
    private var fixture: MailFixture!
    private var service: MailService!

    override func setUpWithError() throws {
        fixture = try MailFixture()
        service = MailService(mailDirectoryURL: fixture.root)
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    func testMailboxesListReadsTheIndexAndAccountMap() async throws {
        let result = try await call("mail_mailboxes_list")
        let mailboxes = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(mailboxes.compactMap { $0.objectValue?["@id"]?.stringValue }, ["V10:1", "V10:2"])
        XCTAssertEqual(mailboxes.compactMap { $0.objectValue?["name"]?.stringValue }, ["INBOX", "Archive"])
        let account = try XCTUnwrap(mailboxes.first?.objectValue?["account"]?.objectValue)
        XCTAssertEqual(account["@id"], .string(MailFixture.accountID))
        XCTAssertEqual(account["email"], "alice@example.com")
    }

    func testSearchReturnsNewestFirstWithUnixEpochDates() async throws {
        let result = try await call("mail_messages_search")
        XCTAssertEqual(rowIDs(result), [3, 2, 1, 4])
        XCTAssertEqual(result.objectValue?["nextCursor"], .null)
        XCTAssertEqual(result.objectValue?["localIndex"]?.objectValue?["indexedMessageCount"], 4)

        let newest = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(newest["@id"], "V10:1:3")
        XCTAssertEqual(newest["mailbox"], "V10:1")
        XCTAssertEqual(newest["subject"], "Budget follow-up")
        XCTAssertEqual(newest["sender"]?.objectValue?["email"], "alice@example.com")
        // The index stores seconds since 1970, so another epoch would shift this date by years.
        XCTAssertEqual(newest["dateReceived"], "2026-01-16T09:00:00Z")
        XCTAssertEqual(newest["isRead"], false)
    }

    func testSearchFiltersCombine() async throws {
        let alice = try await call("mail_messages_search", ["sender": "ALICE", "subject": "budget"])
        XCTAssertEqual(rowIDs(alice), [3, 1])

        let unread = try await call("mail_messages_search", ["isRead": false])
        XCTAssertEqual(rowIDs(unread), [3, 1])

        let archive = try await call("mail_messages_search", ["mailbox": "V10:2"])
        XCTAssertEqual(rowIDs(archive), [4])
        XCTAssertEqual(archive.objectValue?["localIndex"]?.objectValue?["indexedMessageCount"], 1)

        do {
            _ = try await call("mail_messages_search", ["mailbox": "V10:99"])
            XCTFail("A mailbox that is not in the index must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("mailbox does not exist in the local index"))
        }
    }

    func testSearchDateRangeIncludesStartAndExcludesEnd() async throws {
        let day = try await call(
            "mail_messages_search",
            ["start": "2026-01-15T00:00:00Z", "end": "2026-01-16T00:00:00Z"]
        )
        XCTAssertEqual(rowIDs(day), [2, 1])

        let bounds = try await call(
            "mail_messages_search",
            ["start": "2026-01-15T09:00:00Z", "end": "2026-01-15T12:00:00Z"]
        )
        XCTAssertEqual(rowIDs(bounds), [1])

        let offset = try await call(
            "mail_messages_search",
            ["start": "2026-01-15T10:00:00+01:00", "end": "2026-01-15T13:00:00+01:00"]
        )
        XCTAssertEqual(rowIDs(offset), [1])

        do {
            _ = try await call("mail_messages_search", ["start": "2026-01-16", "end": "2026-01-15T00:00:00Z"])
            XCTFail("A start date after the end date must fail.")
        } catch {
            XCTAssertEqual(String(describing: error), "Invalid argument: start must be before end")
        }
    }

    func testDateOnlyRangeIncludesTheWholeLocalDay() async throws {
        let calendar = Calendar.current
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 15)))
        let expected = MailFixture.rows
            .filter { calendar.isDate($0.date, inSameDayAs: day) }
            .sorted { $0.date > $1.date }
            .map(\.rowID)

        let result = try await call("mail_messages_search", ["start": "2026-01-15", "end": "2026-01-15"])
        XCTAssertEqual(rowIDs(result), expected)
    }

    func testCursorPagesStayStableWhenMailArrives() async throws {
        let first = try await call("mail_messages_search", ["limit": 3])
        XCTAssertEqual(rowIDs(first), [3, 2, 1])
        let cursor = try XCTUnwrap(first.objectValue?["nextCursor"]?.stringValue)

        // Automatic checkpoints are off, so the new row is only in the write-ahead log.
        try fixture.insert(
            MailFixture.Row(
                rowID: 5,
                mailbox: 1,
                subject: "New arrival",
                sender: "dave@example.com",
                date: MailFixture.date("2026-01-17T09:00:00Z"),
                isRead: false
            )
        )

        let second = try await call("mail_messages_search", ["limit": 3, "cursor": .string(cursor)])
        XCTAssertEqual(rowIDs(second), [4])
        XCTAssertEqual(second.objectValue?["nextCursor"], .null)

        let fresh = try await call("mail_messages_search", ["limit": 3])
        XCTAssertEqual(rowIDs(fresh), [5, 3, 2])

        do {
            _ = try await call("mail_messages_search", ["cursor": "not a cursor"])
            XCTFail("A malformed cursor must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("cursor must be a nextCursor value"))
        }
    }

    func testReadReturnsTheMessageContent() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: alice@example.com
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                The draft budget is attached.
                --b
                Content-Type: text/csv
                Content-Disposition: attachment; filename="budget.csv"

                item,amount
                --b--
                """
        )

        let search = try await call("mail_messages_search", ["subject": "quarterly"])
        let id = try XCTUnwrap(
            search.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue?["@id"]?.stringValue
        )
        XCTAssertEqual(id, "V10:1:1")

        let result = try await call("mail_messages_read", ["id": .string(id)])
        let content = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(content["@id"], "V10:1:1")
        XCTAssertEqual(content["text"], "The draft budget is attached.")
        XCTAssertEqual(content["encodingFormat"], "text/plain")
        XCTAssertEqual(
            content["attachment"]?.arrayValue,
            [["name": "budget.csv", "encodingFormat": "text/csv", "isStoredSeparately": false]]
        )
        let headers = try XCTUnwrap(content["headers"]?.arrayValue)
        XCTAssertTrue(headers.contains(["name": "Subject", "value": "Quarterly budget"]))
    }

    func testReadReturnsTheTextOfAPartialMessage() async throws {
        // Mail leaves the body of each part that it stores separately empty,
        // and records the original length in X-Apple-Content-Length.
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: multipart/related; boundary=r

                --r
                Content-Type: text/html; charset=utf-8

                <p>The draft budget is attached.</p><img src="cid:logo">
                --r
                Content-Type: image/png
                Content-Disposition: inline
                Content-Transfer-Encoding: base64
                Content-ID: <logo>
                X-Apple-Content-Length: 2978

                --r--

                --b
                Content-Type: application/pdf; name=budget.pdf
                Content-Disposition: attachment; filename=budget.pdf
                Content-Transfer-Encoding: base64
                X-Apple-Content-Length: 59336

                --b--
                """,
            isPartial: true
        )

        let result = try await call("mail_messages_read", ["id": "V10:1:1"])
        let content = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(content["text"], #"<p>The draft budget is attached.</p><img src="cid:logo">"#)
        XCTAssertEqual(content["encodingFormat"], "text/html")
        XCTAssertEqual(
            content["attachment"]?.arrayValue,
            [
                ["name": .null, "encodingFormat": "image/png", "isStoredSeparately": true],
                ["name": "budget.pdf", "encodingFormat": "application/pdf", "isStoredSeparately": true],
            ]
        )
    }

    func testReadFailsForAnotherMessageOrAMissingFile() async throws {
        // The file's Message-ID does not match the index row for message 2.
        try fixture.writeMessage(rowID: 2, mime: "Message-ID: <someone-else@example.com>\n\nBody")
        do {
            _ = try await call("mail_messages_read", ["id": "V10:1:2"])
            XCTFail("A file for another message must fail.")
        } catch {
            XCTAssertTrue(error is MailToolError)
        }

        do {
            _ = try await call("mail_messages_read", ["id": "V10:1:3"])
            XCTFail("A message without a file must fail.")
        } catch {
            XCTAssertTrue(error is MailToolError)
        }
    }

    func testStatusReadsTheFixtureIndex() async throws {
        let result = try await call("mail_status")
        XCTAssertEqual(result.objectValue?["ok"], .bool(true))
        XCTAssertEqual(result.objectValue?["store"]?.objectValue?["version"], .string("V10"))
        XCTAssertEqual(result.objectValue?["store"]?.objectValue?["indexPresent"], .bool(true))
        XCTAssertEqual(result.objectValue?["mailboxes"], .int(2))
        XCTAssertEqual(
            result.objectValue?["features"]?.objectValue?["messageSearch"]?.objectValue?["available"],
            .bool(true)
        )
    }

    func testAccountsListAndStoreStats() async throws {
        let accounts = try await call("mail_accounts_list")
        let rows = try XCTUnwrap(accounts.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.objectValue?["@id"], .string(MailFixture.accountID))
        XCTAssertEqual(rows.first?.objectValue?["email"], "alice@example.com")
        XCTAssertEqual(rows.first?.objectValue?["mailboxCount"], .int(2))

        let stats = try await call("mail_store_stats")
        XCTAssertEqual(stats.objectValue?["indexedMessageCount"], .int(4))
        XCTAssertEqual(stats.objectValue?["mailboxCount"], .int(2))
        XCTAssertEqual(stats.objectValue?["accountCount"], .int(1))
        let boxes = try XCTUnwrap(stats.objectValue?["mailboxes"]?.arrayValue)
        XCTAssertEqual(boxes.count, 2)
        // Ordered by URL: Archive (2, one message) before INBOX (1, three messages).
        XCTAssertEqual(boxes.first?.objectValue?["@id"], "V10:2")
        XCTAssertEqual(boxes.first?.objectValue?["role"], .string("archive"))
        XCTAssertEqual(boxes.first?.objectValue?["indexedMessageCount"], .int(1))
        XCTAssertEqual(boxes.last?.objectValue?["@id"], "V10:1")
        XCTAssertEqual(boxes.last?.objectValue?["role"], .string("inbox"))
        XCTAssertEqual(boxes.last?.objectValue?["indexedMessageCount"], .int(3))
    }

    func testMailboxListGuessesRoles() async throws {
        let result = try await call("mail_mailboxes_list")
        let mailboxes = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(mailboxes[0].objectValue?["role"], .string("inbox"))
        XCTAssertEqual(mailboxes[1].objectValue?["role"], .string("archive"))
    }

    func testSearchViews() async throws {
        let recent = try await call("mail_messages_search", ["view": "recent"])
        XCTAssertEqual(rowIDs(recent), [3, 2, 1, 4])

        let unread = try await call("mail_messages_search", ["view": "unread"])
        XCTAssertEqual(rowIDs(unread), [3, 1])

        let inbox = try await call("mail_messages_search", ["view": "inbox"])
        XCTAssertEqual(rowIDs(inbox), [3, 2, 1])

        let drafts = try await call("mail_messages_search", ["view": "drafts"])
        XCTAssertEqual(rowIDs(drafts), [])
        XCTAssertEqual(drafts.objectValue?["nextCursor"], .null)

        do {
            _ = try await call("mail_messages_search", ["view": "unread", "isRead": true])
            XCTFail("view unread with isRead true must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("view unread"))
        }

        do {
            _ = try await call("mail_messages_search", ["view": "flagged"])
            XCTFail("An unknown view must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("view must be"))
        }

        do {
            _ = try await call("mail_messages_search", ["view": "inbox", "limit": 0])
            XCTFail("A role view with limit 0 must fail as a plain search does.")
        } catch {
            XCTAssertEqual(String(describing: error), "Invalid argument: limit must be 1 through 500")
        }
    }

    func testInboxViewPagingContinuation() async throws {
        let first = try await call("mail_messages_search", ["view": "inbox", "limit": 2])
        XCTAssertEqual(rowIDs(first), [3, 2])
        let cursor = try XCTUnwrap(first.objectValue?["nextCursor"]?.stringValue)

        let second = try await call(
            "mail_messages_search",
            ["view": "inbox", "limit": 2, "cursor": .string(cursor)]
        )
        XCTAssertEqual(rowIDs(second), [1])
    }

    func testHeadersBodyLinksAndAttachmentsTools() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: alice@example.com
                Subject: Quarterly budget
                List-Unsubscribe: <mailto:list@example.com>
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                The draft budget is at https://example.com/report, really.
                --b
                Content-Type: text/csv
                Content-Disposition: attachment; filename="budget.csv"

                item,amount
                --b--
                """
        )

        let headers = try await call("mail_messages_headers", ["id": "V10:1:1"])
        let headerRows = try XCTUnwrap(headers.objectValue?["headers"]?.arrayValue)
        XCTAssertTrue(headerRows.contains(["name": "Subject", "value": "Quarterly budget"]))
        XCTAssertTrue(headerRows.contains(["name": "List-Unsubscribe", "value": "<mailto:list@example.com>"]))

        let body = try await call("mail_messages_body", ["id": "V10:1:1"])
        XCTAssertEqual(body.objectValue?["text"], "The draft budget is at https://example.com/report, really.")
        XCTAssertEqual(body.objectValue?["encodingFormat"], "text/plain")
        XCTAssertEqual(body.objectValue?["truncated"], .bool(false))

        let cut = try await call("mail_messages_body", ["id": "V10:1:1", "maxChars": 10])
        XCTAssertEqual(cut.objectValue?["text"], "The draft ")
        XCTAssertEqual(cut.objectValue?["truncated"], .bool(true))

        let links = try await call("mail_messages_links", ["id": "V10:1:1"])
        XCTAssertEqual(
            links.objectValue?["links"]?.arrayValue,
            [["source": .string("body"), "url": .string("https://example.com/report")]]
        )

        let attachments = try await call("mail_messages_attachments", ["id": "V10:1:1"])
        XCTAssertEqual(
            attachments.objectValue?["attachment"]?.arrayValue,
            [
                [
                    "index": .int(0), "partId": .string("2"), "name": .string("budget.csv"),
                    "encodingFormat": .string("text/csv"), "isStoredSeparately": .bool(false),
                    "size": .int(11), "downloaded": .bool(true), "stub": .bool(false), "path": .null,
                ]
            ]
        )
    }

    func testReadMaxChars() async throws {
        try fixture.writeMessage(rowID: 1, mime: "Message-ID: <message-1@example.com>\n\nHello world")
        let result = try await call("mail_messages_read", ["id": "V10:1:1", "maxChars": 5])
        XCTAssertEqual(result.objectValue?["text"], "Hello")
        XCTAssertEqual(result.objectValue?["truncated"], .bool(true))

        do {
            _ = try await call("mail_messages_read", ["id": "V10:1:1", "maxChars": 0])
            XCTFail("maxChars 0 must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("maxChars"))
        }
    }

    func testSearchListArgumentsSinceOffsetAndLimit() async throws {
        let since = try await call("mail_messages_search", ["since": "2026-01-16"])
        XCTAssertEqual(rowIDs(since), [3])

        // The later of since and start is the bound.
        let laterBound = try await call("mail_messages_search", ["since": "2026-01-01", "start": "2026-01-16"])
        XCTAssertEqual(rowIDs(laterBound), [3])

        let offset = try await call("mail_messages_search", ["limit": 2, "offset": 1])
        XCTAssertEqual(rowIDs(offset), [2, 1])

        let beyond = try await call("mail_messages_search", ["offset": 4])
        XCTAssertEqual(rowIDs(beyond), [])

        // Offset counts matching rows after the cursor position.
        let first = try await call("mail_messages_search", ["limit": 2])
        let cursor = try XCTUnwrap(first.objectValue?["nextCursor"]?.stringValue)
        let afterCursor = try await call(
            "mail_messages_search",
            ["limit": 2, "offset": 1, "cursor": .string(cursor)]
        )
        XCTAssertEqual(rowIDs(afterCursor), [4])

        // Limits past Envelope's 100 walk cursor pages.
        let wide = try await call("mail_messages_search", ["limit": 500])
        XCTAssertEqual(rowIDs(wide), [3, 2, 1, 4])
        XCTAssertEqual(wide.objectValue?["nextCursor"], .null)

        do {
            _ = try await call("mail_messages_search", ["limit": 501])
            XCTFail("limit 501 must fail.")
        } catch {
            XCTAssertEqual(String(describing: error), "Invalid argument: limit must be 1 through 500")
        }

        do {
            _ = try await call("mail_messages_search", ["offset": -1])
            XCTFail("A negative offset must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("offset must be"))
        }

        do {
            _ = try await call("mail_messages_search", ["since": "not a date"])
            XCTFail("An unparseable since must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("since must be"))
        }
    }

    func testSearchAccountAndMailboxResolution() async throws {
        // The fixture has one account owning both mailboxes.
        for token in ["alice@example.com", MailFixture.accountID, "alice"] {
            let byAccount = try await call("mail_messages_search", ["account": .string(token)])
            XCTAssertEqual(rowIDs(byAccount), [3, 2, 1, 4], "account token \(token)")
        }

        do {
            _ = try await call("mail_messages_search", ["account": "nobody@nowhere.test"])
            XCTFail("An unknown account must fail, not widen to every account.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("unknown account"))
        }

        let byName = try await call("mail_messages_search", ["mailbox": "INBOX"])
        XCTAssertEqual(rowIDs(byName), [3, 2, 1])
        let byRole = try await call("mail_messages_search", ["mailbox": "archive"])
        XCTAssertEqual(rowIDs(byRole), [4])
        let byDigits = try await call("mail_messages_search", ["mailbox": "2"])
        XCTAssertEqual(rowIDs(byDigits), [4])
        let byID = try await call("mail_messages_search", ["mailbox": "V10:2"])
        XCTAssertEqual(rowIDs(byID), [4])
        let bySubstring = try await call("mail_messages_search", ["mailbox": "arch"])
        XCTAssertEqual(rowIDs(bySubstring), [4])
        // A url substring matches both mailboxes and searches across them.
        let byURL = try await call("mail_messages_search", ["mailbox": "imap://"])
        XCTAssertEqual(rowIDs(byURL), [3, 2, 1, 4])
        // Account scope narrows the mailbox match.
        let scoped = try await call(
            "mail_messages_search",
            ["account": "alice@example.com", "mailbox": "INBOX"]
        )
        XCTAssertEqual(rowIDs(scoped), [3, 2, 1])

        do {
            _ = try await call("mail_messages_search", ["mailbox": "NoSuchBox"])
            XCTFail("An unknown mailbox must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("does not exist in the local index"))
        }
    }

    func testSearchFieldsSortThreadsAndUnreadArguments() async throws {
        let minimal = try await call("mail_messages_search", ["fields": "minimal"])
        let minimalRows = try XCTUnwrap(minimal.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(minimalRows.count, 4)
        XCTAssertNil(minimalRows.first?.objectValue?["mailbox"])
        XCTAssertEqual(minimalRows.first?.objectValue?["isRead"], .bool(false))

        let full = try await call("mail_messages_search", ["fields": "full"])
        let fullRows = try XCTUnwrap(full.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(fullRows.first?.objectValue?["messageID"], "message-3@example.com")
        XCTAssertTrue(fullRows.first?.objectValue?["mailboxURL"]?.stringValue?.contains("INBOX") ?? false)

        let standard = try await call("mail_messages_search", ["fields": "standard"])
        let standardRows = try XCTUnwrap(standard.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertNil(standardRows.first?.objectValue?["messageID"])

        for (arguments, needle) in [
            (["fields": "bogus"] as [String: Value], "fields must be"),
            (["sort": "sent"], "sort sent is refused"),
            (["sort": "display"], "sort display is refused"),
            (["threads": true], "conversation_id"),
        ] {
            do {
                _ = try await call("mail_messages_search", arguments)
                XCTFail("Arguments \(arguments) must fail.")
            } catch {
                XCTAssertTrue(String(describing: error).contains(needle), "\(error) lacks \(needle)")
            }
        }
        let unthreaded = try await call("mail_messages_search", ["threads": false, "sort": "received"])
        XCTAssertEqual(rowIDs(unthreaded), [3, 2, 1, 4])

        let unread = try await call("mail_messages_search", ["view": "recent", "unread": true])
        XCTAssertEqual(rowIDs(unread), [3, 1])

        do {
            _ = try await call("mail_messages_search", ["unread": true, "isRead": true])
            XCTFail("unread with isRead true must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("unread cannot"))
        }
    }

    func testSearchAllMailboxesWidensTheRoleView() async throws {
        for spelling in ["all_mailboxes", "allMailboxes"] {
            let widened = try await call("mail_messages_search", ["view": "inbox", spelling: true])
            XCTAssertEqual(rowIDs(widened), [3, 2, 1, 4], spelling)
        }
        // Recent already searches every mailbox, so the flag changes nothing there.
        let recent = try await call("mail_messages_search", ["view": "recent", "all_mailboxes": true])
        XCTAssertEqual(rowIDs(recent), [3, 2, 1, 4])
    }

    func testRulesSignaturesAndSmartMailboxesTools() async throws {
        try fixture.writePlist(
            MailPlists.syncedRulesName,
            [
                [
                    "RuleName": "Receipts", "RuleId": "r1", "Enabled": true,
                    "Criteria": ["expression": "subject contains receipt"],
                    "Actions": [["action": 1]],
                ]
            ]
        )
        try fixture.writePlist(
            MailPlists.unsyncedRulesName,
            [["RuleName": "Local only", "Enabled": true]]
        )
        try fixture.writePlist(
            MailPlists.rulesActiveStateName,
            ["data": ["r1": ["value": false]]]
        )

        let rules = try await call("mail_rules_list")
        let ruleRows = try XCTUnwrap(rules.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(rules.objectValue?["count"], .int(2))
        XCTAssertEqual(ruleRows.count, 2)
        XCTAssertEqual(ruleRows[0].objectValue?["name"], "Receipts")
        XCTAssertEqual(ruleRows[0].objectValue?["synced"], .bool(true))
        // The active-state list wins over the rule's own Enabled value.
        XCTAssertEqual(ruleRows[0].objectValue?["active"], .bool(false))
        XCTAssertEqual(
            ruleRows[0].objectValue?["criteria"]?.objectValue?["expression"],
            "subject contains receipt"
        )
        XCTAssertEqual(ruleRows[1].objectValue?["name"], "Local only")
        XCTAssertEqual(ruleRows[1].objectValue?["synced"], .bool(false))
        XCTAssertEqual(ruleRows[1].objectValue?["active"], .bool(true))
        XCTAssertEqual(ruleRows[1].objectValue?["id"], "Local only")

        try fixture.writePlist(
            "Signatures/AllSignatures.plist",
            [
                [
                    "SignatureUniqueId": "s1", "SignatureName": "Work", "Accounts": ["acct-1"],
                ]
            ]
        )
        try fixture.writeSignature("s1.mailsignature", "Name: Work\n\n-- Oliver")
        try fixture.writeSignature("s2.mailsignature", "Name: Personal\n\n-- O")

        let signatures = try await call("mail_signatures_list")
        let signatureRows = try XCTUnwrap(signatures.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(signatureRows.count, 2)
        XCTAssertEqual(signatureRows[0].objectValue?["name"], "Work")
        XCTAssertEqual(signatureRows[0].objectValue?["accounts"], .array([.string("acct-1")]))
        XCTAssertEqual(signatureRows[0].objectValue?["file"], "s1.mailsignature")
        XCTAssertNil(signatureRows[0].objectValue?["body"])
        XCTAssertEqual(signatureRows[1].objectValue?["name"], "Personal")

        let withBodies = try await call("mail_signatures_list", ["includeBody": true])
        let bodyRows = try XCTUnwrap(withBodies.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(bodyRows[0].objectValue?["body"], "-- Oliver")
        XCTAssertEqual(bodyRows[1].objectValue?["body"], "-- O")

        try fixture.writePlist(
            MailPlists.syncedSmartMailboxesName,
            [
                [
                    "MailboxID": "sm1", "MailboxName": "Big receipts",
                    "MailboxAllCriteriaMustBeSatisfied": true,
                    "MailboxCriteria": ["size": 1000],
                ]
            ]
        )
        try fixture.writePlist(MailPlists.smartMailboxesLocalName, ["sm1": ["unreadCount": 3]])

        let smart = try await call("mail_smart_mailboxes_list")
        let smartRows = try XCTUnwrap(smart.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(smartRows.count, 1)
        XCTAssertEqual(smartRows[0].objectValue?["name"], "Big receipts")
        XCTAssertEqual(smartRows[0].objectValue?["allCriteriaMustBeSatisfied"], .bool(true))
        XCTAssertEqual(smartRows[0].objectValue?["evaluated"], .bool(false))
        XCTAssertEqual(smartRows[0].objectValue?["criteria"]?.objectValue?["size"], .int(1000))
        XCTAssertEqual(smartRows[0].objectValue?["local"]?.objectValue?["unreadCount"], .int(3))
    }

    func testRemindMeListToolJoinsByMessageHash() async throws {
        // 1767225600 is 2026-01-01T00:00:00Z.
        try fixture.writePlist(
            MailPlists.remindMeName,
            [
                "data": [
                    "message-1@example.com": [
                        "value": ["date": 1767225600, "message-id": "<message-1@example.com>"]
                    ],
                    "no-such-hash": ["value": ["date": 1767225600]],
                ]
            ]
        )

        let result = try await call("mail_remind_me_list")
        XCTAssertEqual(result.objectValue?["count"], .int(2))
        XCTAssertEqual(result.objectValue?["join"]?.objectValue?["joined"], .int(1))
        XCTAssertTrue(
            result.objectValue?["unavailable"]?.objectValue?["readLaterDate"]?.stringValue?
                .contains("read_later_date") ?? false
        )
        let items = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].objectValue?["id"], "V10:1:1")
        XCTAssertEqual(items[0].objectValue?["date"], "2026-01-01T00:00:00Z")
        XCTAssertEqual(items[0].objectValue?["source"], "remindMe")
        XCTAssertEqual(
            items[0].objectValue?["message"]?.objectValue?["subject"],
            "Quarterly budget"
        )
        XCTAssertEqual(items[1].objectValue?["id"], .null)
        XCTAssertEqual(items[1].objectValue?["message"], .null)

        let page = try await call("mail_remind_me_list", ["limit": 1, "offset": 1])
        XCTAssertEqual(page.objectValue?["count"], .int(2))
        XCTAssertEqual(page.objectValue?["itemListElement"]?.arrayValue?.count, 1)

        // A mailbox scope keeps only joined matches, as the engine does.
        let inboxOnly = try await call("mail_remind_me_list", ["mailbox": "INBOX"])
        XCTAssertEqual(inboxOnly.objectValue?["count"], .int(1))
        let archiveOnly = try await call("mail_remind_me_list", ["mailbox": "Archive"])
        XCTAssertEqual(archiveOnly.objectValue?["count"], .int(0))
    }

    func testUnsubscribeInfoTool() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: List Bot <bot@example.com>
                Subject: Quarterly budget
                List-Id: <list.example.com>
                List-Unsubscribe: <mailto:leave@example.com>, <https://example.com/unsub>
                List-Unsubscribe-Post: List-Unsubscribe=One-Click
                MIME-Version: 1.0
                Content-Type: text/plain; charset=utf-8

                Body
                """
        )
        try fixture.writePlist(
            MailPlists.listUnsubscribeInfoName,
            [
                "data": [
                    "L:<list.example.com>": ["value": "accepted"],
                    "S:List Bot <bot@example.com>": ["value": "ignored"],
                ]
            ]
        )

        let result = try await call("mail_messages_unsubscribe_info", ["id": "V10:1:1"])
        XCTAssertEqual(
            result.objectValue?["targets"]?.arrayValue,
            [
                ["type": .string("mailto"), "uri": .string("mailto:leave@example.com")],
                ["type": .string("http"), "uri": .string("https://example.com/unsub")],
            ]
        )
        XCTAssertEqual(result.objectValue?["oneClickHeader"], .bool(true))
        // The list decision wins over the sender decision.
        XCTAssertEqual(result.objectValue?["decision"], "accepted")
        XCTAssertEqual(result.objectValue?["type"]?.objectValue?["present"], .bool(false))
        XCTAssertTrue(
            result.objectValue?["unavailable"]?.objectValue?["unsubscribeType"]?.stringValue?
                .contains("unsubscribe_type") ?? false
        )
    }

    private func call(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> Value {
        let result = try await service.call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }

    /// Returns the message row identifiers of a search result, in order.
    private func rowIDs(_ result: Value) -> [Int64] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue.flatMap(Envelope.Message.Identifier.init)?.rowID
        }
    }
}

/// Pure Tier C decoding and resolution tests.
final class MailTierCTests: XCTestCase {
    func testPlistValueConversionPreservesTypes() {
        let plist: [String: Any] = [
            "on": NSNumber(value: true),
            "count": NSNumber(value: 42),
            "ratio": NSNumber(value: 1.5),
            "name": "x",
            "when": Date(timeIntervalSince1970: 1767225600),
            "items": [NSNumber(value: 1), "two"],
        ]
        let value = MailPlists.value(from: plist).objectValue
        XCTAssertEqual(value?["on"], .bool(true))
        XCTAssertEqual(value?["count"], .int(42))
        XCTAssertEqual(value?["ratio"], .double(1.5))
        XCTAssertEqual(value?["name"], "x")
        XCTAssertEqual(value?["when"], "2026-01-01T00:00:00Z")
        XCTAssertEqual(value?["items"], .array([.int(1), .string("two")]))
        XCTAssertEqual(MailPlists.value(from: nil), .null)
    }

    func testUnwrapUbiquitousShapes() {
        let wrapped: [String: Any] = [
            "data": [
                "a": ["value": NSNumber(value: 1)],
                "b": "plain",
            ]
        ]
        let unwrapped = MailPlists.unwrapUbiquitous(wrapped)
        XCTAssertEqual(unwrapped.count, 2)
        XCTAssertEqual(unwrapped["a"] as? NSNumber, NSNumber(value: 1))
        XCTAssertEqual(unwrapped["b"] as? String, "plain")
        // Bare dictionaries pass through; non-dictionaries unwrap to empty.
        XCTAssertEqual(MailPlists.unwrapUbiquitous(["x": NSNumber(value: 2)])["x"] as? NSNumber, NSNumber(value: 2))
        XCTAssertTrue(MailPlists.unwrapUbiquitous([NSNumber(value: 1)]).isEmpty)
        XCTAssertTrue(MailPlists.unwrapUbiquitous(nil).isEmpty)
    }

    func testDecodeRulesKeyedArchiver() throws {
        let rules = NSArray(array: [
            NSDictionary(dictionary: ["RuleName": "Archived", "RuleId": "k1", "Enabled": true])
        ])
        let data = try NSKeyedArchiver.archivedData(withRootObject: rules, requiringSecureCoding: false)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        let decoded = MailPlists.rules(synced: plist, unsynced: nil, active: nil)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded.first?.objectValue?["name"], "Archived")
        XCTAssertEqual(decoded.first?.objectValue?["id"], "k1")
        XCTAssertEqual(decoded.first?.objectValue?["active"], .bool(true))
        XCTAssertEqual(decoded.first?.objectValue?["synced"], .bool(true))
    }

    func testParseMailSignatureVariants() {
        let parsed = MailPlists.parseMailSignature("Name: Work\nX-Other: y\n\n-- Oliver")
        XCTAssertEqual(parsed.name, "Work")
        XCTAssertEqual(parsed.headers["X-Other"], "y")
        XCTAssertEqual(parsed.body, "-- Oliver")

        let bare = MailPlists.parseMailSignature("no headers here")
        XCTAssertNil(bare.name)
        XCTAssertEqual(bare.body, "no headers here")
    }

    func testSearchScopeResolution() throws {
        let rows = [
            MailSearchScope.Row(
                idDescription: "V10:1",
                rowID: 1,
                name: "INBOX",
                url: "imap://A/INBOX",
                role: .inbox,
                accountID: "A",
                accountEmail: "a@example.com"
            ),
            MailSearchScope.Row(
                idDescription: "V10:2",
                rowID: 2,
                name: "INBOX",
                url: "imap://B/INBOX",
                role: .inbox,
                accountID: "B",
                accountEmail: "b@example.com"
            ),
            MailSearchScope.Row(
                idDescription: "V10:3",
                rowID: 3,
                name: "Archive",
                url: "imap://A/Archive",
                role: .archive,
                accountID: "A",
                accountEmail: "a@example.com"
            ),
        ]

        // Account scope narrows the mailbox match to that account's INBOX.
        let scoped = try MailSearchScope.resolve(account: "a@example.com", mailbox: "inbox", mailboxes: rows)
        XCTAssertEqual(scoped.mailboxRowIDs, [1])
        XCTAssertEqual(scoped.singleMailboxID?.description, "V10:1")

        // A role matches across accounts.
        let role = try MailSearchScope.resolve(account: nil, mailbox: "inbox", mailboxes: rows)
        XCTAssertEqual(role.mailboxRowIDs, [1, 2])
        XCTAssertNil(role.singleMailboxID)

        // An account alone selects all of its mailboxes.
        let accountOnly = try MailSearchScope.resolve(account: "A", mailbox: nil, mailboxes: rows)
        XCTAssertEqual(accountOnly.mailboxRowIDs, [1, 3])

        let byID = try MailSearchScope.resolve(account: nil, mailbox: "V10:3", mailboxes: rows)
        XCTAssertEqual(byID.mailboxRowIDs, [3])
        let byDigits = try MailSearchScope.resolve(account: nil, mailbox: "2", mailboxes: rows)
        XCTAssertEqual(byDigits.mailboxRowIDs, [2])
        let byURL = try MailSearchScope.resolve(account: nil, mailbox: "imap://B/INBOX", mailboxes: rows)
        XCTAssertEqual(byURL.mailboxRowIDs, [2])

        XCTAssertThrowsError(try MailSearchScope.resolve(account: "example", mailbox: nil, mailboxes: rows)) { error in
            XCTAssertTrue(String(describing: error).contains("ambiguous"))
        }
        XCTAssertThrowsError(
            try MailSearchScope.resolve(account: "nobody@nowhere.test", mailbox: nil, mailboxes: rows)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("unknown account"))
        }
        XCTAssertThrowsError(try MailSearchScope.resolve(account: nil, mailbox: "NoSuchBox", mailboxes: rows)) {
            error in
            XCTAssertTrue(String(describing: error).contains("does not exist in the local index"))
        }
    }

    func testRemindMeJoinAndHashAliases() {
        XCTAssertEqual(MailRemindMe.normalizedHash("007"), .int(7))
        XCTAssertEqual(MailRemindMe.normalizedHash(" message-1@example.com "), "message-1@example.com")
        XCTAssertTrue(MailRemindMe.aliases(for: "007").contains("7"))
        XCTAssertTrue(MailRemindMe.aliases(for: "-5").contains("-5"))

        let entries = MailRemindMe.entries(
            fromPlist: [
                "data": [
                    "42": ["value": ["date": 1767225600, "message-id": "<m42@example.com>"]],
                    "missing": ["value": ["date": 1767312000]],
                ]
            ] as [String: Any]
        )
        XCTAssertEqual(entries.count, 2)

        let messages = [
            MailRemindMe.MessageRow(
                id: "V10:1:9",
                mailboxRowID: 1,
                subject: "Hash me",
                sender: "a@example.com",
                date: MailFixture.date("2026-01-15T09:00:00Z"),
                isRead: false,
                messageID: "42",
                mailboxURL: nil
            )
        ]
        let joined = MailRemindMe.join(
            entries: entries,
            messages: messages,
            fields: .standard,
            mailboxRowIDs: nil,
            unreadOnly: false,
            since: nil
        )
        XCTAssertEqual(joined.joinedCount, 1)
        XCTAssertEqual(joined.items.count, 2)
        XCTAssertEqual(joined.items[0].objectValue?["id"], "V10:1:9")
        XCTAssertEqual(joined.items[0].objectValue?["messageIdHash"], .int(42))
        XCTAssertEqual(joined.items[0].objectValue?["messageId"], "<m42@example.com>")
        XCTAssertEqual(joined.items[1].objectValue?["messageIdHash"], "missing")
        XCTAssertEqual(joined.items[1].objectValue?["message"], .null)

        // A scope filter drops both read matches and unjoined entries.
        let readMessages = [
            MailRemindMe.MessageRow(
                id: "V10:1:9",
                mailboxRowID: 1,
                subject: "Hash me",
                sender: "a@example.com",
                date: MailFixture.date("2026-01-15T09:00:00Z"),
                isRead: true,
                messageID: "42",
                mailboxURL: nil
            )
        ]
        let scoped = MailRemindMe.join(
            entries: entries,
            messages: readMessages,
            fields: .standard,
            mailboxRowIDs: nil,
            unreadOnly: true,
            since: nil
        )
        XCTAssertEqual(scoped.items.count, 0)
    }

    func testUnsubscribeParsingAndDecisions() {
        let angle = MailUnsubscribe.targets(
            in: "<mailto:leave@example.com>, <https://example.com/unsub> <mailto:leave@example.com>"
        )
        XCTAssertEqual(angle.map(\.uri), ["mailto:leave@example.com", "https://example.com/unsub"])
        XCTAssertEqual(angle.map(\.type), ["mailto", "http"])

        let bare = MailUnsubscribe.targets(in: "mailto:a@example.com https://x.test/u,")
        XCTAssertEqual(bare.map(\.uri), ["mailto:a@example.com", "https://x.test/u"])

        XCTAssertTrue(MailUnsubscribe.targets(in: nil).isEmpty)
        XCTAssertTrue(MailUnsubscribe.targets(in: "  ").isEmpty)
        XCTAssertTrue(MailUnsubscribe.isOneClick(header: "List-Unsubscribe=One-Click"))
        XCTAssertFalse(MailUnsubscribe.isOneClick(header: "List-Unsubscribe=Post"))

        XCTAssertEqual(
            MailUnsubscribe.decodeType(code: 3).objectValue?["flags"],
            .array([.string("mailto"), .string("http")])
        )
        XCTAssertEqual(MailUnsubscribe.decodeType(code: 3).objectValue?["usable"], .bool(true))
        XCTAssertEqual(MailUnsubscribe.decodeType(code: 0).objectValue?["present"], .bool(true))
        XCTAssertEqual(MailUnsubscribe.decodeType(code: 0).objectValue?["usable"], .bool(false))
        XCTAssertEqual(MailUnsubscribe.decodeType(code: nil).objectValue?["present"], .bool(false))

        let decisions = MailUnsubscribe.decodeDecisions(
            plist: [
                "data": [
                    "L:list-1": ["value": "accepted"],
                    "S:bot@example.com": ["value": ["decision": "ignored"]],
                    "other": "accepted",
                ]
            ] as [String: Any]
        )
        XCTAssertEqual(decisions.count, 3)
        XCTAssertEqual(MailUnsubscribe.lookup(decisions, listID: "list-1", sender: "bot@example.com"), "accepted")
        XCTAssertEqual(MailUnsubscribe.lookup(decisions, listID: nil, sender: "bot@example.com"), "ignored")
        XCTAssertEqual(MailUnsubscribe.lookup(decisions, listID: nil, sender: nil), .null)
    }
}

extension MailFixture {
    /// The MailData folder plists live in.
    var mailDataURL: URL { version.appendingPathComponent("MailData") }

    /// Writes one property list under MailData.
    func writePlist(_ name: String, _ object: Any) throws {
        let url = mailDataURL.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0).write(to: url)
    }

    /// Writes one `.mailsignature` file in the Signatures folder.
    func writeSignature(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: mailDataURL.appendingPathComponent("Signatures/\(name)"))
    }
}

/// A synthetic Mail folder with one store, `V10`, one account, and two mailboxes.
///
/// The index uses WAL journal mode with automatic checkpoints off,
/// so rows stay in the write-ahead log while the writer connection is open.
/// As in Mail's index, `date_received` holds seconds since 1970.
/// Deinitialization closes the writer and removes the folder.
private final class MailFixture {
    struct Failure: Error {
        let message: String
    }

    /// A message row in the synthetic index.
    struct Row {
        let rowID: Int64
        let mailbox: Int64
        let subject: String
        let sender: String
        let date: Date
        let isRead: Bool
    }

    static let accountID = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"

    /// The messages in the index. Mailbox 1 is the inbox and mailbox 2 is the archive.
    static let rows = [
        Row(
            rowID: 1,
            mailbox: 1,
            subject: "Quarterly budget",
            sender: "alice@example.com",
            date: date("2026-01-15T09:00:00Z"),
            isRead: false
        ),
        Row(
            rowID: 2,
            mailbox: 1,
            subject: "Lunch plans",
            sender: "bob@example.com",
            date: date("2026-01-15T12:00:00Z"),
            isRead: true
        ),
        Row(
            rowID: 3,
            mailbox: 1,
            subject: "Budget follow-up",
            sender: "alice@example.com",
            date: date("2026-01-16T09:00:00Z"),
            isRead: false
        ),
        Row(
            rowID: 4,
            mailbox: 2,
            subject: "Old receipt",
            sender: "carol@example.com",
            date: date("2025-12-01T00:00:00Z"),
            isRead: true
        ),
    ]

    /// The Mail folder.
    let root: URL
    private var writer: OpaquePointer?

    /// The store directory.
    var version: URL { root.appendingPathComponent("V10") }
    /// The `.mbox` folder of the inbox, which Mail names after the account UUID.
    var inbox: URL { version.appendingPathComponent("\(Self.accountID)/INBOX.mbox") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mailData = version.appendingPathComponent("MailData")
        try FileManager.default.createDirectory(
            at: mailData.appendingPathComponent("Signatures"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: inbox.appendingPathComponent("Data/Messages"),
            withIntermediateDirectories: true
        )
        let accounts = [Self.accountID: ["AccountURL": "imap://alice%40example.com@imap.example.com"]]
        try PropertyListSerialization.data(fromPropertyList: accounts, format: .xml, options: 0)
            .write(to: mailData.appendingPathComponent("Signatures/AccountsMap.plist"))

        guard sqlite3_open(mailData.appendingPathComponent("Envelope Index").path, &writer) == SQLITE_OK else {
            throw Failure(message: "The index could not be created.")
        }
        try execute(
            """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, mailbox INTEGER, subject INTEGER, sender INTEGER, date_received INTEGER, read INTEGER, message_id TEXT);
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
            CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
            CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT);
            CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
            INSERT INTO mailboxes VALUES (1, 'imap://\(Self.accountID)/INBOX'), (2, 'imap://\(Self.accountID)/Archive');
            """
        )
        for row in Self.rows {
            try insert(row)
        }
    }

    deinit {
        sqlite3_close(writer)
        try? FileManager.default.removeItem(at: root)
    }

    /// Adds a message through the writer connection, with its own subject and address rows.
    func insert(_ row: Row) throws {
        try execute(
            """
            INSERT INTO subjects VALUES (\(row.rowID), '\(row.subject)');
            INSERT INTO addresses VALUES (\(row.rowID), '\(row.sender)');
            INSERT INTO messages VALUES (\(row.rowID), \(row.mailbox), \(row.rowID), \(row.rowID), \
            \(Int(row.date.timeIntervalSince1970)), \(row.isRead ? 1 : 0), 'message-\(row.rowID)@example.com');
            """
        )
    }

    /// Writes the `.emlx` file of an inbox message: a byte count, the MIME message, and a property list.
    /// - Parameter isPartial: Whether to write a `.partial.emlx` file, as Mail does
    ///   when it stores some parts of the message in separate files.
    func writeMessage(rowID: Int64, mime: String, isPartial: Bool = false) throws {
        let payload = Data(mime.utf8)
        let data = Data("\(payload.count)\n".utf8) + payload + Data("\n<plist version=\"1.0\"><dict/></plist>\n".utf8)
        let name = isPartial ? "\(rowID).partial.emlx" : "\(rowID).emlx"
        try data.write(to: inbox.appendingPathComponent("Data/Messages/\(name)"))
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    /// Returns the date for an ISO 8601 timestamp with a time zone.
    static func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string) ?? .distantPast
    }
}

// MARK: - Tier D writes (engines#10)

/// A fake Mail scripting runner: records every call, answers from queued
/// responses per handler, and sends nothing to Mail.app.
private final class FakeMailRunner: MailScriptRunning, @unchecked Sendable {
    struct Call {
        let handler: String
        let parameters: [NSAppleScript.Subroutine.Parameter]
    }

    private(set) var calls: [Call] = []
    var responses: [String: [[String]]] = [:]
    var errors: [String: Error] = [:]

    func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
        calls.append(Call(handler: subroutine.name, parameters: subroutine.parameters))
        XCTAssertEqual(source, MailScript.source)
        if let error = errors[subroutine.name] {
            throw error
        }
        guard var queue = responses[subroutine.name], !queue.isEmpty else { return [] }
        let next = queue.removeFirst()
        responses[subroutine.name] = queue
        return next
    }

    var handlers: [String] { calls.map(\.handler) }
    var applyCount: Int { calls.filter { $0.handler == "applyToMessage" }.count }
}

final class MailTierDTests: XCTestCase {
    private let fixedDate = Date(timeIntervalSince1970: 1_767_000_000)

    // MARK: helpers

    private func snapshot(
        rowID: Int64 = 101,
        mailboxRowID: Int64 = 12,
        path: [String] = ["INBOX"],
        subject: String? = "Hello",
        sender: String? = "sender@example.com",
        messageID: String? = "abc123@example.com",
        accountID: String? = "uuid-1",
        accountEmail: String? = "me@example.com",
        mailboxRole: MailMailboxRole? = .inbox,
        isRead: Bool = false
    ) -> MailMessageSnapshot {
        MailMessageSnapshot(
            envelopeID: "V10:\(mailboxRowID):\(rowID)",
            store: "V10",
            rowID: rowID,
            mailboxRowID: mailboxRowID,
            mailboxURL: "imap://uuid-1/\(path.joined(separator: "/"))",
            subject: subject,
            sender: sender,
            date: fixedDate,
            isRead: isRead,
            messageID: messageID,
            accountID: accountID,
            accountEmail: accountEmail,
            mailboxName: path.last,
            mailboxRole: mailboxRole,
            mailboxPathParts: path
        )
    }

    private func mailboxRows() -> [MailMailboxSnapshot] {
        [
            MailMailboxSnapshot(
                rowID: 12,
                store: "V10",
                name: "INBOX",
                url: "imap://uuid-1/INBOX",
                role: .inbox,
                accountID: "uuid-1",
                accountEmail: "me@example.com"
            ),
            MailMailboxSnapshot(
                rowID: 13,
                store: "V10",
                name: "Archive",
                url: "imap://uuid-1/Archive",
                role: .archive,
                accountID: "uuid-1",
                accountEmail: "me@example.com"
            ),
            MailMailboxSnapshot(
                rowID: 14,
                store: "V10",
                name: "Drafts",
                url: "imap://uuid-1/Drafts",
                role: .drafts,
                accountID: "uuid-1",
                accountEmail: "me@example.com"
            ),
        ]
    }

    private func accountsFields() -> [String] {
        ["iCloud", "uuid-1", "me@example.com", "iCloud"]
    }

    private func candidateFields(
        mailID: Int64 = 101,
        subject: String = "Hello",
        sender: String = "sender@example.com",
        date: Date? = nil,
        read: Bool = false,
        flagged: Bool = false
    ) -> [String] {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date ?? fixedDate
        )
        return [
            "\(mailID)", subject, sender,
            "\(components.year ?? 0)", "\(components.month ?? 0)", "\(components.day ?? 0)",
            "\(components.hour ?? 0)", "\(components.minute ?? 0)", "\(components.second ?? 0)",
            read ? "true" : "false", flagged ? "true" : "false",
        ]
    }

    private func candidate(
        mailID: Int64 = 101,
        subject: String = "Hello",
        sender: String = "sender@example.com"
    ) -> MailCandidate {
        MailCandidate(
            mailID: mailID,
            subject: subject,
            senderAddress: sender,
            date: fixedDate,
            isRead: false,
            isFlagged: false
        )
    }

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MailTierDTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func changePayload(
        runner: FakeMailRunner,
        snapshots: [MailMessageSnapshot],
        action: MailChangeAction,
        expectations: [MailExpectation]? = nil,
        reread: Bool? = nil,
        newID: String? = nil,
        account: String? = nil
    ) async throws -> Value {
        try await MailMessageWrites.change(
            runner: runner,
            writesEnabled: true,
            context: MailWriteContext(snapshots: snapshots, mailboxes: mailboxRows(), versionURL: nil),
            action: action,
            accountToken: account,
            expectations: expectations,
            rereadIsRead: { _ in reread },
            scanDestination: { _, _ in newID }
        )
    }

    // MARK: resolver (pure)

    func testResolverPrefersRowIDWhenTripleAgrees() {
        let result = MailResolver.resolve(
            snapshot: snapshot(),
            byID: [candidate()],
            byTriple: [],
            headers: [101: "abc123@example.com"]
        )
        XCTAssertEqual(result, .resolved(mailID: 101, tier: "id"))
    }

    func testResolverRefusesWhenRowIDHitDisagreesWithRecord() {
        let result = MailResolver.resolve(
            snapshot: snapshot(),
            byID: [candidate(subject: "Changed subject")],
            byTriple: [],
            headers: [:]
        )
        guard case .mismatch = result else {
            return XCTFail("expected mismatch, got \(result)")
        }
    }

    func testResolverRefusesOnMessageIDHeaderMismatch() {
        let result = MailResolver.resolve(
            snapshot: snapshot(),
            byID: [candidate()],
            byTriple: [],
            headers: [101: "someone-else@example.com"]
        )
        guard case .mismatch = result else {
            return XCTFail("expected mismatch, got \(result)")
        }
    }

    func testResolverFallsBackToUniqueTriple() {
        let result = MailResolver.resolve(
            snapshot: snapshot(messageID: "42"),
            byID: [],
            byTriple: [candidate(mailID: 555)],
            headers: [:]
        )
        XCTAssertEqual(result, .resolved(mailID: 555, tier: "date-sender-subject"))
    }

    func testResolverRefusesAmbiguousTriple() {
        let result = MailResolver.resolve(
            snapshot: snapshot(messageID: "42"),
            byID: [],
            byTriple: [candidate(mailID: 555), candidate(mailID: 556)],
            headers: [:]
        )
        guard case .ambiguous = result else {
            return XCTFail("expected ambiguous, got \(result)")
        }
    }

    func testResolverHeaderTierPicksUniqueHeaderMatch() {
        let result = MailResolver.resolve(
            snapshot: snapshot(),
            byID: [],
            byTriple: [candidate(mailID: 555), candidate(mailID: 556)],
            headers: [555: "other@example.com", 556: "<abc123@example.com>"]
        )
        XCTAssertEqual(result, .resolved(mailID: 556, tier: "message-id"))
    }

    func testResolverHeaderTierRefusesWhenNoHeaderMatches() {
        let result = MailResolver.resolve(
            snapshot: snapshot(),
            byID: [],
            byTriple: [candidate(mailID: 555), candidate(mailID: 556)],
            headers: [555: "x@example.com", 556: "y@example.com"]
        )
        guard case .mismatch = result else {
            return XCTFail("expected mismatch, got \(result)")
        }
    }

    func testResolverNotFound() {
        let result = MailResolver.resolve(snapshot: snapshot(), byID: [], byTriple: [], headers: [:])
        guard case .notFound = result else {
            return XCTFail("expected notFound, got \(result)")
        }
    }

    func testCandidateRowParsing() throws {
        let candidates = try MailCandidate.list(from: candidateFields(read: true, flagged: true))
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates[0].mailID, 101)
        XCTAssertEqual(candidates[0].subject, "Hello")
        XCTAssertEqual(candidates[0].date, fixedDate)
        XCTAssertTrue(candidates[0].isRead)
        XCTAssertTrue(candidates[0].isFlagged)
        XCTAssertThrowsError(try MailCandidate.list(from: ["1", "2"]))
    }

    // MARK: references, expectations, paths, addresses

    func testReferenceParsing() throws {
        XCTAssertEqual(
            try MailMessageReference.parse("V10:12:101"),
            .envelopeID(Envelope.Message.Identifier("V10:12:101")!)
        )
        XCTAssertEqual(try MailMessageReference.parse("101"), .rowID(101))
        XCTAssertEqual(try MailMessageReference.parse("mid:abc@example.com"), .messageID("abc@example.com"))
        XCTAssertEqual(try MailMessageReference.parse("gid:7001"), .globalID("gid:7001"))
        XCTAssertThrowsError(try MailMessageReference.parse("not a reference"))
        XCTAssertThrowsError(try MailMessageReference.parse("mid:"))
    }

    func testExpectationParseAndMismatch() throws {
        let byRow = try MailExpectation.parse(["id": .int(101)])
        XCTAssertEqual(byRow.rowID, 101)
        XCTAssertNil(byRow.mismatch(snapshot: snapshot(), mailboxes: mailboxRows()))
        XCTAssertNotNil(byRow.mismatch(snapshot: snapshot(rowID: 102), mailboxes: mailboxRows()))

        let byAtID = try MailExpectation.parse(["id": .string("V10:12:101")])
        XCTAssertEqual(byAtID.envelopeID, "V10:12:101")

        let byMailbox = try MailExpectation.parse(["mailbox": .string("Archive"), "isRead": .bool(false)])
        XCTAssertTrue(
            byMailbox.mismatch(snapshot: snapshot(), mailboxes: mailboxRows())?.contains("expected mailbox") ?? false
        )
        XCTAssertNil(
            try MailExpectation.parse(["mailbox": .string("inbox")])
                .mismatch(snapshot: snapshot(), mailboxes: mailboxRows())
        )

        XCTAssertThrowsError(try MailExpectation.parse(["gid": .int(7001)])) { error in
            XCTAssertTrue(error.localizedDescription.contains("global id"))
        }
        XCTAssertThrowsError(try MailExpectation.parse(.object([:])))
        XCTAssertThrowsError(try MailExpectation.parse(["flagged": .bool(true)]))
    }

    func testMailboxPathParts() {
        XCTAssertEqual(
            MailMailboxPath.parts(url: "imap://uuid-1/%5BGmail%5D/All%20Mail", name: "All Mail", versionURL: nil),
            ["[Gmail]", "All Mail"]
        )
        let version = URL(fileURLWithPath: "/Users/x/Library/Mail/V10")
        XCTAssertEqual(
            MailMailboxPath.parts(
                url: "file:///Users/x/Library/Mail/V10/uuid-1/INBOX.mbox",
                name: "INBOX",
                versionURL: version
            ),
            ["INBOX"]
        )
        XCTAssertEqual(
            MailMailboxPath.parts(
                url: "file:///Users/x/Library/Mail/V10/uuid-1/Receipts/2026.mbox",
                name: nil,
                versionURL: version
            ),
            ["Receipts", "2026"]
        )
        XCTAssertTrue(MailMailboxPath.isSuperhuman(pathText: "[Superhuman]/Is Snoozed"))
        XCTAssertTrue(MailMailboxPath.isSuperhuman(pathText: "Archive/Muted"))
        XCTAssertFalse(MailMailboxPath.isSuperhuman(pathText: "Archive"))
        XCTAssertTrue(MailMailboxPath.isGmailEmail("me@gmail.com"))
        XCTAssertFalse(MailMailboxPath.isGmailEmail("me@example.com"))
    }

    func testMailboxURLPathAndAccountDerivation() {
        // Account URLs keep the engine's host-plus-segments derivation.
        XCTAssertEqual(MailAccountsDirectory.path(ofURL: "imap://ACCT/INBOX"), "INBOX")
        XCTAssertEqual(MailAccountsDirectory.path(ofURL: "imap://ACCT/%5BGmail%5D/All%20Mail"), "[Gmail]/All Mail")
        XCTAssertEqual(MailAccountsDirectory.accountID(ofURL: "imap://ACCT/INBOX"), "ACCT")
        // A file URL names the account folder after the version folder and
        // the mailbox folders after it, with `.mbox` stripped.
        XCTAssertEqual(
            MailAccountsDirectory.path(ofURL: "file:///Users/x/Library/Mail/V10/LOCAL/Drafts.mbox"),
            "Drafts"
        )
        XCTAssertEqual(
            MailAccountsDirectory.accountID(ofURL: "file:///Users/x/Library/Mail/V10/LOCAL/Drafts.mbox"),
            "LOCAL"
        )
        XCTAssertEqual(
            MailAccountsDirectory.path(ofURL: "file:///Users/x/Library/Mail/V10/LOCAL/Receipts/2026.mbox"),
            "Receipts/2026"
        )
        XCTAssertEqual(
            MailAccountsDirectory.path(ofURL: "file:///Users/x/Library/Mail/V10/LOCAL/Sent%20Messages.mbox"),
            "Sent Messages"
        )
        XCTAssertEqual(
            MailAccountsDirectory.path(ofURL: "file:///Users/x/Library/Mail/V10/LOCAL/%5BGmail%5D/All%20Mail.mbox"),
            "[Gmail]/All Mail"
        )
        // A file URL with a host names that host as the account.
        XCTAssertEqual(MailAccountsDirectory.path(ofURL: "file://ACCT/Drafts.mbox"), "Drafts")
        XCTAssertEqual(MailAccountsDirectory.accountID(ofURL: "file://ACCT/Drafts.mbox"), "ACCT")
        // No URL, no derivation.
        XCTAssertEqual(MailAccountsDirectory.path(ofURL: nil), "")
        XCTAssertNil(MailAccountsDirectory.accountID(ofURL: nil))
    }

    func testAddressing() {
        XCTAssertEqual(MailAddressing.extract("Sender <sender@example.com>"), "sender@example.com")
        XCTAssertEqual(MailAddressing.extract("sender@example.com"), "sender@example.com")
        XCTAssertTrue(MailAddressing.equal("A <SENDER@example.com>", "sender@example.com"))
        XCTAssertTrue(MailAddressing.isValidAddress("Sender <a@b.example>"))
        XCTAssertFalse(MailAddressing.isValidAddress("not-an-address"))
        XCTAssertFalse(MailAddressing.isValidAddress("@example.com"))
        XCTAssertFalse(MailAddressing.isValidAddress("a@"))
        XCTAssertFalse(MailAddressing.isValidAddress("a@b.example\nBcc: x@y.example"))
        // Only the extracted token was validated before: a second address or
        // extra tokens beside it now refuse the whole string.
        XCTAssertFalse(MailAddressing.isValidAddress("a@b.example, evil@x.example"))
        XCTAssertFalse(MailAddressing.isValidAddress("a b@c.example"))
        XCTAssertFalse(MailAddressing.isValidAddress("a@b.example, Name <c@d.example>"))
        XCTAssertFalse(MailAddressing.isValidAddress("Name <c@d.example> extra@x.example"))
        XCTAssertTrue(MailAddressing.isValidAddress("Name <c@d.example>"))
        XCTAssertThrowsError(try MailAddressing.validated(["nope"], field: "to"))
    }

    // MARK: message writes over the fake runner

    func testFlagWriteHappyPathReadsBack() async throws {
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["messageRows"] = [candidateFields()]
        runner.responses["messageHeader"] = [["<abc123@example.com>"]]
        runner.responses["applyToMessage"] = [["ok", "101", "Hello", "sender@example.com", "false", "true", "INBOX"]]

        let payload = try await changePayload(runner: runner, snapshots: [snapshot()], action: .setFlagged(true))
        let results = payload.objectValue?["results"]?.arrayValue
        XCTAssertEqual(payload.objectValue?["status"], .string("ok"))
        XCTAssertEqual(payload.objectValue?["changed"], .int(1))
        XCTAssertEqual(results?.first?.objectValue?["verified"], .bool(true))
        XCTAssertEqual(results?.first?.objectValue?["flagged"], .bool(true))
        XCTAssertEqual(runner.handlers, ["listAccounts", "messageRows", "messageHeader", "applyToMessage"])
    }

    func testExpectationFailureRunsNoScript() async {
        let runner = FakeMailRunner()
        do {
            _ = try await changePayload(
                runner: runner,
                snapshots: [snapshot()],
                action: .setRead(true),
                expectations: [MailExpectation(rowID: 999)]
            )
            XCTFail("expected expectation_failed")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("expectation_failed"))
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testGmailMoveRefusalRunsNoScript() async {
        let runner = FakeMailRunner()
        do {
            _ = try await changePayload(
                runner: runner,
                snapshots: [snapshot(accountEmail: "me@gmail.com")],
                action: .move(mailboxToken: "Archive")
            )
            XCTFail("expected gmail_label_store")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("gmail_label_store"))
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testArchiveUsesAccountArchiveMailboxAndReportsNewID() async throws {
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["messageRows"] = [candidateFields()]
        runner.responses["messageHeader"] = [["abc123@example.com"]]
        runner.responses["applyToMessage"] = [
            ["ok", "101", "Hello", "sender@example.com", "false", "false", "Archive"]
        ]

        let payload = try await changePayload(
            runner: runner,
            snapshots: [snapshot()],
            action: .archive(mailboxToken: nil),
            newID: "V10:13:202"
        )
        let row = payload.objectValue?["results"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(row?["destination"], .string("Archive"))
        XCTAssertEqual(row?["newId"], .string("V10:13:202"))
        XCTAssertEqual(row?["verified"], .bool(true))
        XCTAssertEqual(payload.objectValue?["status"], .string("ok"))
    }

    func testMarkReadEnvelopeReadBackMismatchIsPartial() async throws {
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["messageRows"] = [candidateFields()]
        runner.responses["messageHeader"] = [["abc123@example.com"]]
        runner.responses["applyToMessage"] = [["ok", "101", "Hello", "sender@example.com", "true", "false", "INBOX"]]

        let payload = try await changePayload(
            runner: runner,
            snapshots: [snapshot()],
            action: .setRead(true),
            reread: false
        )
        let row = payload.objectValue?["results"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(row?["envelopeIsRead"], .bool(false))
        XCTAssertEqual(row?["verified"], .bool(false))
        XCTAssertEqual(payload.objectValue?["status"], .string("partial"))
    }

    func testApplyTimeoutIsOutcomeUnknown() async throws {
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["messageRows"] = [candidateFields()]
        runner.responses["messageHeader"] = [["abc123@example.com"]]
        runner.errors["applyToMessage"] = MailWriteError.scriptFailedNumber(number: -1712, message: "timed out")

        let payload = try await changePayload(runner: runner, snapshots: [snapshot()], action: .setFlagged(true))
        let row = payload.objectValue?["results"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(row?["changed"], .null)
        XCTAssertEqual(row?["code"], .string("outcome_unknown"))
        XCTAssertEqual(payload.objectValue?["unknown"], .int(1))
        XCTAssertEqual(payload.objectValue?["status"], .string("error"))
    }

    func testAmbiguousResolutionRefusesBeforeApply() async {
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["messageRows"] = [
            [],
            candidateFields(mailID: 555) + candidateFields(mailID: 556),
        ]

        do {
            _ = try await changePayload(runner: runner, snapshots: [snapshot(messageID: "42")], action: .setRead(true))
            XCTFail("expected reference_ambiguous")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("reference_ambiguous"))
        }
        XCTAssertEqual(runner.applyCount, 0)
    }

    func testWritesDisabledRefusesBeforeScript() async {
        let runner = FakeMailRunner()
        do {
            _ = try await MailMessageWrites.change(
                runner: runner,
                writesEnabled: false,
                context: MailWriteContext(snapshots: [snapshot()], mailboxes: mailboxRows()),
                action: .setRead(true),
                accountToken: nil,
                expectations: nil,
                rereadIsRead: { _ in nil },
                scanDestination: { _, _ in nil }
            )
            XCTFail("expected writes disabled")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Allow tools that make changes"))
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testScriptValuesTravelAsParameters() {
        let secret = "s3cr3t-subject-\(UUID().uuidString)"
        let subroutine = MailScript.makeDraft(
            subject: secret,
            content: "body text",
            sender: "",
            to: ["a@example.com"],
            cc: [],
            bcc: [],
            attachments: ["/tmp/x.pdf"]
        )
        XCTAssertEqual(subroutine.name, "makeDraft")
        XCTAssertTrue(subroutine.parameters.contains(.string(secret)))
        XCTAssertFalse(MailScript.source.contains(secret))
        XCTAssertTrue(MailScript.source.contains("on applyToMessage"))
        XCTAssertTrue(MailScript.source.contains("on replyDraft"))
        XCTAssertTrue(MailScript.source.contains("on forwardDraft"))
    }

    // MARK: drafts

    private func draftReadBackFields(
        subject: String = "Hi there",
        content: String = "Hello body",
        to: String = "a@example.com",
        cc: String = "",
        bcc: String = "",
        attachments: String = "",
        source: String = ""
    ) -> [String] {
        ["ok", subject, content, "", to, cc, bcc, attachments, source]
    }

    func testDraftCreateHappyPath() async throws {
        let runner = FakeMailRunner()
        runner.responses["makeDraft"] = [
            draftReadBackFields(attachments: "notes.txt")
        ]
        let root = tempDirectory()
        let payload = try await MailDraftWrites.create(
            runner: runner,
            writesEnabled: true,
            fields: MailDraftFields(to: ["a@example.com"], subject: "Hi there", body: "Hello body"),
            attachments: [MailAttachmentSpec(name: "notes.txt", data: Data("hello".utf8))],
            stagingDirectory: root.appendingPathComponent("staging"),
            requestStore: MailDraftRequestStore(directory: root.appendingPathComponent("requests")),
            findDraftID: { _, _ in "V10:14:77" }
        )
        let object = payload.objectValue
        XCTAssertEqual(object?["status"], .string("ok"))
        XCTAssertEqual(object?["verified"], .bool(true))
        XCTAssertEqual(object?["draftId"], .string("V10:14:77"))
        let attachment = object?["attachments"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(
            attachment?["sha256"],
            .string("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        )
        // The staged file was cleaned up after success.
        let stagedNames =
            (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("staging").path)) ?? []
        XCTAssertTrue(stagedNames.isEmpty)
    }

    func testDraftCreateInvalidAddressRunsNoScript() async {
        let runner = FakeMailRunner()
        let root = tempDirectory()
        do {
            _ = try await MailDraftWrites.create(
                runner: runner,
                writesEnabled: true,
                fields: MailDraftFields(to: ["not-an-address"], subject: "s"),
                attachments: [],
                stagingDirectory: root,
                requestStore: MailDraftRequestStore(directory: root),
                findDraftID: { _, _ in nil }
            )
            XCTFail("expected invalid address")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not an email address"))
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testDraftCreateReadBackMismatchIsPartial() async throws {
        let runner = FakeMailRunner()
        runner.responses["makeDraft"] = [
            draftReadBackFields(content: "something else entirely")
        ]
        let root = tempDirectory()
        let payload = try await MailDraftWrites.create(
            runner: runner,
            writesEnabled: true,
            fields: MailDraftFields(to: ["a@example.com"], subject: "Hi there", body: "Hello body"),
            attachments: [],
            stagingDirectory: root,
            requestStore: MailDraftRequestStore(directory: root),
            findDraftID: { _, _ in nil }
        )
        XCTAssertEqual(payload.objectValue?["status"], .string("partial"))
        XCTAssertEqual(payload.objectValue?["verified"], .bool(false))
    }

    func testDraftRequestIDDedupeReplays() async throws {
        let runner = FakeMailRunner()
        runner.responses["makeDraft"] = [draftReadBackFields()]
        let root = tempDirectory()
        let store = MailDraftRequestStore(directory: root.appendingPathComponent("requests"))
        func call() async throws -> Value {
            try await MailDraftWrites.create(
                runner: runner,
                writesEnabled: true,
                fields: MailDraftFields(
                    to: ["a@example.com"],
                    subject: "Hi there",
                    body: "Hello body",
                    requestID: "req-42"
                ),
                attachments: [],
                stagingDirectory: root.appendingPathComponent("staging"),
                requestStore: store,
                findDraftID: { _, _ in nil }
            )
        }
        let first = try await call()
        XCTAssertEqual(first.objectValue?["replayed"], nil)
        let second = try await call()
        XCTAssertEqual(second.objectValue?["replayed"], .bool(true))
        XCTAssertEqual(runner.handlers.filter { $0 == "makeDraft" }.count, 1)
    }

    func testDraftRequestIDFingerprintCoversReplyAll() {
        // replyAll changes who the draft goes to without changing the composed
        // body, cc, or bcc, so a replay keyed without it returned the wrong draft.
        func fingerprint(variant: String) -> String {
            MailDraftRequestStore.fingerprint(
                verb: "reply-draft",
                variant: variant,
                to: [],
                cc: [],
                bcc: [],
                subject: "",
                body: "same body",
                account: nil,
                attachmentSHA256s: [],
                sourceKey: "source"
            )
        }
        XCTAssertNotEqual(fingerprint(variant: "single"), fingerprint(variant: "all"))
        XCTAssertEqual(fingerprint(variant: "all"), fingerprint(variant: "all"))
    }

    func testDraftBuilderRefusesControlCharacters() throws {
        var fields = MailDraftFields()
        fields.to = ["a@example.com"]
        fields.subject = "bad\nsubject"
        XCTAssertThrowsError(try MailDraftBuilder.build(fields))
        fields.subject = "fine subject"
        fields.body = "bad\u{0}body"
        XCTAssertThrowsError(try MailDraftBuilder.build(fields))
        fields.body = "line one\nline two\twith tab"
        XCTAssertNoThrow(try MailDraftBuilder.build(fields))
    }

    func testTrappingNumberConversionsReadAsNil() {
        // A corrupt REAL column can hold magnitudes Int64 cannot: converting
        // trapped the process; out-of-range now reads as absent.
        XCTAssertNil(MailIndexValue(kind: .double(1e300)).int64Value)
        XCTAssertNil(MailIndexValue(kind: .double(.nan)).int64Value)
        XCTAssertNil(MailIndexValue(kind: .double(.infinity)).int64Value)
        XCTAssertEqual(MailIndexValue(kind: .double(42.9)).int64Value, 42)
        XCTAssertEqual(MailRuleToggle.keyString(.double(1e300)), "1e+300")
        XCTAssertEqual(MailRuleToggle.keyString(.double(7)), "7")
    }

    func testMboxPathRefusesEscapingSegments() {
        let version = URL(fileURLWithPath: "/tmp/Mail/V10")
        XCTAssertEqual(
            MailLocator.mboxPath(versionURL: version, mailboxURL: "imap://host/%2e%2e%2fsecret"),
            version
        )
        let normal = MailLocator.mboxPath(versionURL: version, mailboxURL: "imap://host/[Gmail]/Sent")
        XCTAssertTrue(normal.path.hasSuffix("host/[Gmail].mbox/Sent.mbox"), normal.path)
    }

    func testAttachmentSpecRefusesOversizedContentBeforeDecoding() {
        let oversized = String(repeating: "A", count: 21_000_000)
        XCTAssertThrowsError(
            try MailAttachmentSpec.parse(
                .object(["name": .string("big.bin"), "content_base64": .string(oversized)]),
                index: 0
            )
        )
    }

    func testDraftRequestIDDifferentContentRefused() async throws {
        let runner = FakeMailRunner()
        runner.responses["makeDraft"] = [draftReadBackFields()]
        let root = tempDirectory()
        let store = MailDraftRequestStore(directory: root.appendingPathComponent("requests"))
        _ = try await MailDraftWrites.create(
            runner: runner,
            writesEnabled: true,
            fields: MailDraftFields(
                to: ["a@example.com"],
                subject: "Hi there",
                body: "Hello body",
                requestID: "req-42"
            ),
            attachments: [],
            stagingDirectory: root,
            requestStore: store,
            findDraftID: { _, _ in nil }
        )
        do {
            _ = try await MailDraftWrites.create(
                runner: runner,
                writesEnabled: true,
                fields: MailDraftFields(
                    to: ["a@example.com"],
                    subject: "Hi there",
                    body: "Different body",
                    requestID: "req-42"
                ),
                attachments: [],
                stagingDirectory: root,
                requestStore: store,
                findDraftID: { _, _ in nil }
            )
            XCTFail("expected request_id_reused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("request_id_reused"))
        }
        XCTAssertEqual(runner.handlers.filter { $0 == "makeDraft" }.count, 1)
    }

    func testDraftRequestIDPendingClaimIsUncertain() async throws {
        let runner = FakeMailRunner()
        let root = tempDirectory()
        let store = MailDraftRequestStore(directory: root.appendingPathComponent("requests"))
        let fingerprint = MailDraftRequestStore.fingerprint(
            verb: "draft-create",
            to: ["a@example.com"],
            cc: [],
            bcc: [],
            subject: "Hi there",
            body: "Hello body",
            account: nil,
            attachmentSHA256s: [],
            sourceKey: nil
        )
        _ = try store.begin(requestID: "req-pending", fingerprint: fingerprint, sourceKey: nil)
        do {
            _ = try await MailDraftWrites.create(
                runner: runner,
                writesEnabled: true,
                fields: MailDraftFields(
                    to: ["a@example.com"],
                    subject: "Hi there",
                    body: "Hello body",
                    requestID: "req-pending"
                ),
                attachments: [],
                stagingDirectory: root,
                requestStore: store,
                findDraftID: { _, _ in nil }
            )
            XCTFail("expected draft_state_uncertain")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("draft_state_uncertain"))
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testAttachmentSpecParsingAndDecoding() throws {
        let encoded = Data("hello".utf8).base64EncodedString()
        let spec = try MailAttachmentSpec.parse(
            ["name": .string("notes.txt"), "content_base64": .string(encoded)],
            index: 0
        )
        XCTAssertEqual(spec.data, Data("hello".utf8))
        let alias = try MailAttachmentSpec.parse(
            ["name": .string("n.txt"), "contentBase64": .string(encoded)],
            index: 1
        )
        XCTAssertEqual(alias.data, spec.data)
        XCTAssertThrowsError(try MailAttachmentSpec.parse(["path": .string("/etc/hosts")], index: 0))
        XCTAssertThrowsError(
            try MailAttachmentSpec.parse(
                ["name": .string("x"), "content_base64": .string("!!!not-base64!!!")],
                index: 0
            )
        )
        let decoded = try MailDraftBuilder.decode([
            MailAttachmentSpec(name: "a.txt", data: Data("one".utf8)),
            MailAttachmentSpec(name: "A.TXT", data: Data("two".utf8)),
            MailAttachmentSpec(name: "../evil/name:with:colons.txt", data: Data("three".utf8)),
        ])
        XCTAssertEqual(decoded.map(\.name), ["a.txt", "A-2.TXT", "evilnamewithcolons.txt"])
        XCTAssertEqual(MailDraftBuilder.safeName("..."), "attachment")
    }

    // MARK: reply and forward

    private func sourceContent(
        body: String = "Original text here.",
        attachments: [String] = []
    ) -> MailSourceContent {
        MailSourceContent(
            headers: [
                (name: "From", value: "Sender <sender@example.com>"),
                (name: "Subject", value: "Hello"),
                (name: "Date", value: "Tue, 9 Dec 2025 10:30:00 +0000"),
                (name: "To", value: "me@example.com"),
            ],
            body: body,
            attachmentNames: attachments
        )
    }

    func testReplyDraftHappyPathThreaded() async throws {
        let source = sourceContent()
        let content = MailComposeText.compose(
            verb: "reply-draft",
            body: "Thanks!",
            source: source,
            original: source.body
        )
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["messageRows"] = [candidateFields()]
        runner.responses["messageHeader"] = [["<abc123@example.com>"]]
        runner.responses["replyDraft"] = [
            draftReadBackFields(
                subject: "Re: Hello",
                content: content,
                to: "sender@example.com",
                source:
                    "In-Reply-To: <abc123@example.com>\nReferences: <abc123@example.com>\nSubject: Re: Hello\n\nquoted"
            )
        ]
        let root = tempDirectory()
        let payload = try await MailDraftWrites.reply(
            runner: runner,
            writesEnabled: true,
            context: MailWriteContext(snapshots: [snapshot()], mailboxes: mailboxRows()),
            snapshot: snapshot(),
            source: source,
            body: "Thanks!",
            replyAll: false,
            cc: [],
            bcc: [],
            attachments: [],
            accountToken: nil,
            requestID: nil,
            expectation: nil,
            stagingDirectory: root,
            requestStore: MailDraftRequestStore(directory: root),
            findDraftID: { _, _ in nil }
        )
        XCTAssertEqual(payload.objectValue?["threaded"], .bool(true))
        XCTAssertEqual(payload.objectValue?["verified"], .bool(true))
        XCTAssertEqual(payload.objectValue?["status"], .string("ok"))
    }

    func testReplyToDraftSourceRefused() async {
        let runner = FakeMailRunner()
        let root = tempDirectory()
        let draftSnapshot = snapshot(path: ["Drafts"], mailboxRole: .drafts)
        do {
            _ = try await MailDraftWrites.reply(
                runner: runner,
                writesEnabled: true,
                context: MailWriteContext(snapshots: [draftSnapshot], mailboxes: mailboxRows()),
                snapshot: draftSnapshot,
                source: sourceContent(),
                body: "hi",
                replyAll: false,
                cc: [],
                bcc: [],
                attachments: [],
                accountToken: nil,
                requestID: nil,
                expectation: nil,
                stagingDirectory: root,
                requestStore: MailDraftRequestStore(directory: root),
                findDraftID: { _, _ in nil }
            )
            XCTFail("expected source_is_draft")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("source_is_draft"))
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testForwardWithBodyReportsOriginalsNotCarried() async throws {
        let source = sourceContent(attachments: ["a.pdf", "b.png"])
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["messageRows"] = [candidateFields()]
        runner.responses["messageHeader"] = [["abc123@example.com"]]
        runner.responses["forwardDraft"] = [
            draftReadBackFields(
                subject: "Fwd: Hello",
                content: "see below",
                to: "other@example.com"
            )
        ]
        let root = tempDirectory()
        let payload = try await MailDraftWrites.forward(
            runner: runner,
            writesEnabled: true,
            context: MailWriteContext(snapshots: [snapshot()], mailboxes: mailboxRows()),
            snapshot: snapshot(),
            source: source,
            to: ["other@example.com"],
            cc: [],
            bcc: [],
            body: "see below",
            attachments: [],
            accountToken: nil,
            requestID: nil,
            expectation: nil,
            stagingDirectory: root,
            requestStore: MailDraftRequestStore(directory: root),
            findDraftID: { _, _ in nil }
        )
        let rows = payload.objectValue?["attachments"]?.arrayValue ?? []
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.objectValue?["name"], .string("a.pdf"))
        XCTAssertEqual(rows.first?.objectValue?["carried"], .bool(false))
        // The forward script was told to set the whole text.
        let call = runner.calls.first(where: { $0.handler == "forwardDraft" })
        XCTAssertTrue(call?.parameters.contains(.boolean(true)) ?? false)
        XCTAssertEqual(payload.objectValue?["status"], .string("partial"))
    }

    func testForwardWithoutTextKeepsMailCarriedAttachments() async throws {
        let source = sourceContent(body: "", attachments: ["a.pdf"])
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["messageRows"] = [candidateFields()]
        runner.responses["messageHeader"] = [["abc123@example.com"]]
        runner.responses["forwardDraft"] = [
            draftReadBackFields(
                subject: "Fwd: Hello",
                content: "Begin forwarded message:",
                to: "other@example.com",
                attachments: "a.pdf"
            )
        ]
        let root = tempDirectory()
        let payload = try await MailDraftWrites.forward(
            runner: runner,
            writesEnabled: true,
            context: MailWriteContext(snapshots: [snapshot()], mailboxes: mailboxRows()),
            snapshot: snapshot(),
            source: source,
            to: ["other@example.com"],
            cc: [],
            bcc: [],
            body: nil,
            attachments: [],
            accountToken: nil,
            requestID: nil,
            expectation: nil,
            stagingDirectory: root,
            requestStore: MailDraftRequestStore(directory: root),
            findDraftID: { _, _ in nil }
        )
        let rows = payload.objectValue?["attachments"]?.arrayValue ?? []
        XCTAssertEqual(rows.first?.objectValue?["carried"], .bool(true))
        let call = runner.calls.first(where: { $0.handler == "forwardDraft" })
        XCTAssertTrue(call?.parameters.contains(.boolean(false)) ?? false)
    }

    func testComposeTextAndDeliveredTo() {
        let source = sourceContent()
        let reply = MailComposeText.compose(verb: "reply-draft", body: "Thanks!", source: source, original: source.body)
        XCTAssertTrue(reply.hasPrefix("Thanks!\n"))
        XCTAssertTrue(reply.contains("Sender <sender@example.com> wrote:"))
        XCTAssertTrue(reply.contains("> Original text here."))

        let forward = MailComposeText.compose(verb: "forward-draft", body: nil, source: source, original: source.body)
        XCTAssertTrue(forward.contains("Begin forwarded message:"))
        XCTAssertTrue(forward.contains("From: Sender <sender@example.com>"))
        XCTAssertTrue(forward.contains("Original text here."))

        let delivered = MailSourceContent(
            headers: [
                (name: "Original-Recipient", value: "rfc822; me@example.com"),
                (name: "Delivered-To", value: "other@example.com"),
            ],
            body: "",
            attachmentNames: []
        )
        XCTAssertEqual(MailComposeText.deliveredTo(delivered), ["me@example.com", "other@example.com"])
    }

    // MARK: mailbox create

    func testMailboxCreateAndRefusals() async throws {
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["createMailbox"] = [["created", "2026"]]
        let payload = try await MailMailboxWrites.create(
            runner: runner,
            writesEnabled: true,
            name: "Receipts/2026",
            account: "me@example.com"
        )
        XCTAssertEqual(payload.objectValue?["created"], .bool(true))
        XCTAssertEqual(payload.objectValue?["verified"], .bool(true))

        XCTAssertThrowsError(try MailMailboxWrites.validatedPath("Receipts//2026"))
        XCTAssertThrowsError(try MailMailboxWrites.validatedPath("[Gmail]/Stuff"))
        XCTAssertThrowsError(try MailMailboxWrites.validatedPath("[Superhuman]/Muted"))
        XCTAssertThrowsError(try MailMailboxWrites.validatedPath(String(repeating: "a", count: 300)))
    }

    // MARK: templates

    func testTemplateStoreSaveListRender() throws {
        let store = MailTemplateStore(directory: tempDirectory().appendingPathComponent("templates"))
        let saved = try store.save(
            name: "Hello Template",
            fields: MailTemplateFields(
                subject: "Hi {{name}}",
                body: "Dear {{name}}, about {{topic}}",
                to: ["{{name}}@example.com"]
            ),
            replace: false
        )
        XCTAssertEqual(saved.subject, "Hi {{name}}")
        XCTAssertThrowsError(try store.save(name: "Hello Template", fields: MailTemplateFields(), replace: false)) {
            error in
            XCTAssertTrue(error.localizedDescription.contains("template_exists"))
        }
        _ = try store.save(name: "Hello Template", fields: MailTemplateFields(subject: "New"), replace: true)

        let loaded = try store.load("Hello Template")
        XCTAssertEqual(loaded.subject, "New")
        let summaries = store.list()
        XCTAssertEqual(summaries.first?.objectValue?["name"], .string("Hello Template"))

        let rendered = MailTemplates.render(
            MailTemplate(
                subject: "Hi {{name}}",
                body: "{{name}} / {{topic}}",
                to: [],
                cc: [],
                bcc: [],
                account: "",
                updatedAt: nil
            ),
            variables: ["name": "Sam", "unused": "x"]
        )
        XCTAssertEqual(rendered.fields.subject, "Hi Sam")
        XCTAssertEqual(rendered.missing, ["topic"])
        XCTAssertEqual(rendered.unused, ["unused"])

        XCTAssertFalse(MailTemplates.isValidName("-bad"))
        XCTAssertFalse(MailTemplates.isValidName("has/slash"))
        XCTAssertFalse(MailTemplates.isValidName(String(repeating: "a", count: 65)))
        XCTAssertTrue(MailTemplates.isValidName("Hello Template-1.0"))
        XCTAssertThrowsError(try store.load("Missing One")) { error in
            XCTAssertTrue(error.localizedDescription.contains("template_not_found"))
        }
    }

    func testEmptyAccountTokenMeansNoAccountGiven() throws {
        let built = try MailDraftBuilder.build(MailDraftFields(to: ["a@example.com"], account: ""))
        XCTAssertNil(built.accountToken)
    }

    func testDraftBuilderAppliesTemplateAndRefusesMissingVariables() throws {
        let template = MailTemplate(
            subject: "Hi {{name}}",
            body: "Body for {{name}}",
            to: ["team@example.com"],
            cc: [],
            bcc: [],
            account: "",
            updatedAt: nil
        )
        let built = try MailDraftBuilder.build(
            MailDraftFields(template: template, templateName: "T", variables: ["name": "Sam"])
        )
        XCTAssertEqual(built.subject, "Hi Sam")
        XCTAssertEqual(built.to, ["team@example.com"])
        XCTAssertEqual(built.templateInfoName, "T")

        XCTAssertThrowsError(
            try MailDraftBuilder.build(MailDraftFields(template: template, templateName: "T", variables: [:]))
        )
    }

    // MARK: rule toggle

    func testRuleToggleTransformPreservesStoredForm() throws {
        let wrapped: [String: Any] = ["data": ["rule-1": ["value": true, "other": 7] as [String: Any]]]
        let updated = try MailRuleToggle.updatedActivePlist(wrapped, ruleID: "rule-1", enabled: false) as? [String: Any]
        let entry = (updated?["data"] as? [String: Any])?["rule-1"] as? [String: Any]
        XCTAssertEqual((entry?["value"] as? NSNumber)?.boolValue, false)
        XCTAssertEqual((entry?["other"] as? NSNumber)?.intValue, 7)

        let plain =
            try MailRuleToggle.updatedActivePlist(["rule-2": true], ruleID: "rule-2", enabled: false) as? [String: Any]
        XCTAssertEqual((plain?["rule-2"] as? NSNumber)?.boolValue, false)

        let added =
            try MailRuleToggle.updatedActivePlist(["data": [String: Any]()], ruleID: "rule-3", enabled: true)
            as? [String: Any]
        let addedEntry = (added?["data"] as? [String: Any])?["rule-3"] as? [String: Any]
        XCTAssertEqual((addedEntry?["value"] as? NSNumber)?.boolValue, true)

        XCTAssertThrowsError(try MailRuleToggle.updatedActivePlist(nil, ruleID: "r", enabled: true))
        XCTAssertEqual(MailRuleToggle.keyString(.string("abc")), "abc")
        XCTAssertEqual(MailRuleToggle.keyString(.int(42)), "42")
    }

    func testRuleToggleGrantBlockedAndAtomicWrite() throws {
        let directory = tempDirectory()
        let url = directory.appendingPathComponent("RulesActiveState.plist")
        let stored: [String: Any] = ["data": ["rule-1": ["value": true] as [String: Any]]]
        let data = try PropertyListSerialization.data(fromPropertyList: stored, format: .xml, options: 0)
        try data.write(to: url)
        let before = try Data(contentsOf: url)

        XCTAssertThrowsError(
            try MailRuleToggle.apply(
                activePlist: stored,
                activeURL: url,
                ruleID: "rule-1",
                enabled: false,
                isWritable: false
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("read-only"))
        }
        XCTAssertEqual(try Data(contentsOf: url), before)

        try MailRuleToggle.apply(
            activePlist: stored,
            activeURL: url,
            ruleID: "rule-1",
            enabled: false,
            isWritable: true
        )
        let afterData = try Data(contentsOf: url)
        let after =
            try PropertyListSerialization.propertyList(from: afterData, options: [], format: nil) as? [String: Any]
        let entry = (after?["data"] as? [String: Any])?["rule-1"] as? [String: Any]
        XCTAssertEqual((entry?["value"] as? NSNumber)?.boolValue, false)
        // No temporary file left behind.
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(names, ["RulesActiveState.plist"])
    }

    // MARK: tool surface and gating

    func testWriteToolsListedAndGated() async throws {
        let runner = FakeMailRunner()
        let service = MailService(mailDirectoryURL: tempDirectory(), scriptRunner: runner)
        let names = Set(service.tools.map(\.name))
        for expected in [
            "mail_messages_archive", "mail_messages_move", "mail_messages_flag", "mail_messages_mark_read",
            "mail_mailboxes_create", "mail_draft_create", "mail_reply_draft", "mail_forward_draft",
            "mail_rule_set_enabled", "mail_template_save", "mail_templates_list",
            "mail_template_delete", "mail_messages_open",
        ] {
            XCTAssertTrue(names.contains(expected), "missing \(expected)")
        }
        let writeNames = service.writeToolNames
        XCTAssertTrue(writeNames.contains("mail_messages_flag"))
        XCTAssertTrue(writeNames.contains("mail_template_delete"))
        XCTAssertTrue(writeNames.contains("mail_messages_open"))
        XCTAssertFalse(writeNames.contains("mail_templates_list"))
        XCTAssertFalse(writeNames.contains("mail_messages_search"))

        let defaults = UserDefaults(suiteName: "MailTierDTests-\(UUID().uuidString)")!
        ServiceWrites.setEnabled(false, serviceID: "MailService", defaults: defaults)
        let listed = Set(service.listedTools(defaults: defaults).map(\.name))
        XCTAssertFalse(listed.contains("mail_messages_flag"))
        XCTAssertTrue(listed.contains("mail_messages_search"))

        ServiceWrites.setEnabled(true, serviceID: "MailService", defaults: defaults)
        XCTAssertTrue(Set(service.listedTools(defaults: defaults).map(\.name)).contains("mail_messages_flag"))

        // A direct call while writes are off is refused before anything runs.
        ServiceWrites.setEnabled(false, serviceID: "MailService", defaults: defaults)
        do {
            _ = try await service.call(
                tool: "mail_messages_flag",
                with: ["ids": .array([.string("V10:12:101")])],
                defaults: defaults
            )
            XCTFail("expected writes disabled")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Allow tools that make changes"))
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    // MARK: template delete and message open (Tier E)

    func testTemplateStoreDelete() throws {
        let store = MailTemplateStore(directory: tempDirectory().appendingPathComponent("templates"))
        _ = try store.save(name: "To Go", fields: MailTemplateFields(subject: "Hi"), replace: false)
        XCTAssertEqual(store.list().count, 1)

        try store.delete("To Go")
        XCTAssertEqual(store.list().count, 0)
        XCTAssertThrowsError(try store.load("To Go")) { error in
            XCTAssertTrue(error.localizedDescription.contains("template_not_found"))
        }
        XCTAssertThrowsError(try store.delete("To Go")) { error in
            XCTAssertTrue(error.localizedDescription.contains("template_not_found"))
        }
        XCTAssertThrowsError(try store.delete("has/slash")) { error in
            XCTAssertTrue(error.localizedDescription.contains("not a template name"))
        }
    }

    private func openPayload(runner: FakeMailRunner) async throws -> Value {
        try await MailMessageWrites.open(
            runner: runner,
            writesEnabled: true,
            context: MailWriteContext(snapshots: [snapshot()], mailboxes: mailboxRows(), versionURL: nil)
        )
    }

    private func openRunner(openFields: [String]) -> FakeMailRunner {
        let runner = FakeMailRunner()
        runner.responses = [
            "listAccounts": [accountsFields()],
            "messageRows": [candidateFields()],
            "messageHeader": [["<abc123@example.com>"]],
            "openMessage": [openFields],
        ]
        return runner
    }

    func testOpenResolvesVerifiesAndOpens() async throws {
        let runner = openRunner(openFields: ["ok", "Hello", "sender@example.com"])
        let payload = try await openPayload(runner: runner)
        XCTAssertEqual(payload.objectValue?["status"], .string("ok"))
        XCTAssertEqual(payload.objectValue?["opened"], .bool(true))
        XCTAssertEqual(payload.objectValue?["verified"], .bool(true))
        XCTAssertEqual(payload.objectValue?["id"], .string("V10:12:101"))
        XCTAssertEqual(payload.objectValue?["rowID"], .int(101))
        XCTAssertEqual(payload.objectValue?["deepLink"], .string("message://abc123@example.com"))
        XCTAssertEqual(payload.objectValue?["account"], .string("iCloud"))
        XCTAssertEqual(payload.objectValue?["mailbox"], .string("INBOX"))
        // Resolve in Mail first, then the opening script re-verifies inside Mail.
        XCTAssertEqual(runner.handlers, ["listAccounts", "messageRows", "messageHeader", "openMessage"])
        let openCall = runner.calls.last
        XCTAssertEqual(openCall?.parameters.count, 12)
        XCTAssertTrue(openCall?.parameters.contains(.string("iCloud")) ?? false)
        XCTAssertTrue(openCall?.parameters.contains(.string("INBOX")) ?? false)
        XCTAssertTrue(openCall?.parameters.contains(.string("101")) ?? false)
    }

    func testOpenRefusesMismatchAndMissing() async throws {
        let mismatch = openRunner(openFields: ["mismatch", "Other subject", "other@example.com"])
        do {
            _ = try await openPayload(runner: mismatch)
            XCTFail("expected expectation failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no longer matches"))
            XCTAssertTrue(error.localizedDescription.contains("nothing was opened"))
        }
        XCTAssertEqual(mismatch.handlers.last, "openMessage")

        let missing = openRunner(openFields: ["notfound", "", ""])
        do {
            _ = try await openPayload(runner: missing)
            XCTFail("expected not found")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("nothing was opened"))
        }

        do {
            _ = try await MailMessageWrites.open(
                runner: openRunner(openFields: ["ok", "", ""]),
                writesEnabled: false,
                context: MailWriteContext(snapshots: [snapshot()], mailboxes: mailboxRows(), versionURL: nil)
            )
            XCTFail("expected writes disabled")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Allow tools that make changes"))
        }
    }
}
/// Pure Tier B decoding, query-building, and shaping tests.
final class MailTierBPureTests: XCTestCase {
    func testMessageRefParsing() {
        XCTAssertEqual(MailMessageRef.parse("V10:1:3"), .envelope(Envelope.Message.Identifier("V10:1:3")!))
        XCTAssertEqual(MailMessageRef.parse("42"), .rowID(42))
        XCTAssertEqual(MailMessageRef.parse("rowid:42"), .rowID(42))
        XCTAssertEqual(MailMessageRef.parse("mid:<a@example.com>"), .mid("<a@example.com>"))
        XCTAssertEqual(MailMessageRef.parse("gid:1001"), .gid(1001))
        XCTAssertEqual(MailMessageRef.parse("conv:100"), .conv(100))
        XCTAssertTrue(MailMessageRef.parse("mid:") == nil)
        XCTAssertTrue(MailMessageRef.parse("gid:99999999999999999999") == nil)
        XCTAssertTrue(MailMessageRef.parse("not a ref") == nil)
        XCTAssertTrue(MailMessageRef.parse("-5") == nil)
        XCTAssertTrue(MailMessageRef.mid("x").isMultiMatch)
        XCTAssertFalse(MailMessageRef.rowID(1).isMultiMatch)
    }

    func testFlagColorAndFlagsDecoding() {
        XCTAssertEqual(MailFlagColor.code(forName: "red"), 1)
        XCTAssertEqual(MailFlagColor.code(forName: "gray"), 7)
        XCTAssertNil(MailFlagColor.code(forName: "pink"))
        XCTAssertEqual(MailFlagColor.value(code: 0), .null)
        XCTAssertEqual(MailFlagColor.value(code: nil), .null)
        XCTAssertEqual(
            MailFlagColor.value(code: 5).objectValue,
            ["code": .int(5), "name": .string("blue"), "inferred": .bool(true)]
        )
        XCTAssertEqual(MailFlagColor.value(code: 9).objectValue?["name"], .null)

        // Bits: 0 read, 2 answered, 4 flagged, 6 draft, 8 forwarded, 9 redirected.
        let decoded = MailFlags.decode((3 << 10) | (1 << 9) | (1 << 4) | (1 << 0))
        XCTAssertEqual(decoded["read"], .bool(true))
        XCTAssertEqual(decoded["flagged"], .bool(true))
        XCTAssertEqual(decoded["redirected"], .bool(true))
        XCTAssertEqual(decoded["answered"], .bool(false))
        XCTAssertEqual(decoded["attachmentCount"], .int(3))
        XCTAssertEqual(decoded["attachmentCountKnown"], .bool(true))
        let unknown = MailFlags.decode(63 << 10)
        XCTAssertEqual(unknown["attachmentCount"], .int(0))
        XCTAssertEqual(unknown["attachmentCountKnown"], .bool(false))
        XCTAssertEqual(MailFlags.decode(nil)["read"], .bool(false))
    }

    func testCategoryDecorationAndPrimaryReason() {
        // Pairing matches the rollup: subtype personal (1) rolls up to primary (0).
        let primary = MailCategories.decorate(
            modelCategory: 0,
            modelSubcategory: 1,
            categoryIsTemporary: false,
            highImpact: false,
            modelVersion: 3
        )
        XCTAssertEqual(primary["type"], .string("primary"))
        XCTAssertEqual(primary["subtype"], .string("personal"))
        XCTAssertEqual(primary["state"], .string("model"))
        XCTAssertEqual(primary["effective"], .string("primary"))
        XCTAssertNil(primary["warnings"])

        // A mismatched pair warns, as the engine's pairing check does.
        let mismatched = MailCategories.decorate(
            modelCategory: 0,
            modelSubcategory: 2,
            categoryIsTemporary: nil,
            highImpact: nil,
            modelVersion: nil
        )
        XCTAssertEqual(mismatched["warnings"], .array([.string("category_pairing_unexpected")]))

        let temporary = MailCategories.decorate(
            modelCategory: 3,
            modelSubcategory: 2,
            categoryIsTemporary: true,
            highImpact: true,
            modelVersion: nil
        )
        XCTAssertEqual(temporary["state"], .string("temporary"))
        XCTAssertEqual(temporary["highImpact"], .bool(true))

        let uncategorized = MailCategories.decorate(
            modelCategory: nil,
            modelSubcategory: nil,
            categoryIsTemporary: nil,
            highImpact: nil,
            modelVersion: nil
        )
        XCTAssertEqual(uncategorized["state"], .string("uncategorized"))
        XCTAssertEqual(uncategorized["type"], .null)

        let unknown = MailCategories.decorate(
            modelCategory: 9,
            modelSubcategory: nil,
            categoryIsTemporary: nil,
            highImpact: nil,
            modelVersion: nil
        )
        XCTAssertEqual(unknown["type"], .object(["code": .int(9), "name": .null]) as Value)

        XCTAssertEqual(MailCategories.primaryReason(modelCategory: 0, isUrgent: false), "category")
        XCTAssertEqual(MailCategories.primaryReason(modelCategory: 2, isUrgent: true), "time-sensitive")
        XCTAssertNil(MailCategories.primaryReason(modelCategory: 2, isUrgent: false))
        XCTAssertEqual(MailCategories.primaryReason(modelCategory: nil, isUrgent: true), "time-sensitive")
    }

    func testCategoryRollup() {
        let rollup = MailCategories.rollup(rows: [
            MailCategoryCountRow(modelCategory: 0, modelSubcategory: 1, highImpact: 0, temporary: 0, count: 2),
            MailCategoryCountRow(modelCategory: 0, modelSubcategory: nil, highImpact: 1, temporary: 0, count: 1),
            MailCategoryCountRow(modelCategory: 2, modelSubcategory: 5, highImpact: 1, temporary: 0, count: 4),
            MailCategoryCountRow(modelCategory: nil, modelSubcategory: nil, highImpact: 0, temporary: 0, count: 3),
            MailCategoryCountRow(modelCategory: 7, modelSubcategory: 0, highImpact: 0, temporary: 1, count: 1),
        ])
        XCTAssertEqual(rollup["uncategorized"], .int(3))
        XCTAssertEqual(rollup["total"], .int(11))
        let categories = rollup["categories"]?.arrayValue ?? []
        XCTAssertEqual(categories.count, 3)
        XCTAssertEqual(categories[0].objectValue?["type"], .string("primary"))
        XCTAssertEqual(categories[0].objectValue?["count"], .int(3))
        XCTAssertEqual(categories[0].objectValue?["highImpact"], .int(1))
        XCTAssertEqual(categories[1].objectValue?["type"], .string("updates"))
        XCTAssertEqual(
            categories[1].objectValue?["subtypes"]?.arrayValue?.first?.objectValue?["subtype"],
            .string("news")
        )
        XCTAssertEqual(categories[2].objectValue?["type"], .object(["code": .int(7), "name": .null]) as Value)
        XCTAssertEqual(categories[2].objectValue?["temporary"], .int(1))
    }

    func testSummaryDecoding() throws {
        // Flat keys in a plain plist.
        let plain = try PropertyListSerialization.data(
            fromPropertyList: ["generatedSummary.topLine": "Top", "generatedSummary.synopsis": "Syn"],
            format: .binary,
            options: 0
        )
        let flat = MailSummaries.decode(plain)
        XCTAssertEqual(flat.topLine, "Top")
        XCTAssertEqual(flat.synopsis, "Syn")

        // Nested generatedSummary dictionary.
        let nested = try PropertyListSerialization.data(
            fromPropertyList: ["generatedSummary": ["topLine": "NTop", "synopsis": "NSyn"]],
            format: .binary,
            options: 0
        )
        XCTAssertEqual(MailSummaries.decode(nested).topLine, "NTop")

        // NSAttributedString leaf, as live generated summaries store it.
        let attributed = try PropertyListSerialization.data(
            fromPropertyList: [
                "generatedSummary.topLine": ["NSString": "Attr top", "NSAttributes": ["x": 1]]
            ],
            format: .binary,
            options: 0
        )
        XCTAssertEqual(MailSummaries.decode(attributed).topLine, "Attr top")

        // A keyed archiver, as NSKeyedArchiver writes it.
        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: NSDictionary(dictionary: [
                "generatedSummary.topLine": "Arch top",
                "generatedSummary.synopsis": "Arch syn",
            ]),
            requiringSecureCoding: false
        )
        let decoded = MailSummaries.decode(archived)
        XCTAssertEqual(decoded.topLine, "Arch top")
        XCTAssertEqual(decoded.synopsis, "Arch syn")

        XCTAssertEqual(MailSummaries.decode(nil).topLine, nil)
        XCTAssertEqual(MailSummaries.decode(Data([0x00, 0x01])).synopsis, nil)
        let blank = try PropertyListSerialization.data(
            fromPropertyList: ["generatedSummary.topLine": "$null"],
            format: .binary,
            options: 0
        )
        XCTAssertEqual(MailSummaries.decode(blank).topLine, nil)
    }

    func testMimePartWalking() {
        let mime = """
            Message-ID: <m@example.com>
            Content-Type: multipart/mixed; boundary=b

            preamble
            --b
            Content-Type: multipart/related; boundary=r

            --r
            Content-Type: text/plain; charset=utf-8

            inner text
            --r
            Content-Type: image/png
            Content-Disposition: inline; filename="pic.png"
            Content-Transfer-Encoding: base64

            aGVsbG8=
            --r--
            --b
            Content-Type: application/pdf; name="doc.pdf"
            Content-Disposition: attachment
            X-Apple-Content-Length: 99

            --b
            Content-Type: application/octet-stream
            Content-Transfer-Encoding: quoted-printable

            a=20b=
            soft
            --b--
            epilogue
            """
        let parts = MailMimeParts.parts(in: framed(mime))
        XCTAssertEqual(parts.map(\.partID), ["1.1", "1.2", "2", "3"])
        XCTAssertEqual(parts[0].contentType, "text/plain")
        XCTAssertEqual(String(decoding: parts[0].payload, as: UTF8.self), "inner text")
        XCTAssertTrue(parts[0].downloaded)
        XCTAssertFalse(parts[0].isAttachment)
        XCTAssertEqual(String(decoding: parts[1].payload, as: UTF8.self), "hello")
        XCTAssertEqual(parts[1].filename, "pic.png")
        XCTAssertTrue(parts[2].isStub)
        XCTAssertFalse(parts[2].downloaded)
        XCTAssertEqual(parts[2].size, 99)
        XCTAssertEqual(parts[2].filename, "doc.pdf")
        XCTAssertEqual(String(decoding: parts[3].payload, as: UTF8.self), "a bsoft")

        // A lone leaf message is part 1; bad framing yields no parts.
        let lone = MailMimeParts.parts(in: framed("Content-Type: text/plain\n\nbody"))
        XCTAssertEqual(lone.map(\.partID), ["1"])
        XCTAssertEqual(MailMimeParts.parts(in: Data("garbage".utf8)), [])
        XCTAssertEqual(MailMimeParts.parts(in: Data("999999\nshort".utf8)), [])
    }

    func testLocatorPaths() throws {
        XCTAssertEqual(MailLocator.digitDirs(rowID: 1), [])
        XCTAssertEqual(MailLocator.digitDirs(rowID: 1000), ["1"])
        XCTAssertEqual(MailLocator.digitDirs(rowID: 12345), ["2", "1"])

        let version = URL(fileURLWithPath: "/tmp/Mail/V10")
        XCTAssertEqual(
            MailLocator.mboxPath(versionURL: version, mailboxURL: "imap://ACCT/INBOX").path,
            "/tmp/Mail/V10/ACCT/INBOX.mbox"
        )
        XCTAssertEqual(
            MailLocator.mboxPath(versionURL: version, mailboxURL: "imap://ACCT/Projects/2026").path,
            "/tmp/Mail/V10/ACCT/Projects.mbox/2026.mbox"
        )
        XCTAssertEqual(
            MailLocator.mboxPath(versionURL: version, mailboxURL: "file:///tmp/Mail/V10/ACCT/INBOX.mbox").path,
            "/tmp/Mail/V10/ACCT/INBOX.mbox"
        )
        // A file URL outside this store does not become the mbox.
        XCTAssertNotEqual(
            MailLocator.mboxPath(versionURL: version, mailboxURL: "file:///elsewhere/INBOX.mbox").path,
            "/elsewhere/INBOX.mbox"
        )

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let versionURL = root.appendingPathComponent("V10")
        let folder = versionURL.appendingPathComponent("ACCT/INBOX.mbox/STORE/Data/Attachments/7/2")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("bytes".utf8).write(to: folder.appendingPathComponent("report.pdf"))
        let located = MailLocator.locateAttachment(
            versionURL: versionURL,
            mailboxURL: "imap://ACCT/INBOX",
            storeUUID: "STORE",
            rowID: 7,
            attachmentID: "2",
            filename: "report.pdf"
        )
        XCTAssertEqual(located?.path, folder.appendingPathComponent("report.pdf").path)
        // Traversal out of the attachments folder is refused.
        XCTAssertNil(
            MailLocator.locateAttachment(
                versionURL: versionURL,
                mailboxURL: "imap://ACCT/INBOX",
                storeUUID: "STORE",
                rowID: 7,
                attachmentID: "../2",
                filename: "report.pdf"
            )
        )
        XCTAssertNil(
            MailLocator.locateAttachment(
                versionURL: versionURL,
                mailboxURL: "imap://ACCT/INBOX",
                storeUUID: nil,
                rowID: 7,
                attachmentID: "2",
                filename: nil
            )
        )
        try? FileManager.default.removeItem(at: root)
    }

    func testQueryBuildersGateOnSchema() throws {
        let schema = MailIndexSchema(tables: [
            "messages": [
                "mailbox", "subject", "sender", "date_received", "read", "message_id",
                "flagged", "flag_color", "is_urgent", "conversation_id", "deleted",
            ],
            "mailboxes": ["url"],
            "subjects": ["subject"],
            "addresses": ["address"],
            "labels": ["message_id", "mailbox_id"],
        ])
        let scope = MailIndexScope(mailboxRowIDs: [1, 2], unreadOnly: true, since: nil, excludeDeleted: true)
        let flagged = try MailIndexQuery.rows(
            schema: schema,
            predicate: .flagged(colorCode: 1),
            scope: scope,
            sort: .received,
            limit: 10,
            offset: 5
        )
        XCTAssertTrue(flagged.sql.contains("m.flagged = 1 AND m.flag_color = ?"))
        XCTAssertTrue(flagged.sql.contains("m.mailbox IN (?, ?)"))
        XCTAssertTrue(flagged.sql.contains("EXISTS (SELECT 1 FROM labels"))
        XCTAssertTrue(flagged.sql.contains("COALESCE(m.read, 0) = 0"))
        XCTAssertTrue(flagged.sql.contains("ORDER BY m.date_received DESC, m.ROWID ASC LIMIT ? OFFSET ?"))
        XCTAssertEqual(
            flagged.bindings,
            [.integer(1), .integer(1), .integer(2), .integer(1), .integer(2), .integer(10), .integer(5)]
        )
        XCTAssertThrowsError(
            try MailIndexQuery.rows(
                schema: schema,
                predicate: .urgent,
                scope: scope,
                sort: .sent,
                limit: 1,
                offset: 0
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("date_sent"))
        }
        XCTAssertThrowsError(
            try MailIndexQuery.predicateClause(schema: schema, predicate: .followUp)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("follow_up_start_date"))
        }
        let page = try MailIndexQuery.conversationPage(
            schema: schema,
            predicate: .flagged(colorCode: nil),
            scope: scope,
            sort: .received,
            limit: 3,
            offset: 0
        )
        XCTAssertTrue(page.sql.contains("GROUP BY m.conversation_id ORDER BY latest DESC"))
    }

    func testRowShapingFromDict() {
        let dict: [String: MailIndexValue] = [
            "id": MailIndexValue(kind: .integer(7)),
            "mailbox": MailIndexValue(kind: .integer(1)),
            "subject_text": MailIndexValue(kind: .text("Hi")),
            "sender_address": MailIndexValue(kind: .text("a@example.com")),
            "date_received": MailIndexValue(kind: .double(1768437600)),
            "flags": MailIndexValue(kind: .integer((1 << 10) | (1 << 4))),
            "flag_color": MailIndexValue(kind: .integer(4)),
            "conversation_id": MailIndexValue(kind: .integer(55)),
            "model_category": MailIndexValue(kind: .integer(0)),
            "model_subcategory": MailIndexValue(kind: .integer(1)),
            "unsubscribe_type": MailIndexValue(kind: .integer(5)),
        ]
        let row = MailIndexMessageRow(dict: dict, storeName: "V10")
        XCTAssertEqual(row.idText, "V10:1:7")
        XCTAssertEqual(row.flaggedValue, true)
        let minimal = row.value(forFields: .minimal).objectValue
        XCTAssertNil(minimal?["category"])
        XCTAssertEqual(minimal?["threadRef"], .string("conv:55"))
        let standard = row.value(forFields: .standard).objectValue
        XCTAssertEqual(standard?["flagColor"]?.objectValue?["name"], .string("green"))
        XCTAssertEqual(standard?["category"]?.objectValue?["type"], .string("primary"))
        let full = row.value(forFields: .full).objectValue
        XCTAssertEqual(full?["flags"]?.objectValue?["attachmentCount"], .int(1))
        XCTAssertEqual(full?["unsubscribe"]?.objectValue?["oneClick"], .bool(true))
        XCTAssertEqual(full?["primaryReason"], .string("category"))

        let orphan = MailIndexMessageRow(dict: ["id": MailIndexValue(kind: .integer(9))], storeName: "V10")
        XCTAssertEqual(orphan.idText, "rowid:9")
        XCTAssertNil(orphan.isRead)
    }

    func testStatusFeaturesFromSchema() {
        let schema = MailIndexSchema(tables: [
            "messages": ["flagged", "is_urgent", "conversation_id", "unsubscribe_type"],
            "message_global_data": ["model_category", "follow_up_start_date", "read_later_date"],
            "generated_summaries": ["summary"],
        ])
        let report = MailStatus.report(
            readable: true,
            indexPresent: true,
            storeName: "V10",
            mailboxCount: 2,
            indexFeatures: MailIndexFeatures.make(schema: schema)
        )
        let features = report.objectValue?["features"]?.objectValue
        XCTAssertEqual(features?["flagged"]?.objectValue?["available"], .bool(true))
        XCTAssertEqual(features?["categories"]?.objectValue?["available"], .bool(true))
        XCTAssertEqual(features?["followUp"]?.objectValue?["available"], .bool(true))
        XCTAssertEqual(features?["generatedSummaries"]?.objectValue?["available"], .bool(true))
        XCTAssertEqual(features?["subcategory"]?.objectValue?["available"], .bool(false))
        XCTAssertTrue(
            features?["subcategory"]?.objectValue?["reason"]?.stringValue?
                .contains("model_subcategory") ?? false
        )
        XCTAssertTrue(
            features?["remindMe"]?.objectValue?["reason"]?.stringValue?
                .contains("read_later_date") ?? false
        )
    }

    /// Frames a MIME message the way Mail writes .emlx files.
    private func framed(_ mime: String) -> Data {
        let payload = Data(mime.utf8)
        return Data("\(payload.count)\n".utf8) + payload
    }
}

/// Tests that run the Tier B tools against a synthetic full-schema Mail folder.
final class MailTierBTests: XCTestCase {
    private var fixture: MailTierBFixture!
    private var service: MailService!

    override func setUpWithError() throws {
        fixture = try MailTierBFixture()
        service = MailService(mailDirectoryURL: fixture.root)
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    func testFlaggedListColorAndThreadsPaging() async throws {
        let all = try await call("mail_messages_flagged")
        XCTAssertEqual(rowIDs(all), [2, 1, 5])
        XCTAssertEqual(all.objectValue?["count"], .int(3))
        let first = try XCTUnwrap(all.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(first["flagged"], .bool(true))
        XCTAssertEqual(first["flagColor"]?.objectValue?["name"], .string("blue"))
        XCTAssertEqual(first["conversationId"], .int(100))
        XCTAssertEqual(first["threadRef"], "conv:100")

        let red = try await call("mail_messages_flagged", ["color": "red"])
        XCTAssertEqual(rowIDs(red), [1])
        let byNumber = try await call("mail_messages_flagged", ["color": "7"])
        XCTAssertEqual(rowIDs(byNumber), [5])

        do {
            _ = try await call("mail_messages_flagged", ["color": "pink"])
            XCTFail("An unknown colour must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("unknown flag color"))
        }

        // Threads paging walks conversations, newest activity first.
        let page1 = try await call("mail_messages_flagged", ["threads": true, "limit": 1])
        let threads1 = try XCTUnwrap(page1.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(page1.objectValue?["count"], .int(2))
        XCTAssertEqual(threads1.first?.objectValue?["conversationId"], .int(100))
        XCTAssertEqual(threads1.first?.objectValue?["count"], .int(2))
        let page2 = try await call("mail_messages_flagged", ["threads": true, "limit": 1, "offset": 1])
        let threads2 = try XCTUnwrap(page2.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(threads2.first?.objectValue?["conversationId"], .int(300))
    }

    func testUrgentAndFollowUpLists() async throws {
        let urgent = try await call("mail_messages_urgent")
        // Message 3 is urgent but deleted, so it is not listed.
        XCTAssertEqual(rowIDs(urgent), [2])
        let row = try XCTUnwrap(urgent.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(row["timeSensitive"], .bool(true))
        XCTAssertEqual(row["primaryReason"], "category")
        XCTAssertEqual(row["category"]?.objectValue?["type"], .string("primary"))
        XCTAssertEqual(row["followUp"]?.objectValue?["start"], "2026-02-01T09:00:00Z")
        XCTAssertEqual(row["followUp"]?.objectValue?["end"], "2026-02-03T09:00:00Z")

        let followUp = try await call("mail_messages_follow_up")
        XCTAssertEqual(rowIDs(followUp), [2])
    }

    func testThreadByEveryReferenceForm() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: alice@example.com
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                Hello one
                --b--
                """
        )
        try fixture.writeMessage(
            rowID: 2,
            mime: """
                Message-ID: <message-2@example.com>
                From: bob@example.com
                Subject: Lunch plans
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                Hello two
                --b--
                """
        )

        for reference in ["conv:100", "V10:1:1", "1"] {
            let thread = try await call("mail_thread", ["id": .string(reference)])
            XCTAssertEqual(thread.objectValue?["conversationId"], .int(100), reference)
            XCTAssertEqual(thread.objectValue?["count"], .int(2), reference)
            XCTAssertEqual(thread.objectValue?["unreadCount"], .int(1), reference)
            XCTAssertEqual(thread.objectValue?["flaggedCount"], .int(2), reference)
            let messages = try XCTUnwrap(thread.objectValue?["messages"]?.arrayValue, reference)
            XCTAssertEqual(
                messages.compactMap { $0.objectValue?["@id"]?.stringValue },
                ["V10:1:2", "V10:1:1"],
                reference
            )
        }

        // The shared Message-ID header names two rows in two conversations;
        // the thread describes the first and reports the match count.
        let byMid = try await call("mail_thread", ["id": "mid:<message-2@example.com>"])
        XCTAssertEqual(byMid.objectValue?["matches"], .int(2))
        XCTAssertEqual(byMid.objectValue?["conversationId"], .int(100))

        let withBodies = try await call("mail_thread", ["id": "conv:100", "bodies": true])
        let messages = try XCTUnwrap(withBodies.objectValue?["messages"]?.arrayValue)
        XCTAssertEqual(messages.first?.objectValue?["body"], "Hello two")
        XCTAssertEqual(messages.last?.objectValue?["body"], "Hello one")
    }

    func testCategoriesCounts() async throws {
        let counts = try await call("mail_categories")
        XCTAssertEqual(counts.objectValue?["total"], .int(5))
        // Only message 1 is uncategorized; message 4 counts here through its INBOX label.
        XCTAssertEqual(counts.objectValue?["uncategorized"], .int(1))
        let categories = try XCTUnwrap(counts.objectValue?["categories"]?.arrayValue)
        XCTAssertEqual(
            categories.compactMap { $0.objectValue?["type"]?.stringValue },
            ["primary", "transactions", "updates"]
        )
        let updates = try XCTUnwrap(categories.last?.objectValue)
        XCTAssertEqual(updates["count"], .int(2))
        XCTAssertEqual(updates["highImpact"], .int(1))

        // Message 4 sits in Archive but is labelled INBOX, so the Archive scope finds it alone.
        let archive = try await call("mail_categories", ["mailbox": "Archive"])
        XCTAssertEqual(archive.objectValue?["total"], .int(1))
        XCTAssertEqual(archive.objectValue?["uncategorized"], .int(0))
    }

    func testSummariesDecodeAndList() async throws {
        let single = try await call("mail_summaries", ["id": "V10:1:6"])
        XCTAssertEqual(single.objectValue?["summary"]?.objectValue?["topLine"], .string("Top line"))
        XCTAssertEqual(single.objectValue?["summary"]?.objectValue?["synopsis"], .string("Synopsis text"))
        XCTAssertNil(single.objectValue?["unavailable"])

        let none = try await call("mail_summaries", ["id": "1"])
        XCTAssertEqual(none.objectValue?["summary"]?.objectValue?["topLine"], .null)

        let list = try await call("mail_summaries")
        XCTAssertEqual(rowIDs(list), [6])
        XCTAssertEqual(list.objectValue?["count"], .int(1))
        XCTAssertEqual(
            list.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue?["summary"]?.objectValue?["topLine"],
            .string("Top line")
        )
    }

    func testAttachmentFetchFromEmlxAndDisk() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: alice@example.com
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                Hello one
                --b
                Content-Type: text/csv
                Content-Disposition: attachment; filename="budget.csv"
                Content-Transfer-Encoding: base64

                aGVsbG8=
                --b--
                """
        )
        try fixture.writeMessage(
            rowID: 6,
            mime: """
                Message-ID: <message-6@example.com>
                From: bob@example.com
                Subject: Report attached
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                See attached.
                --b
                Content-Type: application/pdf
                Content-Disposition: attachment; filename=report.pdf
                X-Apple-Content-Length: 7

                --b--
                """
        )
        try fixture.writeAttachmentFile(rowID: 6, partID: "2", filename: "report.pdf", text: "PDFDATA")
        try fixture.writeAttachmentFile(rowID: 6, partID: "9", filename: "ghost.txt", text: "GHOST")

        let listed = try await call("mail_messages_attachments", ["id": "V10:1:6"])
        let entries = try XCTUnwrap(listed.objectValue?["attachment"]?.arrayValue)
        XCTAssertEqual(entries.compactMap { $0.objectValue?["partId"]?.stringValue }, ["2", "9"])
        XCTAssertEqual(entries.first?.objectValue?["downloaded"], .bool(true))
        XCTAssertEqual(entries.first?.objectValue?["stub"], .bool(true))
        XCTAssertEqual(entries.first?.objectValue?["isStoredSeparately"], .bool(true))
        XCTAssertEqual(entries.first?.objectValue?["size"], .int(7))

        let fromEmlx = try await call("mail_attachment_fetch", ["id": "V10:1:1", "part": "2"])
        XCTAssertEqual(fromEmlx.objectValue?["availability"], .string("available"))
        let attachment = try XCTUnwrap(fromEmlx.objectValue?["attachment"]?.objectValue)
        XCTAssertEqual(attachment["content"], .string("aGVsbG8="))
        XCTAssertEqual(
            attachment["sha256"],
            .string("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        )
        XCTAssertEqual(attachment["name"], .string("budget.csv"))

        let tooLarge = try await call("mail_attachment_fetch", ["id": "V10:1:1", "part": "2", "maxBytes": 4])
        XCTAssertEqual(tooLarge.objectValue?["availability"], .string("too_large"))
        XCTAssertEqual(tooLarge.objectValue?["attachment"]?.objectValue?["maxBytes"], .int(4))

        let fromDisk = try await call("mail_attachment_fetch", ["id": "6", "part": "2"])
        XCTAssertEqual(fromDisk.objectValue?["availability"], .string("available"))
        XCTAssertEqual(
            fromDisk.objectValue?["attachment"]?.objectValue?["content"],
            .string(Data("PDFDATA".utf8).base64EncodedString())
        )

        let dbOnly = try await call("mail_attachment_fetch", ["id": "gid:1006", "part": "9"])
        XCTAssertEqual(
            dbOnly.objectValue?["attachment"]?.objectValue?["content"],
            .string(Data("GHOST".utf8).base64EncodedString())
        )

        let missing = try await call("mail_attachment_fetch", ["id": "V10:1:6", "part": "77"])
        XCTAssertEqual(missing.objectValue?["availability"], .string("not_found"))
    }

    func testAttachmentNotDownloaded() async throws {
        try fixture.writeMessage(
            rowID: 2,
            mime: """
                Message-ID: <message-2@example.com>
                From: bob@example.com
                Subject: Lunch plans
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                Hello two
                --b
                Content-Type: application/pdf
                Content-Disposition: attachment; filename=big.pdf
                X-Apple-Content-Length: 99

                --b--
                """
        )
        let fetched = try await call("mail_attachment_fetch", ["id": "V10:1:2", "part": "2"])
        XCTAssertEqual(fetched.objectValue?["availability"], .string("not_downloaded"))
        XCTAssertEqual(fetched.objectValue?["attachment"]?.objectValue?["size"], .int(99))
        XCTAssertEqual(fetched.objectValue?["attachment"]?.objectValue?["downloaded"], .bool(false))
    }

    func testMidGidAndRowResolutionInReadTools() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: alice@example.com
                Subject: Quarterly budget

                Hello one
                """
        )
        try fixture.writeMessage(
            rowID: 2,
            mime: """
                Message-ID: <message-2@example.com>
                From: bob@example.com
                Subject: Lunch plans

                Hello two
                """
        )

        let byMid = try await call("mail_messages_read", ["id": "mid:<message-1@example.com>"])
        XCTAssertEqual(byMid.objectValue?["@id"], "V10:1:1")
        XCTAssertEqual(byMid.objectValue?["text"], "Hello one")

        let byGid = try await call("mail_messages_body", ["id": "gid:1002"])
        XCTAssertEqual(byGid.objectValue?["@id"], "V10:1:2")
        XCTAssertEqual(byGid.objectValue?["text"], "Hello two")

        let byRow = try await call("mail_messages_headers", ["id": "1"])
        XCTAssertEqual(byRow.objectValue?["@id"], "V10:1:1")

        // The shared header names messages 2 and 4; the lowest row is described.
        let shared = try await call("mail_messages_body", ["id": "mid:message-2@example.com"])
        XCTAssertEqual(shared.objectValue?["@id"], "V10:1:2")
        XCTAssertEqual(shared.objectValue?["matches"], .int(2))

        do {
            _ = try await call("mail_messages_read", ["id": "conv:100"])
            XCTFail("conv: must refuse outside mail_thread.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("conv:"))
        }
        do {
            _ = try await call("mail_messages_read", ["id": "gid:424242"])
            XCTFail("An unknown gid must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("not found"))
        }
    }

    func testStoreStatsAndMailboxStoredCounts() async throws {
        let stats = try await call("mail_store_stats")
        let counts = try XCTUnwrap(stats.objectValue?["counts"]?.objectValue)
        XCTAssertEqual(counts["total"], .int(6))
        XCTAssertEqual(counts["unread"], .int(3))
        XCTAssertEqual(counts["flagged"], .int(3))
        XCTAssertEqual(counts["deleted"], .int(1))
        let boxes = try XCTUnwrap(stats.objectValue?["mailboxes"]?.arrayValue)
        let inbox = try XCTUnwrap(boxes.first { $0.objectValue?["@id"] == .string("V10:1") }?.objectValue)
        XCTAssertEqual(inbox["unreadCount"], .int(3))
        XCTAssertEqual(inbox["deletedCount"], .int(1))

        let list = try await call("mail_mailboxes_list")
        let mailboxes = try XCTUnwrap(list.objectValue?["itemListElement"]?.arrayValue)
        let stored = try XCTUnwrap(
            mailboxes.first { $0.objectValue?["@id"] == .string("V10:1") }?.objectValue?["counts"]?.objectValue
        )
        // The stored Mail counts, deliberately different from the computed ones above.
        XCTAssertEqual(stored["total"], .int(5))
        XCTAssertEqual(stored["unread"], .int(2))
        XCTAssertEqual(stored["deleted"], .int(1))
        XCTAssertEqual(stored["unseen"], .int(2))
    }

    func testRemindMeReadLaterUnion() async throws {
        try fixture.writePlist(
            MailPlists.remindMeName,
            ["data": ["message-1@example.com": ["value": ["date": 1767225600]]]]
        )
        let result = try await call("mail_remind_me_list")
        XCTAssertEqual(result.objectValue?["count"], .int(2))
        XCTAssertEqual(result.objectValue?["join"]?.objectValue?["readLater"], .int(1))
        XCTAssertNil(result.objectValue?["unavailable"])
        let items = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(items[0].objectValue?["source"], "remindMe")
        XCTAssertEqual(items[1].objectValue?["source"], "read_later_date")
        XCTAssertEqual(items[1].objectValue?["id"], "V10:1:5")
        XCTAssertEqual(items[1].objectValue?["date"], "2026-02-10T09:00:00Z")
    }

    func testUnsubscribeTypeFromIndex() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: List Bot <bot@example.com>
                Subject: Quarterly budget
                List-Unsubscribe: <mailto:leave@example.com>, <https://example.com/unsub>
                List-Unsubscribe-Post: List-Unsubscribe=One-Click

                Body
                """
        )
        let result = try await call("mail_messages_unsubscribe_info", ["id": "mid:<message-1@example.com>"])
        let type = try XCTUnwrap(result.objectValue?["type"]?.objectValue)
        XCTAssertEqual(type["code"], .int(7))
        XCTAssertEqual(type["mailto"], .bool(true))
        XCTAssertEqual(type["http"], .bool(true))
        XCTAssertEqual(type["oneClick"], .bool(true))
        XCTAssertEqual(type["present"], .bool(true))
        XCTAssertNil(result.objectValue?["unavailable"])
    }

    func testSchemaRefusalsOnMinimalFixture() async throws {
        let minimal = try MailFixture()
        let minimalService = MailService(mailDirectoryURL: minimal.root)
        for (tool, needle) in [
            ("mail_messages_urgent", "is_urgent"),
            ("mail_categories", "model_category"),
            ("mail_messages_follow_up", "follow_up"),
        ] {
            do {
                _ = try await minimalService.call(tool: tool, with: [:])
                XCTFail("\(tool) must refuse on a schema without the column.")
            } catch {
                XCTAssertTrue(String(describing: error).contains(needle), "\(tool): \(error)")
            }
        }
        withExtendedLifetime(minimal) {}
    }

    private func call(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> Value {
        let result = try await service.call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }

    private func rowIDs(_ result: Value) -> [Int64] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue.flatMap(Envelope.Message.Identifier.init)?.rowID
        }
    }
}

/// A synthetic Mail folder whose index carries the Tier B columns.
///
/// Tables follow the engine schema: `properties` carries the store UUID,
/// `message_global_data` joins on `messages.global_message_id`, and the
/// mailbox counts columns hold Mail's own tallies. Six messages cover
/// flagged (with colours), urgent, deleted, categories, a follow-up
/// window, a read-later row, a generated summary, and a shared Message-ID
/// header. Message 4 sits in Archive but carries an INBOX label.
private final class MailTierBFixture {
    struct Failure: Error {
        let message: String
    }

    static let accountID = "1A2B3C4D-5E6F-4A7B-9C8D-0E1F2A3B4C5D"
    static let storeUUID = "9E8D7C6B-5A4B-4C3D-2E1F-0A9B8C7D6E5F"

    let root: URL
    private var writer: OpaquePointer?

    var version: URL { root.appendingPathComponent("V10") }
    var inbox: URL { version.appendingPathComponent("\(Self.accountID)/INBOX.mbox") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mailData = version.appendingPathComponent("MailData")
        try FileManager.default.createDirectory(
            at: mailData.appendingPathComponent("Signatures"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: inbox.appendingPathComponent("Data/Messages"),
            withIntermediateDirectories: true
        )
        let accounts = [Self.accountID: ["AccountURL": "imap://alice%40example.com@imap.example.com"]]
        try PropertyListSerialization.data(fromPropertyList: accounts, format: .xml, options: 0)
            .write(to: mailData.appendingPathComponent("Signatures/AccountsMap.plist"))

        guard sqlite3_open(mailData.appendingPathComponent("Envelope Index").path, &writer) == SQLITE_OK else {
            throw Failure(message: "The index could not be created.")
        }
        func epoch(_ iso: String) -> Int {
            Int(MailFixture.date(iso).timeIntervalSince1970)
        }
        try execute(
            """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE properties (key TEXT, value TEXT);
            INSERT INTO properties VALUES ('UUID', '\(Self.storeUUID)'), ('version', '4');
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT, total_count INTEGER, unread_count INTEGER, deleted_count INTEGER, unseen_count INTEGER);
            CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
            CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
            CREATE TABLE summaries (ROWID INTEGER PRIMARY KEY, summary TEXT);
            CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
            CREATE TABLE generated_summaries (ROWID INTEGER PRIMARY KEY, summary BLOB);
            CREATE TABLE attachments (ROWID INTEGER PRIMARY KEY, attachment_id TEXT, name TEXT, message INTEGER);
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, mailbox INTEGER, subject INTEGER, sender INTEGER, \
            date_received INTEGER, date_sent INTEGER, display_date INTEGER, read INTEGER, flagged INTEGER, flag_color INTEGER, \
            flags INTEGER, is_urgent INTEGER, deleted INTEGER, conversation_id INTEGER, global_message_id INTEGER, \
            message_id TEXT, unsubscribe_type INTEGER, size INTEGER, type INTEGER, summary INTEGER);
            CREATE TABLE message_global_data (ROWID INTEGER PRIMARY KEY, message_id_header TEXT, model_category INTEGER, \
            model_subcategory INTEGER, category_is_temporary INTEGER, category_model_version INTEGER, model_high_impact INTEGER, \
            generated_summary INTEGER, follow_up_start_date INTEGER, follow_up_end_date INTEGER, read_later_date INTEGER, send_later_date INTEGER);
            INSERT INTO mailboxes VALUES (1, 'imap://\(Self.accountID)/INBOX', 5, 2, 1, 2), (2, 'imap://\(Self.accountID)/Archive', 1, 0, 0, 0);
            INSERT INTO summaries VALUES (501, 'Preview one');
            INSERT INTO labels VALUES (4, 1);
            INSERT INTO attachments VALUES (1, '2', 'report.pdf', 6), (2, '9', 'ghost.txt', 6);
            INSERT INTO subjects VALUES (1, 'Quarterly budget'), (2, 'Lunch plans'), (3, 'Deleted urgent'), \
            (4, 'Old receipt'), (5, 'Follow up later'), (6, 'Report attached');
            INSERT INTO addresses VALUES (1, 'alice@example.com', 'Alice A'), (2, 'bob@example.com', NULL), \
            (3, 'carol@example.com', NULL), (4, 'dave@example.com', NULL), (5, 'alice@example.com', 'Alice A'), (6, 'bob@example.com', NULL);
            INSERT INTO messages (ROWID, mailbox, subject, sender, date_received, date_sent, display_date, read, flagged, \
            flag_color, flags, is_urgent, deleted, conversation_id, global_message_id, message_id, unsubscribe_type, size, type, summary) VALUES \
            (1, 1, 1, 1, \(epoch("2026-01-15T09:00:00Z")), \(epoch("2026-01-15T08:00:00Z")), \(epoch("2026-01-15T09:00:00Z")), 0, 1, 1, 1040, 0, 0, 100, 1001, 'message-1@example.com', 7, 1234, 0, 501), \
            (2, 1, 2, 2, \(epoch("2026-01-15T12:00:00Z")), \(epoch("2026-01-15T11:00:00Z")), \(epoch("2026-01-15T12:00:00Z")), 1, 1, 5, 17, 1, 0, 100, 1002, 'message-2@example.com', 3, 2222, 0, NULL), \
            (3, 1, 3, 3, \(epoch("2026-01-16T09:00:00Z")), NULL, NULL, 0, 0, 0, 0, 1, 1, 200, 1003, 'message-3@example.com', NULL, 3333, 0, NULL), \
            (4, 2, 4, 4, \(epoch("2025-12-01T00:00:00Z")), NULL, NULL, 1, 0, 0, 0, 0, 0, 200, 1004, 'message-4@example.com', NULL, 4444, 0, NULL), \
            (5, 1, 5, 5, \(epoch("2026-01-14T09:00:00Z")), NULL, NULL, 0, 1, 7, 16, 0, 0, 300, 1005, 'message-5@example.com', NULL, 5555, 0, NULL), \
            (6, 1, 6, 6, \(epoch("2026-01-17T09:00:00Z")), NULL, NULL, 0, 0, 0, 0, 0, 0, 300, 1006, 'message-6@example.com', NULL, 999, 0, NULL);
            INSERT INTO message_global_data VALUES \
            (1001, '<message-1@example.com>', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL), \
            (1002, '<message-2@example.com>', 0, 1, 0, 3, 0, NULL, \(epoch("2026-02-01T09:00:00Z")), \(epoch("2026-02-03T09:00:00Z")), NULL, NULL), \
            (1003, '<message-3@example.com>', 3, 2, 1, 3, 0, NULL, NULL, NULL, NULL, NULL), \
            (1004, '<message-2@example.com>', 2, 6, 0, 3, 0, NULL, NULL, NULL, NULL, NULL), \
            (1005, '<message-5@example.com>', 1, 4, 0, 3, 0, NULL, NULL, NULL, \(epoch("2026-02-10T09:00:00Z")), NULL), \
            (1006, '<message-6@example.com>', 2, 5, 0, 3, 1, 42, NULL, NULL, NULL, NULL);
            """
        )
        let blob = try NSKeyedArchiver.archivedData(
            withRootObject: NSDictionary(dictionary: [
                "generatedSummary.topLine": "Top line",
                "generatedSummary.synopsis": "Synopsis text",
            ]),
            requiringSecureCoding: false
        )
        try insertSummaryBlob(id: 42, data: blob)
    }

    deinit {
        sqlite3_close(writer)
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes the `.emlx` file of an inbox message: a byte count, the MIME message, and a trailer plist.
    func writeMessage(rowID: Int64, mime: String) throws {
        let payload = Data(mime.utf8)
        let data = Data("\(payload.count)\n".utf8) + payload + Data("\n<plist version=\"1.0\"><dict/></plist>\n".utf8)
        try data.write(to: inbox.appendingPathComponent("Data/Messages/\(rowID).emlx"))
    }

    /// Writes a separately stored attachment file beside its message.
    func writeAttachmentFile(rowID: Int64, partID: String, filename: String, text: String) throws {
        let folder = inbox.appendingPathComponent("\(Self.storeUUID)/Data/Attachments/\(rowID)/\(partID)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appendingPathComponent(filename))
    }

    /// Writes a MailData property list, as the Tier C fixture does.
    func writePlist(_ name: String, _ object: Any) throws {
        let url = version.appendingPathComponent("MailData/\(name)")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0).write(to: url)
    }

    private func insertSummaryBlob(id: Int64, data: Data) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard
            sqlite3_prepare_v2(writer, "INSERT INTO generated_summaries VALUES (?, ?)", -1, &statement, nil)
                == SQLITE_OK
        else {
            throw Failure(message: "The summary blob could not be prepared.")
        }
        sqlite3_bind_int64(statement, 1, id)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = data.withUnsafeBytes { buffer in
            sqlite3_bind_blob(statement, 2, buffer.baseAddress, Int32(data.count), transient)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }
}

// MARK: - mail_run reads (Tier E, engines#10)

/// Extra index tables and rows the Tier B fixture does not carry, added
/// through a second connection to the same synthetic index.
extension MailTierBFixture {
    /// Runs SQL against the fixture index on its own connection.
    func executeOnIndex(_ sql: String) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(version.appendingPathComponent("MailData/Envelope Index").path, &connection) == SQLITE_OK
        else {
            throw Failure(message: "The fixture index could not be reopened.")
        }
        defer { sqlite3_close(connection) }
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(connection)))
        }
    }

    /// The businesses and senders tables (the Tier B fixture carries neither).
    func createBusinessesAndSendersTables() throws {
        try executeOnIndex(
            """
            CREATE TABLE businesses (address_comment TEXT, domain TEXT, localized_brand_name TEXT, name TEXT);
            INSERT INTO businesses VALUES ('Acme HQ', 'acme.test', 'Acme', 'Acme Corp'), \
            ('Globex', 'globex.test', 'Globex', 'Globex Inc'), ('Initech', 'initech.test', 'Initech', 'Initech LLC');
            CREATE TABLE senders (bucket INTEGER, user_initiated INTEGER, contact_identifier TEXT);
            INSERT INTO senders VALUES (1, 1, 'contact-one'), (2, 0, 'contact-two');
            CREATE TABLE sender_addresses (sender INTEGER, address INTEGER);
            INSERT INTO sender_addresses VALUES (1, 1);
            """
        )
    }

    /// The events table, with one extracted invitation for message 1.
    func createEventsTable(populated: Bool = true) throws {
        var sql =
            "CREATE TABLE events (message_id INTEGER, start_date INTEGER, end_date INTEGER, location TEXT, is_all_day INTEGER, ical_uid TEXT, is_response_requested INTEGER);"
        if populated {
            let start = Int(MailFixture.date("2026-03-01T10:00:00Z").timeIntervalSince1970)
            let end = Int(MailFixture.date("2026-03-01T11:00:00Z").timeIntervalSince1970)
            sql += " INSERT INTO events VALUES (1, \(start), \(end), 'Corner office', 0, 'evt-1', 1);"
        }
        try executeOnIndex(sql)
    }

    /// Schedules one message with Send Later by its global row.
    func setSendLaterDate(globalRowID: Int64, date: Date) throws {
        try executeOnIndex(
            "UPDATE message_global_data SET send_later_date = \(Int(date.timeIntervalSince1970)) WHERE ROWID = \(globalRowID);"
        )
    }
}

/// The native reads behind the mail_run audit (engines#10 Tier E): the
/// run-only commands businesses, senders, events, flags, vips,
/// high-impact, send-later and schema, plus one mailbox's messages.
final class MailRunReadsTests: XCTestCase {
    private var fixture: MailTierBFixture!
    private var service: MailService!

    override func setUpWithError() throws {
        fixture = try MailTierBFixture()
        service = MailService(mailDirectoryURL: fixture.root)
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    func testHighImpactList() async throws {
        let result = try await call("mail_messages_high_impact")
        XCTAssertEqual(rowIDs(result), [6])
        XCTAssertEqual(result.objectValue?["count"], .int(1))
        let row = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(row["highImpact"], .bool(true))
    }

    func testSchemaRefusalsOnMinimalFixture() async throws {
        let minimal = try MailFixture()
        let minimalService = MailService(mailDirectoryURL: minimal.root)
        for (tool, needle) in [
            ("mail_messages_high_impact", "model_high_impact"),
            ("mail_messages_send_later", "send_later_date"),
        ] {
            do {
                _ = try await minimalService.call(tool: tool, with: [:])
                XCTFail("\(tool) must refuse on a schema without the column.")
            } catch {
                XCTAssertTrue(String(describing: error).contains(needle), "\(tool): \(error)")
            }
        }
        withExtendedLifetime(minimal) {}
    }

    func testSendLaterListByDateAndScope() async throws {
        let scheduled = MailFixture.date("2026-02-05T09:00:00Z")
        try fixture.setSendLaterDate(globalRowID: 1005, date: scheduled)

        let result = try await call("mail_messages_send_later")
        XCTAssertEqual(rowIDs(result), [5])
        // The engine's send-later list reports the message row itself; the
        // scheduled date is not one of its row fields, so it is not added here.
        let row = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(row["subject"], "Follow up later")

        // The scheduled message is in INBOX, so the Archive scope keeps none.
        let scoped = try await call("mail_messages_send_later", ["mailbox": "Archive"])
        XCTAssertEqual(scoped.objectValue?["count"], .int(0))
    }

    func testSendLaterClauseShapes() throws {
        let schema = MailIndexSchema(tables: [
            "messages": ["global_message_id", "mailbox"],
            "message_global_data": ["send_later_date"],
            "mailboxes": ["url"],
        ])
        let byMailbox = try MailIndexQuery.sendLaterClause(schema: schema, sendLaterMailboxIDs: [7, 9])
        XCTAssertTrue(byMailbox.sql.contains("mgd.send_later_date IS NOT NULL"))
        XCTAssertTrue(byMailbox.sql.contains("m.mailbox IN (?, ?)"))
        XCTAssertEqual(byMailbox.bindings, [.integer(7), .integer(9)])

        let byURL = try MailIndexQuery.sendLaterClause(schema: schema, sendLaterMailboxIDs: [])
        XCTAssertTrue(byURL.sql.contains("b.url LIKE '%SendLater%'"))
        XCTAssertEqual(byURL.bindings, [])

        let bare = MailIndexSchema(tables: ["messages": ["global_message_id"]])
        XCTAssertThrowsError(try MailIndexQuery.sendLaterClause(schema: bare, sendLaterMailboxIDs: [])) { error in
            XCTAssertTrue(String(describing: error).contains("send_later_date"))
        }
    }

    func testEventsTableAndCalendarPart() async throws {
        try fixture.createEventsTable()
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: alice@example.com
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                See the attached invitation.
                --b
                Content-Type: text/calendar; charset=utf-8

                BEGIN:VCALENDAR
                BEGIN:VEVENT
                UID:ics-9
                SUMMARY:Planning ses
                 sion
                DTSTART:20260302T090000Z
                DTEND:20260302T100000Z
                LOCATION:Room 2
                END:VEVENT
                END:VCALENDAR
                --b--
                """
        )

        let result = try await call("mail_messages_events", ["id": "V10:1:1"])
        let events = try XCTUnwrap(result.objectValue?["events"]?.arrayValue)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].objectValue?["source"], "table")
        XCTAssertEqual(events[0].objectValue?["uid"], "evt-1")
        XCTAssertEqual(events[0].objectValue?["location"], "Corner office")
        XCTAssertEqual(events[0].objectValue?["start"], "2026-03-01T10:00:00Z")
        XCTAssertEqual(events[0].objectValue?["responseRequested"], .bool(true))
        XCTAssertEqual(events[1].objectValue?["source"], "text/calendar")
        XCTAssertEqual(events[1].objectValue?["uid"], "ics-9")
        XCTAssertEqual(events[1].objectValue?["summary"], "Planning session")
        XCTAssertEqual(events[1].objectValue?["location"], "Room 2")
        XCTAssertEqual(events[1].objectValue?["start"], "20260302T090000Z")

        // A message with no file and no events is partial, never an ok empty list.
        let missing = try await call("mail_messages_events", ["id": "V10:1:2"])
        XCTAssertEqual(missing.objectValue?["events"], .array([]))
        XCTAssertEqual(missing.objectValue?["status"], "partial")
        XCTAssertEqual(missing.objectValue?["bodyAvailability"], "not_downloaded")
    }

    func testCalendarVEventParametersAndMissingFields() {
        let events = MailCalendar.events(
            inICS: """
                BEGIN:VCALENDAR
                BEGIN:VEVENT
                UID:plain-1
                DTSTART;TZID=Europe/Rome:20260302T090000
                END:VEVENT
                END:VCALENDAR
                """
        )
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.objectValue?["uid"], "plain-1")
        XCTAssertEqual(events.first?.objectValue?["start"], "20260302T090000")
        XCTAssertEqual(events.first?.objectValue?["summary"], .null)
        XCTAssertEqual(events.first?.objectValue?["description"], .null)
        XCTAssertTrue(MailCalendar.events(inICS: "BEGIN:VCALENDAR\nEND:VCALENDAR").isEmpty)
    }

    func testBusinessesListAndSearch() async throws {
        // Like the engine, a store whose index has no businesses table refuses
        // the read by naming the table instead of inventing an empty list.
        do {
            _ = try await call("mail_businesses_list")
            XCTFail("A store without a businesses table must refuse.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("businesses table"), "\(error)")
        }

        try fixture.createBusinessesAndSendersTables()

        let all = try await call("mail_businesses_list")
        XCTAssertEqual(all.objectValue?["count"], .int(3))
        let items = try XCTUnwrap(all.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(items.compactMap { $0.objectValue?["id"]?.intValue }, [1, 2, 3])
        XCTAssertEqual(items.first?.objectValue?["name"], "Acme Corp")
        XCTAssertEqual(items.first?.objectValue?["domain"], "acme.test")

        let searched = try await call("mail_businesses_list", ["search": "globex"])
        XCTAssertEqual(searched.objectValue?["count"], .int(1))
        XCTAssertEqual(searched.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue?["name"], "Globex Inc")

        let page = try await call("mail_businesses_list", ["limit": 2, "offset": 2])
        XCTAssertEqual(
            page.objectValue?["itemListElement"]?.arrayValue?.compactMap { $0.objectValue?["id"]?.intValue },
            [3]
        )

        do {
            _ = try await call("mail_businesses_list", ["limit": 0])
            XCTFail("A limit of 0 must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("limit must be"))
        }
    }

    func testSendersListAndJoinSearch() async throws {
        try fixture.createBusinessesAndSendersTables()

        let all = try await call("mail_senders_list")
        XCTAssertEqual(all.objectValue?["count"], .int(2))
        let items = try XCTUnwrap(all.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(items.compactMap { $0.objectValue?["id"]?.intValue }, [1, 2])
        XCTAssertEqual(items.first?.objectValue?["bucket"], .int(1))
        XCTAssertEqual(items.first?.objectValue?["userInitiated"], .int(1))
        XCTAssertEqual(items.last?.objectValue?["userInitiated"], .int(0))

        // Alice matches only through the sender_addresses join (address row 1).
        let byAddress = try await call("mail_senders_list", ["search": "alice@example.com"])
        XCTAssertEqual(byAddress.objectValue?["count"], .int(1))
        XCTAssertEqual(byAddress.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue?["id"], .int(1))

        let byContact = try await call("mail_senders_list", ["search": "contact-two"])
        XCTAssertEqual(byContact.objectValue?["count"], .int(1))
        XCTAssertEqual(byContact.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue?["id"], .int(2))
    }

    func testStoreSchemaCensus() async throws {
        let result = try await call("mail_index_schema")
        XCTAssertEqual(result.objectValue?["status"], "ok")
        let store = try XCTUnwrap(result.objectValue?["store"]?.objectValue)
        XCTAssertEqual(store["version"], .string("V10"))
        XCTAssertEqual(store["schema"], .string("4"))
        XCTAssertEqual(store["uuid"], .string(MailTierBFixture.storeUUID))
        XCTAssertEqual(store["writeGeneration"], .null)

        let properties = try XCTUnwrap(result.objectValue?["properties"]?.objectValue)
        XCTAssertEqual(properties["UUID"], .string(MailTierBFixture.storeUUID))

        let tables = try XCTUnwrap(result.objectValue?["tables"]?.objectValue)
        XCTAssertEqual(tables["messages"]?.objectValue?["count"], .int(6))
        XCTAssertTrue(
            tables["message_global_data"]?.objectValue?["columns"]?.arrayValue?
                .contains(.string("model_high_impact")) ?? false
        )
        XCTAssertNil(tables["businesses"])

        let optional = try XCTUnwrap(result.objectValue?["optionalColumns"]?.objectValue)
        XCTAssertEqual(optional["messages.is_urgent"], .bool(true))
        XCTAssertEqual(optional["message_global_data.send_later_date"], .bool(true))
        XCTAssertEqual(optional["events.message_id"], .bool(false))

        let features = try XCTUnwrap(result.objectValue?["features"]?.objectValue)
        XCTAssertEqual(features["highImpact"], .bool(true))
        XCTAssertEqual(features["events"], .bool(false))
        XCTAssertEqual(features["bodyIndex"], .bool(false))
        XCTAssertEqual(features["biome"], "absent")
        XCTAssertEqual(result.objectValue?["warnings"], .array([]))

        // An empty events table reports present-but-empty, as the engine does.
        try fixture.createEventsTable(populated: false)
        let withEvents = try await call("mail_index_schema")
        XCTAssertEqual(withEvents.objectValue?["features"]?.objectValue?["events"], "table_present_empty")
        XCTAssertEqual(withEvents.objectValue?["tables"]?.objectValue?["events"]?.objectValue?["count"], .int(0))
    }

    func testVipsAndFlagsLists() async throws {
        try fixture.writePlist(
            MailPlists.vipsName,
            [
                "data": [
                    "alice@example.com": ["value": ["name": "Alice A"]],
                    "bob@example.com": [
                        "value": ["email": "bob@example.com", "name": "Bob B", "tier": NSNumber(value: 2)]
                    ],
                ]
            ]
        )
        try fixture.writePlist(
            MailPlists.vipMailboxesName,
            ["data": ["vip-box": ["value": ["MailboxUnreadCount": NSNumber(value: 3)]]]]
        )

        let vips = try await call("mail_vips_list")
        XCTAssertEqual(vips.objectValue?["count"], .int(2))
        let entries = try XCTUnwrap(vips.objectValue?["vips"]?.arrayValue)
        let alice = try XCTUnwrap(
            entries.first { $0.objectValue?["email"] == .string("alice@example.com") }?.objectValue
        )
        XCTAssertEqual(alice["name"], "Alice A")
        let bob = try XCTUnwrap(entries.first { $0.objectValue?["email"] == .string("bob@example.com") }?.objectValue)
        XCTAssertEqual(bob["raw"]?.objectValue?["tier"], .int(2))
        let boxes = try XCTUnwrap(vips.objectValue?["vipMailboxes"]?.arrayValue)
        XCTAssertEqual(boxes.first?.objectValue?["mailbox"], "vip-box")
        XCTAssertEqual(boxes.first?.objectValue?["unreadCount"], .int(3))

        try fixture.writePlist(
            MailPlists.flagMailboxesName,
            [
                "data": [
                    "flag-2": ["value": ["MailboxUnreadCount": NSNumber(value: 5)]],
                    "flag-1": ["value": ["MailboxUnreadCount": NSNumber(value: 2)]],
                ]
            ]
        )
        let flags = try await call("mail_flags_list")
        let flagItems = try XCTUnwrap(flags.objectValue?["flags"]?.arrayValue)
        XCTAssertEqual(flagItems.compactMap { $0.objectValue?["id"]?.intValue }, [1, 2])
        XCTAssertEqual(flagItems.map { $0.objectValue?["unreadCount"] }, [.int(2), .int(5)])
        XCTAssertEqual(flagItems.first?.objectValue?["key"], "flag-1")
    }

    func testPlistDecodersForVipsAndFlags() {
        let listed = MailPlists.vips(
            in: [
                ["email": "a@x.test", "name": "A"],
                "b@x.test",
            ] as [Any]
        )
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed.first?.objectValue?["email"], "a@x.test")
        XCTAssertEqual(listed.last?.objectValue?["email"], "b@x.test")

        let boxes = MailPlists.vipMailboxes(in: ["box": NSNumber(value: 4)])
        XCTAssertEqual(boxes.first?.objectValue?["unreadCount"], .int(4))

        let flags = MailPlists.flagMailboxes(in: [
            "mailboxes": [
                "flag-2": ["MailboxUnreadCount": NSNumber(value: 5)],
                "other": NSNumber(value: 1),
            ]
        ])
        XCTAssertEqual(flags.map { $0.objectValue?["id"] }, [.int(2), .null])

        let named = MailPlists.applyFlagNames(
            flags: flags,
            prefs: ["FlagNames": ["2": "Blue", "other": "Custom"]]
        )
        XCTAssertEqual(named.first?.objectValue?["name"], "Blue")
        XCTAssertEqual(named.first?.objectValue?["nameSource"], "prefs")
        XCTAssertEqual(named.last?.objectValue?["name"], "Custom")
        XCTAssertEqual(
            MailPlists.applyFlagNames(flags: flags, prefs: nil),
            flags
        )
    }

    func testInMailboxList() async throws {
        let inbox = try await call("mail_messages_in_mailbox", ["mailbox": "INBOX"])
        // Newest first; the deleted message 3 is not listed. Message 4 sits
        // in Archive but carries an INBOX label, so the mailbox scope keeps
        // it, as the engine's label membership does.
        XCTAssertEqual(rowIDs(inbox), [6, 2, 1, 5, 4])

        let threads = try await call(
            "mail_messages_in_mailbox",
            ["mailbox": "INBOX", "threads": true, "limit": 1]
        )
        XCTAssertEqual(threads.objectValue?["count"], .int(3))
        let firstThread = try XCTUnwrap(threads.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(firstThread["conversationId"], .int(300))

        do {
            _ = try await call("mail_messages_in_mailbox", [:])
            XCTFail("A missing mailbox must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("mailbox is required"))
        }
        do {
            _ = try await call("mail_messages_in_mailbox", ["mailbox": "No Such Mailbox"])
            XCTFail("An unknown mailbox must fail.")
        } catch {
            XCTAssertFalse(String(describing: error).isEmpty)
        }
    }

    private func call(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> Value {
        let result = try await service.call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }

    private func rowIDs(_ result: Value) -> [Int64] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue.flatMap(Envelope.Message.Identifier.init)?.rowID
        }
    }
}

// MARK: - Tier E: folder grant, rule writes, status permissions (engines#10)

/// The read-write Mail folder grant and what it unlocks, over temporary
/// folders and throwaway defaults suites only — no real Mail data is touched.
/// The seam mirrors the Notes Downloads grant tests: a grant injected with
/// its own defaults and expected folder.
final class MailTierEGrantTests: XCTestCase {
    private func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MailTierEGrant-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func grant(at folder: URL) throws -> MailDirectoryGrant {
        let suite = "imcp-mail-grant-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        return MailDirectoryGrant(defaults: defaults, expectedFolder: folder)
    }

    private func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    func testGrantLevelsResolutionAndRegrant() throws {
        let folder = try tempFolder()
        let grant = try self.grant(at: folder)

        XCTAssertFalse(grant.hasGrant)
        XCTAssertNil(grant.accessLevel)
        XCTAssertThrowsError(try grant.resolvedURL()) {
            XCTAssertEqual($0 as? MailDirectoryGrant.Failure, .notGranted)
        }
        XCTAssertThrowsError(try grant.withAccess { _ in () }) {
            XCTAssertEqual($0 as? MailDirectoryGrant.Failure, .notGranted)
        }

        // A fresh grant is read-write; it resolves and opens its scope.
        try grant.storeGrant(for: folder, accessLevel: .readWrite)
        XCTAssertTrue(grant.hasGrant)
        XCTAssertEqual(grant.accessLevel, .readWrite)
        XCTAssertTrue(grant.ruleWritesAllowed)
        let (resolved, _) = try grant.resolvedURL()
        XCTAssertEqual(canonicalPath(resolved), canonicalPath(folder))
        XCTAssertEqual(canonicalPath(try grant.withAccess { $0 }), canonicalPath(folder))

        // Re-granting read-only records the lower level and blocks rule writes.
        try grant.storeGrant(for: folder, accessLevel: .readOnly)
        XCTAssertEqual(grant.accessLevel, .readOnly)
        XCTAssertFalse(grant.ruleWritesAllowed)
        XCTAssertEqual(canonicalPath(try grant.resolvedURL().url), canonicalPath(folder))

        grant.removeGrant()
        XCTAssertFalse(grant.hasGrant)
        XCTAssertNil(grant.accessLevel)
    }

    func testLegacyReadOnlyBookmarkWithoutCompanionKey() throws {
        let folder = try tempFolder()
        let suite = "imcp-mail-grant-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        // The pre-read-write grant: read-only bookmark data, no companion key.
        let data = try folder.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(data, forKey: MailDirectoryGrant.defaultsKey)
        let grant = MailDirectoryGrant(defaults: defaults, expectedFolder: folder)

        // Reads keep working; only rule writes see the read-only level.
        XCTAssertEqual(grant.accessLevel, .readOnly)
        XCTAssertFalse(grant.ruleWritesAllowed)
        XCTAssertEqual(canonicalPath(try grant.resolvedURL().url), canonicalPath(folder))

        // Renewal preserves the legacy level instead of upgrading silently.
        let (url, _) = try grant.resolvedURL()
        grant.renewIfStale(url, isStale: true)
        XCTAssertEqual(grant.accessLevel, .readOnly)
        XCTAssertEqual(canonicalPath(try grant.resolvedURL().url), canonicalPath(folder))
    }

    func testGrantRefusesWrongFolderAndRenewalPreservesReadWrite() throws {
        let folder = try tempFolder()
        let elsewhere = try tempFolder()
        let grant = try self.grant(at: folder)

        XCTAssertThrowsError(try grant.storeGrant(for: elsewhere, accessLevel: .readWrite)) {
            XCTAssertEqual($0 as? MailDirectoryGrant.Failure, .wrongFolder)
        }
        XCTAssertFalse(grant.hasGrant)

        try grant.storeGrant(for: folder, accessLevel: .readWrite)
        let (url, _) = try grant.resolvedURL()
        grant.renewIfStale(url, isStale: true)
        XCTAssertEqual(grant.accessLevel, .readWrite)
        XCTAssertTrue(grant.ruleWritesAllowed)
        XCTAssertEqual(canonicalPath(try grant.resolvedURL().url), canonicalPath(folder))
    }

    // MARK: rule writes through the grant seam

    /// A synthetic Mail folder: `<root>/V10/MailData` with rules and an
    /// active-state plist holding rule r1 off, with a sibling key to preserve.
    private func ruleFolder(rules: [[String: Any]]) throws -> URL {
        let root = try tempFolder()
        let mailData = root.appendingPathComponent("V10/MailData")
        try FileManager.default.createDirectory(at: mailData, withIntermediateDirectories: true)
        func write(_ name: String, _ object: Any) throws {
            try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
                .write(to: mailData.appendingPathComponent(name))
        }
        try write(MailPlists.syncedRulesName, rules)
        try write(MailPlists.unsyncedRulesName, [] as [Any])
        try write(MailPlists.rulesActiveStateName, ["data": ["r1": ["value": false, "other": 7] as [String: Any]]])
        return root
    }

    private func activeValue(in root: URL) throws -> NSNumber? {
        let url = root.appendingPathComponent("V10/MailData").appendingPathComponent(MailPlists.rulesActiveStateName)
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        let entry = (plist?["data"] as? [String: Any])?["r1"] as? [String: Any]
        return entry?["value"] as? NSNumber
    }

    func testRuleWriteRefusesReadOnlyGrantAndWritesWithReadWriteGrant() throws {
        let root = try ruleFolder(rules: [
            ["RuleName": "Receipts", "RuleId": "r1", "Enabled": false] as [String: Any]
        ])
        let grant = try self.grant(at: root)
        try grant.storeGrant(for: root, accessLevel: .readOnly)
        let service = MailService(mailDirectoryURL: root, directoryGrant: grant)

        XCTAssertThrowsError(try service.setRuleEnabled(name: "Receipts", enabled: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("rule_not_writable"))
            XCTAssertTrue(error.localizedDescription.contains("read-only"))
            XCTAssertTrue(error.localizedDescription.contains("Settings"))
            XCTAssertTrue(error.localizedDescription.contains("read-write"))
        }
        XCTAssertEqual(try activeValue(in: root)?.boolValue, false)

        // The same service, re-granted read-write in Settings, writes and verifies.
        try grant.storeGrant(for: root, accessLevel: .readWrite)
        let result = try service.setRuleEnabled(name: "Receipts", enabled: true)
        XCTAssertEqual(result.objectValue?["status"], .string("ok"))
        XCTAssertEqual(result.objectValue?["enabled"], .bool(true))
        XCTAssertEqual(result.objectValue?["verified"], .bool(true))
        XCTAssertEqual(try activeValue(in: root)?.boolValue, true)
        // The entry's sibling key survived the atomic replace.
        let activeURL = root.appendingPathComponent("V10/MailData")
            .appendingPathComponent(MailPlists.rulesActiveStateName)
        let plist =
            try PropertyListSerialization.propertyList(from: Data(contentsOf: activeURL), options: [], format: nil)
            as? [String: Any]
        let entry = (plist?["data"] as? [String: Any])?["r1"] as? [String: Any]
        XCTAssertEqual((entry?["other"] as? NSNumber)?.intValue, 7)
    }

    func testRuleWriteRefusesMissingAndDuplicateNames() throws {
        let root = try ruleFolder(rules: [
            ["RuleName": "Receipts", "RuleId": "r1", "Enabled": false] as [String: Any],
            ["RuleName": "Receipts", "RuleId": "r2", "Enabled": false] as [String: Any],
        ])
        let grant = try self.grant(at: root)
        try grant.storeGrant(for: root, accessLevel: .readWrite)
        let service = MailService(mailDirectoryURL: root, directoryGrant: grant)

        XCTAssertThrowsError(try service.setRuleEnabled(name: "Receipts", enabled: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("rule_ambiguous"))
        }
        XCTAssertThrowsError(try service.setRuleEnabled(name: "Missing", enabled: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("rule_not_found"))
        }
        XCTAssertEqual(try activeValue(in: root)?.boolValue, false)
    }

    func testRuleToggleDefaultRefusalNamesRegrant() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MailTierEGrant-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("RulesActiveState.plist")
        let stored: [String: Any] = ["data": ["rule-1": ["value": true] as [String: Any]]]
        try PropertyListSerialization.data(fromPropertyList: stored, format: .xml, options: 0).write(to: url)

        XCTAssertThrowsError(
            try MailRuleToggle.apply(
                activePlist: stored,
                activeURL: url,
                ruleID: "rule-1",
                enabled: false,
                isWritable: false
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("read-only"))
            XCTAssertTrue(error.localizedDescription.contains("Settings"))
            XCTAssertTrue(error.localizedDescription.contains("read-write"))
        }
    }

    // MARK: status shaping

    func testMailStatusPermissionsAccessLevelAndIndexVerdict() {
        let report = MailStatus.report(
            readable: true,
            indexPresent: true,
            storeName: "V10",
            mailboxCount: 3,
            permissions: MailPermissions(fullDiskAccess: "authorized", automation: "denied"),
            accessLevel: "read-write"
        )
        XCTAssertEqual(report.objectValue?["accessLevel"], .string("read-write"))
        let permissions = report.objectValue?["permissions"]?.objectValue
        XCTAssertEqual(permissions?["fullDiskAccess"], .string("authorized"))
        XCTAssertEqual(permissions?["automation"], .string("denied"))
        let features = report.objectValue?["features"]?.objectValue
        XCTAssertEqual(features?["ruleToggle"]?.objectValue?["available"], .bool(true))
        let bodyIndexReason = features?["bodyIndex"]?.objectValue?["reason"]?.stringValue ?? ""
        XCTAssertTrue(bodyIndexReason.contains("on demand"))
        XCTAssertTrue(bodyIndexReason.contains("index build/update/drop"))
        let checks = report.objectValue?["checks"]?.arrayValue ?? []
        let automation = checks.first { $0.objectValue?["name"] == .string("Automation (Mail)") }
        XCTAssertEqual(automation?.objectValue?["status"], .string("failed"))
        XCTAssertTrue(automation?.objectValue?["fix"]?.stringValue?.contains("Automation") ?? false)

        // Defaults: nothing checked, grant read-only — rule writes say why not.
        let bare = MailStatus.report(readable: true, indexPresent: true, storeName: "V10", mailboxCount: 3)
        XCTAssertEqual(bare.objectValue?["accessLevel"], .string("read"))
        XCTAssertEqual(bare.objectValue?["permissions"]?.objectValue?["automation"], .string("unknown"))
        let bareFeatures = bare.objectValue?["features"]?.objectValue
        XCTAssertEqual(bareFeatures?["ruleToggle"]?.objectValue?["available"], .bool(false))
        XCTAssertTrue(
            bareFeatures?["ruleToggle"]?.objectValue?["reason"]?.stringValue?.contains("read-write") ?? false
        )
    }
}
// MARK: - Read-parity slice (engines#10 Mail remainders)

/// Pure query-language tests, ported from the engine's `test_query.py`
/// (Federico Viticci, MIT licensed) onto the native compiler.
final class MailQueryPureTests: XCTestCase {
    private func context(schema: MailIndexSchema) -> MailQueryContext {
        MailQueryContext(
            schema: schema,
            resolveMailbox: { token in token.lowercased() == "inbox" || token == "2" ? [2] : [5] },
            resolveAccount: { _ in [2, 5] },
            resolveLabel: { _ in [5] },
            vipAddresses: ["vip@example.test"],
            junkMailboxIDs: [6],
            draftMailboxIDs: [3],
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    private func fullSchema() -> MailIndexSchema {
        MailIndexSchema(tables: [
            "messages": [
                "flags", "read", "flagged", "deleted", "size", "date_received", "mailbox", "sender", "subject",
                "unsubscribe_type", "is_urgent", "global_message_id", "summary",
            ],
            "subjects": ["subject"],
            "addresses": ["address", "comment"],
            "recipients": ["message", "address", "type"],
            "attachments": ["message", "name"],
            "message_global_data": [
                "model_category", "model_subcategory", "model_high_impact", "category_is_temporary",
                "generated_summary",
            ],
            "labels": ["message_id", "mailbox_id"],
            "events": ["message_id"],
            "message_rich_links": ["global_message_id"],
            "server_messages": ["junk_level", "message"],
        ])
    }

    func testTokenizeNegationAndQuoting() throws {
        let tokens = try MailQuery.tokenize("-from:alice subject:\"foo bar\" -\"exact phrase\" leftover")
        let kinds = tokens.map { "\($0.kind)|\(($0.kind.filterLabel))|\($0.value)|\($0.negated)" }
        XCTAssertTrue(kinds.contains("filter(\"from\")|from|alice|true"))
        XCTAssertTrue(kinds.contains("filter(\"subject\")|subject|foo bar|false"))
        XCTAssertTrue(kinds.contains("text||exact phrase|true"))
        XCTAssertTrue(kinds.contains("text||leftover|false"))
    }

    func testUnknownTokenIsInvalidQuery() {
        XCTAssertThrowsError(try MailQuery.tokenize("from:a foo:bar")) { error in
            XCTAssertTrue(String(describing: error).contains("invalid_query"))
            XCTAssertTrue(String(describing: error).contains("unknown token: foo"))
        }
        for query in [
            "is:nope", "has:banana", "category:blue", "subcategory:sparkle", "larger:lots", "before:2026-13-40",
            "newer-than:soon", "-", "\"unterminated", "from:",
        ] {
            XCTAssertThrowsError(try MailQuery.compile(query, context: context(schema: fullSchema())), query) { error in
                XCTAssertTrue(
                    String(describing: error).contains("invalid_query"),
                    "\(query): \(error)"
                )
            }
        }
    }

    func testEveryTokenCompilesParameterized() throws {
        let query =
            "from:sender@example.test sender:x to:widget cc:copy subject:\"Hello Widget\" "
            + "category:primary subcategory:personal mailbox:inbox in:2 label:all "
            + "account:widget is:unread is:read is:flagged is:vip is:urgent is:time-sensitive "
            + "is:high-impact is:temporary is:uncategorized is:draft is:answered is:forwarded is:junk "
            + "has:attachment has:link has:summary has:ics has:unsubscribe "
            + "filename:photo larger:1k smaller:5mb before:2026-09-01 after:2026-09-01 on:2026-09-01 "
            + "newer-than:7d older-than:2w -is:read \"quoted phrase\" invoice"
        let compiled = try MailQuery.compile(query, context: context(schema: fullSchema()))
        let sql = compiled.clause
        XCTAssertTrue(sql.contains("?"))
        XCTAssertFalse(sql.contains("sender@example.test"))
        XCTAssertFalse(sql.contains("Hello Widget"))
        XCTAssertFalse(sql.contains("invoice"))
        XCTAssertEqual(compiled.bindings.count, sql.filter { $0 == "?" }.count)
        XCTAssertTrue(compiled.freeText.contains("quoted phrase"))
        XCTAssertTrue(compiled.freeText.contains("invoice"))
    }

    func testDateBoundariesUseParams() throws {
        let compiled = try MailQuery.compile("on:2026-09-01", context: context(schema: fullSchema()))
        XCTAssertTrue(compiled.clause.contains("date_received >="))
        XCTAssertEqual(compiled.bindings.count, 2)
        guard case .integer(let start) = compiled.bindings[0], case .integer(let end) = compiled.bindings[1] else {
            return XCTFail("date bounds must bind as integers")
        }
        let bounds = try MailQuery.localDayBounds("2026-09-01")
        XCTAssertEqual(start, bounds.start)
        XCTAssertEqual(end, bounds.end)
        XCTAssertEqual(end - start, 86_400)
        let before = try MailQuery.compile("before:2026-09-01", context: context(schema: fullSchema()))
        XCTAssertEqual(before.bindings, [.integer(start)])
    }

    func testSizeSuffixesAndAges() throws {
        XCTAssertEqual(try MailQuery.parseSize("10k"), 10_000)
        XCTAssertEqual(try MailQuery.parseSize("1mb"), 1_000_000)
        XCTAssertEqual(try MailQuery.parseSize("1KiB"), 1_024)
        XCTAssertEqual(try MailQuery.parseSize("500"), 500)
        XCTAssertEqual(try MailQuery.parseAge("7d"), 7 * 86_400)
        XCTAssertEqual(try MailQuery.parseAge("2w"), 14 * 86_400)
        XCTAssertEqual(try MailQuery.parseAge("1m"), 30 * 86_400)
        // Operands near Int64.max parse, then would trap on multiplication
        // before the days guard could refuse them.
        XCTAssertThrowsError(try MailQuery.parseAge("2000000000000000000w"))
        XCTAssertThrowsError(try MailQuery.parseAge("999999999999999999m"))
        XCTAssertThrowsError(try MailQuery.parseAge("10000001d"))
        let larger = try MailQuery.compile("larger:10k", context: context(schema: fullSchema()))
        XCTAssertEqual(larger.bindings, [.integer(10_000)])
        let newer = try MailQuery.compile(
            "newer-than:7d",
            context: context(schema: fullSchema())
        )
        XCTAssertEqual(newer.bindings, [.integer(1_800_000_000 - 7 * 86_400)])
    }

    func testMissingOptionalColumnDisablesPredicate() throws {
        var tables = fullSchema().tables
        tables["message_global_data"] = ["message_id_header"]
        tables["messages"] = (tables["messages"] ?? []).filter { $0 != "is_urgent" }
        let schema = MailIndexSchema(tables: tables)
        let compiled = try MailQuery.compile(
            "is:high-impact category:primary is:urgent",
            context: context(schema: schema)
        )
        XCTAssertTrue(compiled.warnings.contains("predicate_disabled:is:high-impact"))
        XCTAssertTrue(compiled.warnings.contains("predicate_disabled:category"))
        XCTAssertTrue(compiled.warnings.contains("predicate_disabled:is:urgent"))
        XCTAssertTrue(compiled.clauses.isEmpty)
    }

    func testFreeTextIsSubjectLike() throws {
        let compiled = try MailQuery.compile("Widget", context: context(schema: fullSchema()))
        XCTAssertTrue(compiled.clause.contains("subjects"))
        XCTAssertEqual(compiled.bindings, [.text("%Widget%")])
        XCTAssertFalse(compiled.clause.contains("Widget"))
    }

    func testBodyModeSendsWordsToTextLists() throws {
        let compiled = try MailQuery.compile(
            "invoice -spam is:unread",
            context: context(schema: fullSchema()),
            body: true
        )
        XCTAssertEqual(compiled.freeText, ["invoice"])
        XCTAssertEqual(compiled.excludedText, ["spam"])
        XCTAssertEqual(compiled.clauses.count, 1)
    }

    func testHTMLTextAndSnippet() {
        let html = "<p>Hello <b>World</b></p><script>evil()</script><a href=\"https://x.test/a\">link</a> &amp; more"
        XCTAssertEqual(MailHTMLText.text(in: html), "Hello World\nlink & more")
        XCTAssertEqual(MailHTMLText.hrefs(in: html), ["https://x.test/a"])
        // Attribute lookup must not index the original string with offsets
        // from a lowercased copy: İ (2 bytes) lowercases to 3 bytes and the
        // Kelvin sign (3 bytes) to 1, shifting every later index.
        XCTAssertEqual(
            MailHTMLText.hrefs(in: "<a title=\"İ\" href=\"https://x.test/i\">i</a>"),
            ["https://x.test/i"]
        )
        XCTAssertEqual(
            MailHTMLText.hrefs(in: "<a title=\"\u{212A}\" href=\"https://x.test/k\">k</a>"),
            ["https://x.test/k"]
        )
        let snippet = MailSnippet.make(text: "aaaa bbbb SECRET cccc", terms: ["secret"])
        XCTAssertTrue(snippet.contains("SECRET"))
    }
}

private extension MailQuery.Token.Kind {
    var filterLabel: String {
        if case .filter(let key) = self { return key }
        return ""
    }
}

/// Tool tests for the read-parity slice over a synthetic full-schema
/// store with recipients, rich links, events, server state, labels and
/// generated summaries, plus a synthetic Accounts4.sqlite behind a
/// temporary Accounts grant. No live Mail data is touched.
final class MailReadsTests: XCTestCase {
    private var fixture: MailReadsFixture!
    private var service: MailService!

    override func setUpWithError() throws {
        fixture = try MailReadsFixture()
        service = MailService(
            mailDirectoryURL: fixture.root,
            accountsGrant: try ungrantedAccounts(at: fixture.accountsFolder)
        )
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    // MARK: helpers

    private func call(
        _ tool: String,
        _ arguments: [String: Value] = [:],
        service: MailService? = nil
    ) async throws -> Value {
        let result = try await (service ?? self.service).call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }

    private func rowIDs(_ result: Value) -> [Int64] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue.flatMap(Envelope.Message.Identifier.init)?.rowID
        }
    }

    private func ungrantedAccounts(at folder: URL) throws -> MailAccountsGrant {
        let suite = "imcp-mail-accounts-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        return MailAccountsGrant(defaults: defaults, expectedFolder: folder)
    }

    private func grantedAccounts(at folder: URL) throws -> MailAccountsGrant {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let grant = try ungrantedAccounts(at: folder)
        try grant.storeGrant(for: folder)
        return grant
    }

    private func grantedService() throws -> MailService {
        try fixture.writeAccountsDB(at: fixture.accountsFolder)
        return MailService(
            mailDirectoryURL: fixture.root,
            accountsGrant: try grantedAccounts(at: fixture.accountsFolder)
        )
    }

    /// A multipart message for row 1: plain, HTML with a link, and an
    /// attachment part, plus a folded header.
    private func rowOneMIME() -> String {
        [
            "Message-ID: <message-1@a.test>",
            "From: Alice A <alice@a.test>",
            "To: bob@b.test",
            "Cc: carol@a.test",
            "Subject: Quarterly invoice",
            "X-Custom: one",
            "\ttwo",
            "MIME-Version: 1.0",
            "Content-Type: multipart/mixed; boundary=b",
            "",
            "--b",
            "Content-Type: text/plain; charset=utf-8",
            "",
            "Plain invoice body https://example.test/plain here.",
            "--b",
            "Content-Type: text/html; charset=utf-8",
            "",
            "<p>Html invoice <a href=\"https://example.test/pay\">Pay</a> now.</p>",
            "--b",
            "Content-Type: application/octet-stream; name=\"report.txt\"",
            "Content-Disposition: attachment; filename=\"report.txt\"",
            "Content-Transfer-Encoding: base64",
            "",
            "aGVsbG8=",
            "--b--",
            "",
        ].joined(separator: "\n")
    }

    // MARK: query search

    func testSearchQueryFilters() async throws {
        var result = try await call("mail_messages_search", ["query": "from:alice@a.test is:unread"])
        XCTAssertEqual(rowIDs(result), [6, 1])
        XCTAssertEqual(result.objectValue?["query"], .string("from:alice@a.test is:unread"))

        result = try await call("mail_messages_search", ["query": "subject:invoice"])
        XCTAssertEqual(rowIDs(result), [1])

        result = try await call("mail_messages_search", ["query": "promo"])
        XCTAssertEqual(rowIDs(result), [3])

        result = try await call("mail_messages_search", ["query": "category:updates"])
        XCTAssertEqual(rowIDs(result), [7])

        result = try await call("mail_messages_search", ["query": "category:uncategorized"])
        XCTAssertEqual(rowIDs(result), [5, 4])

        result = try await call("mail_messages_search", ["query": "is:draft"])
        XCTAssertEqual(rowIDs(result), [6, 5])

        result = try await call("mail_messages_search", ["query": "larger:10k"])
        XCTAssertEqual(rowIDs(result), [3])

        result = try await call("mail_messages_search", ["query": "smaller:2k"])
        XCTAssertEqual(rowIDs(result), [6, 5])

        result = try await call("mail_messages_search", ["query": "before:2026-01-01"])
        XCTAssertEqual(rowIDs(result), [4])

        result = try await call("mail_messages_search", ["query": "after:2026-01-21"])
        XCTAssertEqual(rowIDs(result), [])

        result = try await call("mail_messages_search", ["query": "-is:read from:alice@a.test"])
        XCTAssertEqual(rowIDs(result), [6, 1])

        result = try await call("mail_messages_search", ["query": "has:attachment"])
        XCTAssertEqual(rowIDs(result), [1])

        result = try await call("mail_messages_search", ["query": "filename:report"])
        XCTAssertEqual(rowIDs(result), [1])

        result = try await call("mail_messages_search", ["query": "in:inbox"])
        XCTAssertEqual(rowIDs(result), [8, 7, 6, 3, 2, 1, 4])

        result = try await call("mail_messages_search", ["query": "account:alice@a.test"])
        XCTAssertEqual(rowIDs(result), [8, 7, 6, 5, 3, 1, 4])

        result = try await call("mail_messages_search", ["query": "to:bob@b.test"])
        XCTAssertEqual(rowIDs(result), [1])

        result = try await call("mail_messages_search", ["query": "is:flagged", "sort": "sent"])
        XCTAssertEqual(rowIDs(result), [2, 1])

        // Threads grouping rides the index conversation paging.
        let threads = try await call(
            "mail_messages_search",
            ["query": "from:alice@a.test", "threads": true]
        )
        XCTAssertEqual(threads.objectValue?["count"], .int(2))
        let threadRows = try XCTUnwrap(threads.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(threadRows.first?.objectValue?["conversationId"], .int(300))
        XCTAssertEqual(threadRows.first?.objectValue?["count"], .int(2))

        do {
            _ = try await call("mail_messages_search", ["query": "foo:bar"])
            XCTFail("An unknown query token must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("invalid_query"))
        }
        do {
            _ = try await call("mail_messages_search", ["query": "is:unread", "sender": "alice"])
            XCTFail("query beside sender must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("cannot be combined with query"))
        }
        do {
            _ = try await call("mail_messages_search", ["query": "is:unread", "cursor": "x"])
            XCTFail("query beside cursor must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("cursor"))
        }
    }

    func testSearchBodyScan() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@a.test>
                From: alice@a.test
                Subject: Quarterly invoice
                MIME-Version: 1.0
                Content-Type: text/plain; charset=utf-8

                Invoice total is forty-two dollars.
                """
        )
        try fixture.writeMessage(
            rowID: 3,
            mime: """
                Message-ID: <message-3@a.test>
                From: carol@a.test
                Subject: Old promo
                MIME-Version: 1.0
                Content-Type: text/plain; charset=utf-8

                Your promo code SECRETWORD inside.
                """
        )

        let subjectOnly = try await call("mail_messages_search", ["query": "SECRETWORD"])
        XCTAssertEqual(rowIDs(subjectOnly), [])

        let scanned = try await call(
            "mail_messages_search",
            ["query": "SECRETWORD", "body": true]
        )
        XCTAssertEqual(rowIDs(scanned), [3])
        XCTAssertEqual(scanned.objectValue?["bodySearch"]?.objectValue?["scanned"], .int(8))
        XCTAssertEqual(scanned.objectValue?["bodySearch"]?.objectValue?["truncated"], .bool(false))
        let row = try XCTUnwrap(scanned.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertTrue(row["snippet"]?.stringValue?.contains("SECRETWORD") ?? false)

        let filtered = try await call(
            "mail_messages_search",
            ["query": "from:carol@a.test SECRETWORD", "body": true]
        )
        XCTAssertEqual(rowIDs(filtered), [3])

        let excluded = try await call(
            "mail_messages_search",
            ["query": "-SECRETWORD forty-two", "body": true]
        )
        XCTAssertEqual(rowIDs(excluded), [1])
    }

    func testSearchQueryDisabledPredicateOnMinimalStore() async throws {
        let minimal = try MailFixture()
        let minimalService = MailService(
            mailDirectoryURL: minimal.root,
            accountsGrant: try ungrantedAccounts(at: fixture.accountsFolder)
        )
        let result = try await call(
            "mail_messages_search",
            ["query": "is:urgent"],
            service: minimalService
        )
        XCTAssertEqual(rowIDs(result), [3, 2, 1, 4])
        let warnings = result.objectValue?["warnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(warnings.contains("predicate_disabled:is:urgent"))
        XCTAssertNotNil(result.objectValue?["unavailable"]?.objectValue?["is:urgent"])
    }

    // MARK: inbox and drafts

    func testInboxCategories() async throws {
        let all = try await call("mail_inbox")
        XCTAssertEqual(rowIDs(all), [8, 7, 6, 3, 2, 1, 4])
        XCTAssertEqual(all.objectValue?["count"], .int(7))

        let primary = try await call("mail_inbox", ["category": "primary"])
        XCTAssertEqual(rowIDs(primary), [8, 6, 2, 1])
        let primaryRow = try XCTUnwrap(primary.objectValue?["itemListElement"]?.arrayValue?.last?.objectValue)
        XCTAssertEqual(primaryRow["primaryReason"], .string("category"))

        let transactions = try await call("mail_inbox", ["category": "transactions"])
        XCTAssertEqual(rowIDs(transactions), [2])

        let promotions = try await call("mail_inbox", ["category": "promotions"])
        XCTAssertEqual(rowIDs(promotions), [3])

        let updates = try await call("mail_inbox", ["category": "updates"])
        XCTAssertEqual(rowIDs(updates), [7])

        let uncategorized = try await call("mail_inbox", ["category": "uncategorized"])
        XCTAssertEqual(rowIDs(uncategorized), [4])

        let widened = try await call(
            "mail_inbox",
            ["category": "uncategorized", "all_mailboxes": true]
        )
        XCTAssertEqual(rowIDs(widened), [5, 4])

        let accountScoped = try await call(
            "mail_inbox",
            ["account": "bob@b.test"]
        )
        XCTAssertEqual(rowIDs(accountScoped), [2])

        let unread = try await call("mail_inbox", ["unread": true])
        XCTAssertEqual(rowIDs(unread), [7, 6, 3, 1])

        do {
            _ = try await call("mail_inbox", ["category": "sparkle"])
            XCTFail("An unknown category must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("category must be"))
        }

        // A store with no category column refuses the named categories.
        let minimal = try MailFixture()
        let minimalService = MailService(
            mailDirectoryURL: minimal.root,
            accountsGrant: try ungrantedAccounts(at: fixture.accountsFolder)
        )
        do {
            _ = try await call("mail_inbox", ["category": "primary"], service: minimalService)
            XCTFail("primary on a store without model_category must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("model_category"))
        }
    }

    func testDraftsList() async throws {
        let drafts = try await call("mail_drafts")
        XCTAssertEqual(rowIDs(drafts), [6, 5])
        XCTAssertEqual(drafts.objectValue?["count"], .int(2))

        let unread = try await call("mail_drafts", ["unread": true])
        XCTAssertEqual(rowIDs(unread), [6])

        let threads = try await call("mail_drafts", ["threads": true])
        XCTAssertEqual(threads.objectValue?["count"], .int(1))
        let threadRows = try XCTUnwrap(threads.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(threadRows.first?.objectValue?["conversationId"], .int(300))
        XCTAssertEqual(threadRows.first?.objectValue?["count"], .int(2))

        // No flags column and no drafts mailbox: empty, and the gap named.
        let minimal = try MailFixture()
        let minimalService = MailService(
            mailDirectoryURL: minimal.root,
            accountsGrant: try ungrantedAccounts(at: fixture.accountsFolder)
        )
        let minimalDrafts = try await call("mail_drafts", service: minimalService)
        XCTAssertEqual(minimalDrafts.objectValue?["count"], .int(0))
        XCTAssertTrue(
            minimalDrafts.objectValue?["unavailable"]?.objectValue?["draftFlag"]?.stringValue?
                .contains("flags") ?? false
        )
    }

    // MARK: show and info

    func testShowFullRowAndBody() async throws {
        try fixture.writeMessage(rowID: 1, mime: rowOneMIME())

        let shown = try await call("mail_show", ["id": "V10:1:1"])
        XCTAssertEqual(shown.objectValue?["status"], .string("ok"))
        XCTAssertEqual(shown.objectValue?["subject"], .string("Quarterly invoice"))
        XCTAssertEqual(shown.objectValue?["flagged"], .bool(true))
        XCTAssertEqual(shown.objectValue?["category"]?.objectValue?["type"], .string("primary"))
        XCTAssertEqual(shown.objectValue?["bodyAvailability"], .string("available"))
        XCTAssertTrue(shown.objectValue?["body"]?.stringValue?.contains("Plain invoice body") ?? false)
        XCTAssertEqual(shown.objectValue?["bodyFormat"], .string("text"))
        XCTAssertEqual(shown.objectValue?["emlx"]?.objectValue?["kind"], .string("emlx"))
        XCTAssertTrue(
            shown.objectValue?["emlx"]?.objectValue?["path"]?.stringValue?.contains("1.emlx") ?? false
        )
        let recipients = try XCTUnwrap(shown.objectValue?["recipients"]?.arrayValue)
        XCTAssertEqual(recipients.count, 2)
        XCTAssertEqual(recipients.first?.objectValue?["address"], .string("bob@b.test"))
        XCTAssertEqual(recipients.first?.objectValue?["type"]?.objectValue?["name"], .string("to"))
        let attachments = try XCTUnwrap(shown.objectValue?["attachments"]?.arrayValue)
        XCTAssertTrue(
            attachments.contains {
                $0.objectValue?["partId"] == .string("3") && $0.objectValue?["name"] == .string("report.txt")
            }
        )

        let html = try await call("mail_show", ["id": "V10:1:1", "html": true])
        XCTAssertTrue(html.objectValue?["body"]?.stringValue?.contains("<a href=") ?? false)
        XCTAssertEqual(html.objectValue?["bodyFormat"], .string("html"))

        let byMid = try await call("mail_show", ["id": "mid:<message-1@a.test>"])
        XCTAssertEqual(byMid.objectValue?["@id"], .string("V10:1:1"))
        XCTAssertEqual(byMid.objectValue?["matches"], .int(1))

        let cut = try await call("mail_show", ["id": "V10:1:1", "maxChars": 5])
        XCTAssertEqual(cut.objectValue?["body"]?.stringValue?.count, 5)
        XCTAssertEqual(cut.objectValue?["truncated"], .bool(true))

        // No local file: partial, never an empty body claimed as ok.
        let missing = try await call("mail_show", ["id": "V10:1:7"])
        XCTAssertEqual(missing.objectValue?["status"], .string("partial"))
        XCTAssertEqual(missing.objectValue?["bodyAvailability"], .string("not_downloaded"))
        XCTAssertNotNil(missing.objectValue?["unavailable"]?.objectValue?["body"])

        do {
            _ = try await call("mail_show", ["id": "V10:1:99"])
            XCTFail("An unknown message must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("no longer in the local Mail index"))
        }
    }

    func testInfoFullRecord() async throws {
        try fixture.writeMessage(rowID: 1, mime: rowOneMIME())

        let info = try await call("mail_info", ["id": "V10:1:1"])
        XCTAssertEqual(info.objectValue?["status"], .string("ok"))
        XCTAssertEqual(info.objectValue?["server"]?.objectValue?["junkLevel"]?.objectValue?["name"], .string("junk"))
        XCTAssertEqual(info.objectValue?["server"]?.objectValue?["forwarded"], .bool(true))
        XCTAssertEqual(info.objectValue?["server"]?.objectValue?["remoteId"], .string("srv-1"))
        let rich = try XCTUnwrap(info.objectValue?["richLinks"]?.arrayValue)
        XCTAssertEqual(rich.first?.objectValue?["title"], .string("Tickets"))
        let events = try XCTUnwrap(info.objectValue?["events"]?.arrayValue)
        XCTAssertEqual(events.first?.objectValue?["uid"], .string("uid-1"))
        XCTAssertEqual(events.first?.objectValue?["location"], .string("Office"))
        XCTAssertEqual(info.objectValue?["generatedSummary"]?.objectValue?["topLine"], .string("Top line"))
        XCTAssertEqual(info.objectValue?["headers"]?.objectValue?["Subject"], .string("Quarterly invoice"))
        XCTAssertEqual(
            info.objectValue?["emlx"]?.objectValue?["trailer"]?.objectValue?["TrailerKey"],
            .string("trailer-value")
        )
        let recipients = try XCTUnwrap(info.objectValue?["recipients"]?.arrayValue)
        XCTAssertEqual(recipients.count, 2)

        // Garbage summary blob: present, undecodable, said so.
        let mystery = try await call("mail_info", ["id": "V10:1:8"])
        XCTAssertEqual(mystery.objectValue?["generatedSummary"]?.objectValue?["present"], .bool(true))
        XCTAssertEqual(mystery.objectValue?["status"], .string("partial"))

        // --all lists every row the reference names, where it is filed.
        let all = try await call("mail_info", ["id": "mid:<message-2@a.test>", "all": true])
        XCTAssertEqual(all.objectValue?["matches"], .int(1))
        let rows = try XCTUnwrap(all.objectValue?["rows"]?.arrayValue)
        XCTAssertEqual(rows.first?.objectValue?["@id"], .string("V10:5:2"))
        XCTAssertEqual(rows.first?.objectValue?["mailbox"]?.objectValue?["@id"], .string("V10:5"))

        // Minimal store: the tables it lacks are named, not estimated.
        let minimal = try MailFixture()
        let minimalService = MailService(
            mailDirectoryURL: minimal.root,
            accountsGrant: try ungrantedAccounts(at: fixture.accountsFolder)
        )
        let minimalInfo = try await call("mail_info", ["id": "V10:1:1"], service: minimalService)
        let unavailable = minimalInfo.objectValue?["unavailable"]?.objectValue
        XCTAssertNotNil(unavailable?["serverMessages"])
        XCTAssertNotNil(unavailable?["richLinks"])
        XCTAssertNotNil(unavailable?["events"])
        XCTAssertNotNil(unavailable?["generatedSummary"])
        // The minimal fixture does record a labels table, so labels answer
        // (empty) instead of being named unavailable.
        XCTAssertNil(unavailable?["labels"])
        XCTAssertEqual(minimalInfo.objectValue?["labels"]?.arrayValue?.count, 0)

        // No recipients table in the minimal fixture: recipients come
        // from the To/Cc headers, and the fallback is named.
        try minimal.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: alice@example.com
                To: Bob <bob@example.com>
                Cc: carol@example.com
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: text/plain; charset=utf-8

                Body.
                """
        )
        let headerInfo = try await call("mail_info", ["id": "V10:1:1"], service: minimalService)
        let headerRecipients = try XCTUnwrap(headerInfo.objectValue?["recipients"]?.arrayValue)
        XCTAssertEqual(
            headerRecipients.compactMap { $0.objectValue?["address"]?.stringValue },
            ["bob@example.com", "carol@example.com"]
        )
        XCTAssertEqual(headerRecipients.first?.objectValue?["name"], .string("Bob"))
        XCTAssertTrue(
            headerInfo.objectValue?["unavailable"]?.objectValue?["recipients"]?.stringValue?
                .contains("headers") ?? false
        )
    }

    // MARK: body modes, raw headers, links

    func testBodyHTMLRawAndParts() async throws {
        try fixture.writeMessage(rowID: 1, mime: rowOneMIME())

        let plain = try await call("mail_messages_body", ["id": "V10:1:1"])
        XCTAssertTrue(plain.objectValue?["text"]?.stringValue?.contains("Plain invoice") ?? false)
        XCTAssertEqual(plain.objectValue?["encodingFormat"], .string("text/plain"))

        let html = try await call("mail_messages_body", ["id": "V10:1:1", "html": true])
        XCTAssertTrue(html.objectValue?["text"]?.stringValue?.contains("<a href=") ?? false)
        XCTAssertEqual(html.objectValue?["encodingFormat"], .string("text/html"))
        XCTAssertEqual(html.objectValue?["bodyFormat"], .string("html"))

        let raw = try await call("mail_messages_body", ["id": "V10:1:1", "raw": true])
        XCTAssertEqual(raw.objectValue?["encoding"], .string("base64"))
        let rfc822 = Data(base64Encoded: try XCTUnwrap(raw.objectValue?["rfc822"]?.stringValue)) ?? Data()
        XCTAssertTrue(String(decoding: rfc822, as: UTF8.self).contains("Subject: Quarterly invoice"))
        XCTAssertEqual(raw.objectValue?["size"], .int(rfc822.count))
        let emlx = Data(base64Encoded: try XCTUnwrap(raw.objectValue?["emlxBase64"]?.stringValue)) ?? Data()
        XCTAssertTrue(String(decoding: emlx, as: UTF8.self).contains("TrailerKey"))
        XCTAssertGreaterThan(emlx.count, rfc822.count)

        let textPart = try await call("mail_messages_body", ["id": "V10:1:1", "part": "1"])
        XCTAssertTrue(textPart.objectValue?["body"]?.stringValue?.contains("Plain invoice") ?? false)
        XCTAssertEqual(textPart.objectValue?["bodyFormat"], .string("text"))

        let htmlPart = try await call("mail_messages_body", ["id": "V10:1:1", "part": "2"])
        XCTAssertEqual(htmlPart.objectValue?["bodyFormat"], .string("html"))

        let attachment = try await call("mail_messages_body", ["id": "V10:1:1", "part": "3"])
        XCTAssertEqual(attachment.objectValue?["status"], .string("ok"))
        XCTAssertEqual(attachment.objectValue?["bytes"], .string("aGVsbG8="))

        let missingPart = try await call("mail_messages_body", ["id": "V10:1:1", "part": "9"])
        XCTAssertEqual(missingPart.objectValue?["status"], .string("partial"))
        XCTAssertEqual(missingPart.objectValue?["bodyAvailability"], .string("not_found"))

        let noFile = try await call("mail_messages_body", ["id": "V10:1:7"])
        XCTAssertEqual(noFile.objectValue?["status"], .string("partial"))
        XCTAssertEqual(noFile.objectValue?["bodyAvailability"], .string("not_downloaded"))

        let headers = try await call("mail_messages_headers", ["id": "V10:1:1", "raw": true])
        XCTAssertTrue(headers.objectValue?["raw"]?.stringValue?.contains("X-Custom: one\n\ttwo") ?? false)
    }

    func testLinksRichHTMLAndBody() async throws {
        try fixture.writeMessage(rowID: 1, mime: rowOneMIME())
        let result = try await call("mail_messages_links", ["id": "V10:1:1"])
        let links = try XCTUnwrap(result.objectValue?["links"]?.arrayValue)
        XCTAssertEqual(links.compactMap { $0.objectValue?["source"]?.stringValue }, ["rich_links", "html", "body"])
        XCTAssertEqual(links.first?.objectValue?["title"], .string("Tickets"))
        XCTAssertEqual(
            links.compactMap { $0.objectValue?["url"]?.stringValue },
            ["https://example.test/tickets", "https://example.test/pay", "https://example.test/plain"]
        )
        XCTAssertNil(result.objectValue?["unavailable"])
    }

    // MARK: mailboxes and accounts

    func testMailboxesRolesWithoutGrant() async throws {
        let result = try await call("mail_mailboxes_list")
        let boxes = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        let byID = Dictionary(
            boxes.compactMap { box in box.objectValue?["@id"]?.stringValue.map { ($0, box.objectValue ?? [:]) } },
            uniquingKeysWith: { first, _ in first }
        )
        XCTAssertEqual(byID["V10:6"]?["role"], .string("all-mail"))
        XCTAssertEqual(byID["V10:6"]?["roleSource"], .string("heuristic"))
        XCTAssertEqual(byID["V10:1"]?["counts"]?.objectValue?["total"], .int(5))
        XCTAssertTrue(
            result.objectValue?["unavailable"]?.objectValue?["accountsDatabase"]?.stringValue?
                .contains("Grant Accounts Access") ?? false
        )
    }

    func testMailboxesTreeAndAccountFilterWithGrant() async throws {
        try fixture.writeInfoPlist()
        let granted = try grantedService()

        let filtered = try await call(
            "mail_mailboxes_list",
            ["account": "Widget IMAP"],
            service: granted
        )
        let boxes = try XCTUnwrap(filtered.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(boxes.count, 7)
        XCTAssertNil(filtered.objectValue?["unavailable"])

        do {
            _ = try await call("mail_mailboxes_list", ["account": "No Such Account"], service: granted)
            XCTFail("An unknown account must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("unknown account"))
        }

        let tree = try await call("mail_mailboxes_list", ["tree": true], service: granted)
        XCTAssertEqual(tree.objectValue?["count"], .int(8))
        let roots = try XCTUnwrap(tree.objectValue?["tree"]?.arrayValue)
        XCTAssertEqual(roots.count, 2)
        let acctA = try XCTUnwrap(
            roots.first { $0.objectValue?["account"] == .string(MailReadsFixture.accountA) }?.objectValue
        )
        let children = try XCTUnwrap(acctA["children"]?.arrayValue)
        let paths = children.compactMap { $0.objectValue?["path"]?.stringValue }
        XCTAssertTrue(paths.contains("INBOX"))
        XCTAssertTrue(paths.contains("[Gmail]"))
        let gmailChildren = try XCTUnwrap(
            children.first { $0.objectValue?["path"] == .string("[Gmail]") }?.objectValue?["children"]?
                .arrayValue
        )
        XCTAssertEqual(gmailChildren.first?.objectValue?["path"], .string("[Gmail]/All Mail"))
        let receipts = try XCTUnwrap(
            children.first { $0.objectValue?["path"] == .string("Receipts") }?.objectValue
        )
        let receiptsChildren = try XCTUnwrap(receipts["children"]?.arrayValue)
        XCTAssertEqual(receiptsChildren.first?.objectValue?["path"], .string("Receipts/2026"))
        XCTAssertEqual(
            receipts["mailbox"]?.objectValue?["info"]?.objectValue?["MailboxName"],
            .string("Receipts")
        )
        // Account-corrected role: Drafts comes from the account settings.
        let drafts = try XCTUnwrap(
            children.first { $0.objectValue?["path"] == .string("Drafts") }?.objectValue
        )
        XCTAssertEqual(drafts["mailbox"]?.objectValue?["role"], .string("drafts"))
        XCTAssertEqual(drafts["mailbox"]?.objectValue?["roleSource"], .string("accounts"))
    }

    func testAccountsListWithAndWithoutGrant() async throws {
        let granted = try grantedService()
        let result = try await call("mail_accounts_list", service: granted)
        let accounts = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        let byID = Dictionary(
            accounts.compactMap { account in
                account.objectValue?["@id"]?.stringValue.map { ($0, account.objectValue ?? [:]) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        let widget = try XCTUnwrap(byID[MailReadsFixture.accountA])
        XCTAssertEqual(widget["name"], .string("Widget IMAP"))
        XCTAssertEqual(widget["type"], .string("com.apple.account.IMAP"))
        XCTAssertEqual(widget["gmailLabelStores"], .bool(true))
        XCTAssertEqual(widget["roleSource"], .string("accounts"))
        XCTAssertEqual(widget["specialMailboxes"]?.objectValue?["drafts"], .string("Drafts"))
        XCTAssertEqual(widget["email"], .string("sender@a.test"))
        XCTAssertEqual(widget["mailboxCount"], .int(7))
        let addresses = widget["addresses"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(addresses.contains("sender@a.test"))
        XCTAssertTrue(addresses.contains("alias@a.test"))

        let local = try XCTUnwrap(byID[MailReadsFixture.accountB])
        XCTAssertEqual(local["name"], .string("On My Mac"))
        XCTAssertEqual(local["type"], .string("com.apple.account.OnMyDevice"))
        // On My Mac names only its outbox in the dataclass settings, so
        // the recorded roles answer and no heuristic fill runs.
        XCTAssertEqual(local["specialMailboxes"]?.objectValue?["outbox"], .string("Outbox"))
        XCTAssertEqual(local["roleSource"], .string("accounts"))

        // Without the grant: Envelope-derived list, gap named precisely.
        let plain = try await call("mail_accounts_list")
        XCTAssertTrue(
            plain.objectValue?["unavailable"]?.objectValue?["accountsDatabase"]?.stringValue?
                .contains("Grant Accounts Access") ?? false
        )
        let plainAccounts = try XCTUnwrap(plain.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertTrue(
            plainAccounts.contains { $0.objectValue?["@id"] == .string(MailReadsFixture.accountA) }
        )

        // Grant over an empty folder: stubs named, database named unreadable.
        let emptyFolder = fixture.root.appendingPathComponent("EmptyAccounts")
        try FileManager.default.createDirectory(at: emptyFolder, withIntermediateDirectories: true)
        let emptyService = MailService(
            mailDirectoryURL: fixture.root,
            accountsGrant: try grantedAccounts(at: emptyFolder)
        )
        let stubbed = try await call("mail_accounts_list", service: emptyService)
        XCTAssertTrue(
            stubbed.objectValue?["unavailable"]?.objectValue?["accountsDatabase"]?.stringValue?
                .contains("could not be read") ?? false
        )
        let stubAccounts = try XCTUnwrap(stubbed.objectValue?["itemListElement"]?.arrayValue)
        let stub = stubAccounts.first { $0.objectValue?["@id"] == .string(MailReadsFixture.accountA) }
        XCTAssertEqual(stub?.objectValue?["type"], .string("unknown"))
    }

    func testAccountsLoaderInheritanceAndMatching() throws {
        try fixture.writeAccountsDB(at: fixture.accountsFolder)
        let dbURL = fixture.accountsFolder.appendingPathComponent("Accounts4.sqlite")
        let (accounts, warnings) = MailAccountsDirectory.loadAccountsDB(
            dbURL: dbURL,
            wantedIDs: [MailReadsFixture.childID]
        )
        XCTAssertFalse(warnings.contains("accounts_unreadable"))
        XCTAssertEqual(accounts.count, 1)
        let child = try XCTUnwrap(accounts.first)
        XCTAssertEqual(child.name, "iCloud")
        XCTAssertEqual(child.type, "com.apple.account.IMAP")
        XCTAssertTrue(child.addresses.contains("federico@icloud.test"))
        XCTAssertTrue(child.addresses.contains("fed@icloud.test"))
        XCTAssertEqual(child.parentID, MailReadsFixture.parentID)
        XCTAssertEqual(child.parentName, "iCloud")
        XCTAssertEqual(child.parentType, "com.apple.account.AppleAccount")

        let directory = MailAccountDirectory(accounts: accounts, warnings: warnings)
        XCTAssertEqual(directory.firstMatch(token: "icloud")?.id, MailReadsFixture.childID)
        XCTAssertEqual(directory.firstMatch(token: "fed@icloud.test")?.id, MailReadsFixture.childID)

        let missing = MailAccountsDirectory.loadAccountsDB(
            dbURL: fixture.accountsFolder.appendingPathComponent("missing.sqlite")
        )
        XCTAssertTrue(missing.accounts.isEmpty)
        XCTAssertEqual(missing.warnings, ["accounts_unreadable"])
    }

    func testAccountsGrantRefusals() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        let suite = "imcp-mail-accounts-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let grant = MailAccountsGrant(defaults: defaults, expectedFolder: directory)

        XCTAssertFalse(grant.hasGrant)
        XCTAssertThrowsError(try grant.withAccess { _ in () }) {
            XCTAssertEqual($0 as? MailAccountsGrant.Failure, .notGranted)
        }
        XCTAssertThrowsError(try grant.storeGrant(for: elsewhere)) {
            XCTAssertEqual($0 as? MailAccountsGrant.Failure, .wrongFolder)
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
        let bogus = MailAccountsGrant(defaults: defaults, expectedFolder: elsewhere)
        XCTAssertThrowsError(try bogus.withAccess { _ in () }) {
            XCTAssertEqual($0 as? MailAccountsGrant.Failure, .unusable)
        }

        grant.removeGrant()
        XCTAssertFalse(grant.hasGrant)
        XCTAssertThrowsError(try grant.withAccess { _ in () }) {
            XCTAssertEqual($0 as? MailAccountsGrant.Failure, .notGranted)
        }
    }
}

/// A synthetic full-schema Mail folder for the read-parity slice, plus
/// a synthetic Accounts4.sqlite builder.
private final class MailReadsFixture {
    struct Failure: Error {
        let message: String
    }

    static let accountA = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    static let accountB = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"
    static let parentID = "EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEEE"
    static let childID = "FFFFFFFF-FFFF-4FFF-8FFF-FFFFFFFFFFFF"
    static let storeUUID = "11111111-2222-4333-8444-555555555555"

    let root: URL
    /// The (separate) Accounts folder the grant points at.
    let accountsFolder: URL
    private var writer: OpaquePointer?

    var version: URL { root.appendingPathComponent("V10") }

    /// Mailbox rowID to its on-disk folder under the version directory.
    private let mailboxFolders: [Int64: (account: String, box: String)] = [
        1: ("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA", "INBOX"),
        2: ("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA", "Archive"),
        3: ("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA", "Drafts"),
        4: ("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA", "Sent Messages"),
        5: ("BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB", "INBOX"),
        6: ("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA", "[Gmail]"),
        7: ("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA", "Receipts"),
        8: ("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA", "Receipts"),
    ]

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        accountsFolder = root.appendingPathComponent("Accounts")
        let mailData = version.appendingPathComponent("MailData")
        try FileManager.default.createDirectory(
            at: mailData.appendingPathComponent("Signatures"),
            withIntermediateDirectories: true
        )
        for folder in mailboxFolders.values {
            try FileManager.default.createDirectory(
                at: mbox(folder.box).appendingPathComponent("Data/Messages"),
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: mbox(folder.box).appendingPathComponent("\(Self.storeUUID)/Data/Messages"),
                withIntermediateDirectories: true
            )
        }
        let accountsMap: [String: Any] = [
            Self.accountA: ["AccountURL": "imap://alice%40a.test@imap.a.test"],
            Self.accountB: ["AccountURL": "imap://bob%40b.test@imap.b.test"],
        ]
        try PropertyListSerialization.data(fromPropertyList: accountsMap, format: .xml, options: 0)
            .write(to: mailData.appendingPathComponent("Signatures/AccountsMap.plist"))

        guard sqlite3_open(mailData.appendingPathComponent("Envelope Index").path, &writer) == SQLITE_OK else {
            throw Failure(message: "The index could not be created.")
        }
        func epoch(_ iso: String) -> Int {
            Int(MailFixture.date(iso).timeIntervalSince1970)
        }
        try execute(
            """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE properties (key TEXT, value TEXT);
            INSERT INTO properties VALUES ('UUID', '\(Self.storeUUID)'), ('version', '4');
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT, total_count INTEGER, unread_count INTEGER, deleted_count INTEGER, unseen_count INTEGER);
            CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
            CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
            CREATE TABLE summaries (ROWID INTEGER PRIMARY KEY, summary TEXT);
            CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
            CREATE TABLE generated_summaries (ROWID INTEGER PRIMARY KEY, summary BLOB);
            CREATE TABLE attachments (ROWID INTEGER PRIMARY KEY, attachment_id TEXT, name TEXT, message INTEGER);
            CREATE TABLE recipients (ROWID INTEGER PRIMARY KEY, message INTEGER, type INTEGER, position INTEGER, address INTEGER);
            CREATE TABLE rich_links (ROWID INTEGER PRIMARY KEY, title TEXT, url TEXT);
            CREATE TABLE message_rich_links (global_message_id INTEGER, rich_link INTEGER);
            CREATE TABLE events (message_id INTEGER, start_date INTEGER, end_date INTEGER, location TEXT, is_all_day INTEGER, ical_uid TEXT, is_response_requested INTEGER);
            CREATE TABLE server_messages (message INTEGER, junk_level INTEGER, draft INTEGER, forwarded INTEGER, redirected INTEGER, remote_id TEXT);
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, mailbox INTEGER, subject INTEGER, sender INTEGER, \
            date_received INTEGER, date_sent INTEGER, display_date INTEGER, read INTEGER, flagged INTEGER, flag_color INTEGER, \
            flags INTEGER, is_urgent INTEGER, deleted INTEGER, conversation_id INTEGER, global_message_id INTEGER, \
            message_id TEXT, unsubscribe_type INTEGER, size INTEGER, type INTEGER, summary INTEGER, remote_id TEXT, \
            document_id BLOB, subject_prefix TEXT);
            CREATE TABLE message_global_data (ROWID INTEGER PRIMARY KEY, message_id_header TEXT, model_category INTEGER, \
            model_subcategory INTEGER, category_is_temporary INTEGER, category_model_version INTEGER, model_high_impact INTEGER, \
            generated_summary INTEGER, follow_up_start_date INTEGER, follow_up_end_date INTEGER, read_later_date INTEGER, send_later_date INTEGER);
            INSERT INTO mailboxes VALUES \
            (1, 'imap://\(Self.accountA)/INBOX', 5, 2, 1, 2), \
            (2, 'imap://\(Self.accountA)/Archive', 1, 0, 0, 0), \
            (3, 'imap://\(Self.accountA)/Drafts', 1, 0, 0, 0), \
            (4, 'imap://\(Self.accountA)/Sent%20Messages', 0, 0, 0, 0), \
            (5, 'imap://\(Self.accountB)/INBOX', 1, 0, 0, 0), \
            (6, 'imap://\(Self.accountA)/%5BGmail%5D/All%20Mail', 0, 0, 0, 0), \
            (7, 'imap://\(Self.accountA)/Receipts', 0, 0, 0, 0), \
            (8, 'imap://\(Self.accountA)/Receipts/2026', 0, 0, 0, 0);
            INSERT INTO summaries VALUES (501, 'Preview one');
            INSERT INTO labels VALUES (4, 1);
            INSERT INTO rich_links VALUES (1, 'Tickets', 'https://example.test/tickets');
            INSERT INTO message_rich_links VALUES (1001, 1);
            INSERT INTO attachments VALUES (1, '3', 'report.pdf', 1);
            INSERT INTO addresses VALUES (1, 'alice@a.test', 'Alice A'), (2, 'bob@b.test', NULL), \
            (3, 'carol@a.test', NULL), (4, 'dave@a.test', NULL), (5, 'news@a.test', NULL), (6, 'sender@a.test', NULL);
            INSERT INTO recipients VALUES (1, 1, 0, 0, 2), (2, 1, 1, 1, 3), (3, 2, 0, 0, 1);
            INSERT INTO subjects VALUES (1, 'Quarterly invoice'), (2, 'Lunch plans'), (3, 'Old promo'), \
            (4, 'Budget archive'), (5, 'Draft report'), (6, 'Secret draft elsewhere'), \
            (7, 'Newsletter'), (8, 'Mystery summary');
            INSERT INTO server_messages VALUES (1, 2, 0, 1, 0, 'srv-1'), (2, 0, 0, 0, 0, NULL);
            """
        )
        try execute(
            """
            INSERT INTO events VALUES (1, \(epoch("2026-03-01T10:00:00Z")), \(epoch("2026-03-01T11:00:00Z")), 'Office', 0, 'uid-1', 1);
            INSERT INTO messages (ROWID, mailbox, subject, sender, date_received, date_sent, display_date, read, flagged, \
            flag_color, flags, is_urgent, deleted, conversation_id, global_message_id, message_id, unsubscribe_type, size, \
            type, summary, remote_id, document_id, subject_prefix) VALUES \
            (1, 1, 1, 1, \(epoch("2026-01-15T09:00:00Z")), \(epoch("2026-01-15T08:00:00Z")), \(epoch("2026-01-15T09:00:00Z")), 0, 1, 1, 1040, 0, 0, 100, 1001, 'message-1@a.test', 7, 5000, 0, 501, 'srv-1', X'0123456789ABCDEF0123456789ABCDEF', 'Re:'), \
            (2, 5, 2, 2, \(epoch("2026-01-15T12:00:00Z")), \(epoch("2026-01-15T11:00:00Z")), \(epoch("2026-01-15T12:00:00Z")), 1, 1, 5, 17, 1, 0, 100, 1002, 'message-2@a.test', NULL, 2000, 0, NULL, NULL, NULL, NULL), \
            (3, 1, 3, 3, \(epoch("2026-01-16T09:00:00Z")), NULL, NULL, 0, 0, 0, 0, 0, 0, 200, 1003, 'message-3@a.test', NULL, 90000, 0, NULL, NULL, NULL, NULL), \
            (4, 2, 4, 4, \(epoch("2025-12-01T00:00:00Z")), NULL, NULL, 1, 0, 0, 1, 0, 0, 200, 1004, 'message-4@a.test', NULL, 4000, 0, NULL, NULL, NULL, NULL), \
            (5, 3, 5, 1, \(epoch("2026-01-17T09:00:00Z")), NULL, NULL, 1, 0, 0, 65, 0, 0, 300, 1005, 'message-5@a.test', NULL, 1000, 0, NULL, NULL, NULL, NULL), \
            (6, 1, 6, 1, \(epoch("2026-01-18T09:00:00Z")), NULL, NULL, 0, 0, 0, 64, 0, 0, 300, 1006, 'message-6@a.test', NULL, 1000, 0, NULL, NULL, NULL, NULL), \
            (7, 1, 7, 5, \(epoch("2026-01-19T09:00:00Z")), NULL, NULL, 0, 0, 0, 0, 0, 0, 400, 1007, 'message-7@a.test', NULL, 3000, 0, NULL, NULL, NULL, NULL), \
            (8, 1, 8, 2, \(epoch("2026-01-20T09:00:00Z")), NULL, NULL, 1, 0, 0, 1, 0, 0, 400, 1008, 'message-8@a.test', NULL, 3000, 0, NULL, NULL, NULL, NULL);
            INSERT INTO message_global_data VALUES \
            (1001, '<message-1@a.test>', 0, 1, 0, 3, 0, 42, NULL, NULL, NULL, NULL), \
            (1002, '<message-2@a.test>', 1, 4, 0, 3, 0, NULL, \(epoch("2026-02-01T09:00:00Z")), \(epoch("2026-02-03T09:00:00Z")), NULL, NULL), \
            (1003, '<message-3@a.test>', 3, 2, 1, 3, 0, NULL, NULL, NULL, NULL, NULL), \
            (1004, '<message-4@a.test>', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL), \
            (1005, '<message-5@a.test>', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL), \
            (1006, '<message-6@a.test>', 0, 0, 0, 3, 1, NULL, NULL, NULL, NULL, NULL), \
            (1007, '<message-7@a.test>', 2, 5, 0, 3, 0, NULL, NULL, NULL, NULL, NULL), \
            (1008, '<message-8@a.test>', 0, 1, 0, 3, 0, 43, NULL, NULL, NULL, NULL);
            """
        )
        let blob = try NSKeyedArchiver.archivedData(
            withRootObject: NSDictionary(dictionary: [
                "generatedSummary.topLine": "Top line",
                "generatedSummary.synopsis": "Synopsis text",
            ]),
            requiringSecureCoding: false
        )
        try insertBlob(id: 42, data: blob)
        try insertBlob(id: 43, data: Data([0x01, 0x02, 0x03]))
    }

    deinit {
        sqlite3_close(writer)
        try? FileManager.default.removeItem(at: root)
    }

    private func mbox(_ box: String) -> URL {
        // The account segment is the first folder under the version
        // directory that owns this box name in the fixture's flat layout:
        // boxes are created under ACCTA except the second INBOX (ACCTB),
        // which the message writer resolves by row.
        version.appendingPathComponent("\(Self.accountA)/\(box).mbox")
    }

    /// The mailbox each message row sits in.
    private let messageMailbox: [Int64: Int64] = [
        1: 1, 2: 5, 3: 1, 4: 2, 5: 3, 6: 1, 7: 1, 8: 1,
    ]

    private func mbox(rowID: Int64) -> URL {
        guard let mailboxID = messageMailbox[rowID], let folder = mailboxFolders[mailboxID] else {
            return mbox("INBOX")
        }
        return version.appendingPathComponent("\(folder.account)/\(folder.box).mbox")
    }

    /// Writes a message file at the one path both readers look in: under
    /// the store UUID folder, where Mail keeps it. (A second copy beside
    /// it would make Envelope's locator ambiguous and refuse the read.)
    func writeMessage(rowID: Int64, mime: String) throws {
        let payload = Data(mime.utf8)
        let trailer = "<plist version=\"1.0\"><dict><key>TrailerKey</key><string>trailer-value</string></dict></plist>"
        let data = Data("\(payload.count)\n".utf8) + payload + Data("\n\(trailer)\n".utf8)
        try data.write(
            to: mbox(rowID: rowID).appendingPathComponent("\(Self.storeUUID)/Data/Messages/\(rowID).emlx")
        )
    }

    /// Writes the Receipts mailbox's Info.plist, as Mail leaves one.
    func writeInfoPlist() throws {
        let url = mbox("Receipts").appendingPathComponent("Info.plist")
        let info: [String: Any] = ["MailboxID": NSNumber(value: 7), "MailboxName": "Receipts"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: url)
    }

    /// Builds a synthetic Accounts4.sqlite in the folder: a Gmail-labels
    /// IMAP account, an On My Mac account, and a parent/child pair whose
    /// child inherits name and addresses from its parent.
    func writeAccountsDB(at folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dbURL = folder.appendingPathComponent("Accounts4.sqlite")
        var connection: OpaquePointer?
        guard sqlite3_open(dbURL.path, &connection) == SQLITE_OK else {
            throw Failure(message: "Accounts4 could not be created.")
        }
        defer { sqlite3_close(connection) }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
        }
        try exec(
            """
            CREATE TABLE ZACCOUNTTYPE (Z_PK INTEGER PRIMARY KEY, ZIDENTIFIER VARCHAR);
            INSERT INTO ZACCOUNTTYPE VALUES (1, 'com.apple.account.IMAP'), (2, 'com.apple.account.OnMyDevice'), \
            (3, 'com.apple.account.AppleAccount'), (4, 'com.apple.account.Google');
            CREATE TABLE ZACCOUNT (Z_PK INTEGER PRIMARY KEY, ZACCOUNTTYPE INTEGER, ZPARENTACCOUNT INTEGER, \
            ZACCOUNTDESCRIPTION VARCHAR, ZIDENTIFIER VARCHAR, ZUSERNAME VARCHAR, ZDATACLASSPROPERTIES BLOB);
            CREATE TABLE ZACCOUNTPROPERTY (Z_PK INTEGER PRIMARY KEY, ZOWNER INTEGER, ZKEY VARCHAR, ZVALUE BLOB);
            INSERT INTO ZACCOUNT (Z_PK, ZACCOUNTTYPE, ZIDENTIFIER, ZACCOUNTDESCRIPTION, ZUSERNAME) \
            VALUES (1, 1, '\(Self.accountA)', 'Widget IMAP', 'sender@a.test'), \
            (2, 2, '\(Self.accountB)', 'On My Mac', NULL), \
            (3, 3, '\(Self.parentID)', 'iCloud', 'federico@icloud.test'), \
            (4, 1, '\(Self.childID)', NULL, NULL);
            UPDATE ZACCOUNT SET ZPARENTACCOUNT = 3 WHERE Z_PK = 4;
            """
        )
        func bindBlob(_ sql: String, _ blob: Data) throws {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            _ = blob.withUnsafeBytes { buffer in
                sqlite3_bind_blob(statement, 1, buffer.baseAddress, Int32(blob.count), transient)
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
        }
        func archive(_ object: Any) throws -> Data {
            try NSKeyedArchiver.archivedData(withRootObject: object, requiringSecureCoding: false)
        }
        let mailDict: NSDictionary = [
            "ShouldUseGmailLabelStores": NSNumber(value: true),
            "HasServerDefinedAllMailMailbox": NSNumber(value: true),
            "DraftsMailboxName": "Drafts",
            "SentMessagesMailboxName": "Sent Messages",
            "JunkMailboxName": "Junk",
            "TrashMailboxName": "Deleted Messages",
            "ArchiveMailboxName": "Archive",
        ]
        let mailProps: NSDictionary = ["com.apple.Dataclass.Mail": mailDict]
        try bindBlob(
            "UPDATE ZACCOUNT SET ZDATACLASSPROPERTIES = ? WHERE Z_PK = 1",
            archive(mailProps)
        )
        let localMailDict: NSDictionary = ["OutboxMailboxName": "Outbox"]
        let localProps: NSDictionary = ["com.apple.Dataclass.Mail": localMailDict]
        try bindBlob(
            "UPDATE ZACCOUNT SET ZDATACLASSPROPERTIES = ? WHERE Z_PK = 2",
            archive(localProps)
        )
        func insertProp(owner: Int64, key: String, value: Any) throws {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard
                sqlite3_prepare_v2(
                    connection,
                    "INSERT INTO ZACCOUNTPROPERTY (ZOWNER, ZKEY, ZVALUE) VALUES (?, ?, ?)",
                    -1,
                    &statement,
                    nil
                ) == SQLITE_OK
            else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
            sqlite3_bind_int64(statement, 1, owner)
            sqlite3_bind_text(
                statement,
                2,
                key,
                -1,
                unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            )
            let blob = try archive(value)
            _ = blob.withUnsafeBytes { buffer in
                sqlite3_bind_blob(
                    statement,
                    3,
                    buffer.baseAddress,
                    Int32(blob.count),
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                )
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
        }
        try insertProp(owner: 1, key: "IdentityEmailAddress", value: "sender@a.test")
        try insertProp(owner: 1, key: "EmailAliases", value: ["alias@a.test"] as NSArray)
        try insertProp(owner: 1, key: "Hostname", value: "imap.example.test")
        try insertProp(owner: 3, key: "ACPropertyFullName", value: "Federico Viticci")
        try insertProp(owner: 3, key: "primaryEmail", value: "federico@icloud.test")
        try insertProp(owner: 3, key: "appleIDAliases", value: ["fed@icloud.test"] as NSArray)
    }

    private func insertBlob(id: Int64, data: Data) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard
            sqlite3_prepare_v2(writer, "INSERT INTO generated_summaries VALUES (?, ?)", -1, &statement, nil)
                == SQLITE_OK
        else {
            throw Failure(message: "The summary blob could not be prepared.")
        }
        sqlite3_bind_int64(statement, 1, id)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = data.withUnsafeBytes { buffer in
            sqlite3_bind_blob(statement, 2, buffer.baseAddress, Int32(data.count), transient)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }
}

// MARK: - Run-command reads (engines#10, mail-misc)

/// A synthetic Mail folder for the run-command reads: businesses and
/// senders tables, an events table, a high-impact row, a scheduled
/// (send-later date) row and a Send Later mailbox row, plus minimal
/// variants whose index lacks the intelligence columns and tables.
/// No live Mail data is touched.
private final class MailMiscFixture {
    struct Failure: Error {
        let message: String
    }

    static let accountID = "2B3C4D5E-6F7A-4B8C-9D0E-1F2A3B4C5D6E"
    static let storeUUID = "8E7D6C5B-4A3B-42C1-0D9E-8F7A6B5C4D3E"

    let root: URL
    private var writer: OpaquePointer?

    var version: URL { root.appendingPathComponent("V10") }
    var inbox: URL { version.appendingPathComponent("\(Self.accountID)/INBOX.mbox") }

    init(intelColumns: Bool = true, sendLaterMailbox: Bool = true, intelTables: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mailData = version.appendingPathComponent("MailData")
        try FileManager.default.createDirectory(
            at: mailData.appendingPathComponent("Signatures"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: inbox.appendingPathComponent("Data/Messages"),
            withIntermediateDirectories: true
        )
        let accounts = [Self.accountID: ["AccountURL": "imap://alice%40a.test@imap.a.test"]]
        try PropertyListSerialization.data(fromPropertyList: accounts, format: .xml, options: 0)
            .write(to: mailData.appendingPathComponent("Signatures/AccountsMap.plist"))

        guard sqlite3_open(mailData.appendingPathComponent("Envelope Index").path, &writer) == SQLITE_OK else {
            throw Failure(message: "The index could not be created.")
        }
        func epoch(_ iso: String) -> Int {
            Int(MailFixture.date(iso).timeIntervalSince1970)
        }
        let sendLaterBox = sendLaterMailbox ? 3 : 2
        let properties =
            intelColumns
            ? "INSERT INTO properties VALUES ('UUID', '\(Self.storeUUID)'), ('version', '4'), ('minor_version', '2'), ('WriteTransactionGeneration', '77'), ('CategorizationVersion', '5'), ('feature2026_version', '2026'), ('last_write_framework_version', 'V10-framework');"
            : "INSERT INTO properties VALUES ('UUID', '\(Self.storeUUID)');"
        let globalColumns =
            intelColumns
            ? "model_high_impact INTEGER, generated_summary INTEGER, follow_up_start_date INTEGER, follow_up_end_date INTEGER, read_later_date INTEGER, send_later_date INTEGER"
            : "generated_summary INTEGER, follow_up_start_date INTEGER, follow_up_end_date INTEGER, read_later_date INTEGER"
        let globalRows =
            intelColumns
            ? """
            (1001, '<message-1@a.test>', 2, 5, 0, 3, 0, NULL, NULL, NULL, NULL, NULL), \
            (1002, '<message-2@a.test>', 0, 1, 0, 3, 1, NULL, NULL, NULL, NULL, NULL), \
            (1003, '<message-3@a.test>', 1, 4, 0, 3, 0, NULL, NULL, NULL, NULL, \(epoch("2026-01-20T09:00:00Z"))), \
            (1004, '<message-4@a.test>', 3, 2, 0, 3, 0, NULL, NULL, NULL, NULL, NULL), \
            (1005, '<message-5@a.test>', 3, 2, 1, 3, 1, NULL, NULL, NULL, NULL, NULL), \
            (1006, '<message-6@a.test>', NULL, NULL, NULL, NULL, 0, NULL, NULL, NULL, NULL, NULL);
            """
            : """
            (1001, '<message-1@a.test>', 2, 5, 0, 3, NULL, NULL, NULL, NULL), \
            (1002, '<message-2@a.test>', 0, 1, 0, 3, NULL, NULL, NULL, NULL), \
            (1003, '<message-3@a.test>', 1, 4, 0, 3, NULL, NULL, NULL, NULL), \
            (1004, '<message-4@a.test>', 3, 2, 0, 3, NULL, NULL, NULL, NULL), \
            (1005, '<message-5@a.test>', 3, 2, 1, 3, NULL, NULL, NULL, NULL), \
            (1006, '<message-6@a.test>', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
            """
        try execute(
            """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE properties (key TEXT, value TEXT);
            \(properties)
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT, total_count INTEGER, unread_count INTEGER, deleted_count INTEGER, unseen_count INTEGER);
            CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
            CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
            CREATE TABLE summaries (ROWID INTEGER PRIMARY KEY, summary TEXT);
            CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
            CREATE TABLE generated_summaries (ROWID INTEGER PRIMARY KEY, summary BLOB);
            CREATE TABLE attachments (ROWID INTEGER PRIMARY KEY, attachment_id TEXT, name TEXT, message INTEGER);
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, mailbox INTEGER, subject INTEGER, sender INTEGER, \
            date_received INTEGER, date_sent INTEGER, display_date INTEGER, read INTEGER, flagged INTEGER, flag_color INTEGER, \
            flags INTEGER, is_urgent INTEGER, deleted INTEGER, conversation_id INTEGER, global_message_id INTEGER, \
            message_id TEXT, unsubscribe_type INTEGER, size INTEGER, type INTEGER, summary INTEGER);
            CREATE TABLE message_global_data (ROWID INTEGER PRIMARY KEY, message_id_header TEXT, model_category INTEGER, \
            model_subcategory INTEGER, category_is_temporary INTEGER, category_model_version INTEGER, \(globalColumns));
            INSERT INTO mailboxes VALUES (1, 'imap://\(Self.accountID)/INBOX', 5, 1, 1, 1), (2, 'imap://\(Self.accountID)/Archive', 0, 0, 0, 0);
            INSERT INTO subjects VALUES (1, 'Quarterly budget'), (2, 'Important invoice'), (3, 'Scheduled note'), \
            (4, 'Queued message'), (5, 'Deleted urgent'), (6, 'Plain note');
            INSERT INTO addresses VALUES (1, 'alice@a.test', 'Alice A'), (2, 'bob@a.test', NULL), (3, 'alice2@a.test', 'Alice Two');
            INSERT INTO message_global_data VALUES \(globalRows)
            """
        )
        if sendLaterMailbox {
            try execute(
                "INSERT INTO mailboxes VALUES (3, 'imap://\(Self.accountID)/SendLater', 1, 0, 0, 0);"
            )
        }
        if intelTables {
            try execute(
                """
                CREATE TABLE businesses (ROWID INTEGER PRIMARY KEY, address_comment TEXT, domain TEXT, localized_brand_name TEXT, name TEXT, extra TEXT);
                INSERT INTO businesses VALUES (1, 'Acme Inc', 'acme.example', 'Acme', 'Acme Corporation', 'keep-me'), \
                (2, NULL, 'globex.example', NULL, 'Globex', NULL);
                CREATE TABLE senders (ROWID INTEGER PRIMARY KEY, bucket INTEGER, user_initiated INTEGER, contact_identifier TEXT);
                INSERT INTO senders VALUES (1, 2, 1, 'VIP-1'), (2, 0, 0, NULL);
                CREATE TABLE sender_addresses (sender INTEGER, address INTEGER);
                INSERT INTO sender_addresses VALUES (1, 1), (1, 3), (2, 2);
                CREATE TABLE events (message_id INTEGER, start_date INTEGER, end_date INTEGER, location TEXT, is_all_day INTEGER, ical_uid TEXT, is_response_requested INTEGER);
                INSERT INTO events VALUES (1, \(epoch("2026-03-01T10:00:00Z")), \(epoch("2026-03-01T11:00:00Z")), 'Office', 0, 'uid-1', 1);
                """
            )
        }
        try execute(
            """
            INSERT INTO messages (ROWID, mailbox, subject, sender, date_received, date_sent, display_date, read, flagged, \
            flag_color, flags, is_urgent, deleted, conversation_id, global_message_id, message_id, unsubscribe_type, size, type, summary) VALUES \
            (1, 1, 1, 1, \(epoch("2026-01-15T09:00:00Z")), \(epoch("2026-01-15T08:00:00Z")), \(epoch("2026-01-15T09:00:00Z")), 0, 0, NULL, 0, 0, 0, 100, 1001, 'message-1@a.test', NULL, 1000, 0, NULL), \
            (2, 1, 2, 2, \(epoch("2026-01-16T09:00:00Z")), NULL, NULL, 0, 0, NULL, 0, 0, 0, 200, 1002, 'message-2@a.test', NULL, 2000, 0, NULL), \
            (3, 1, 3, 1, \(epoch("2026-01-17T09:00:00Z")), NULL, NULL, 0, 0, NULL, 0, 0, 0, 300, 1003, 'message-3@a.test', NULL, 3000, 0, NULL), \
            (4, \(sendLaterBox), 4, 2, \(epoch("2026-01-18T09:00:00Z")), NULL, NULL, 0, 0, NULL, 0, 0, 0, 300, 1004, 'message-4@a.test', NULL, 4000, 0, NULL), \
            (5, 1, 5, 3, \(epoch("2026-01-19T09:00:00Z")), NULL, NULL, 0, 0, NULL, 0, 0, 1, 400, 1005, 'message-5@a.test', NULL, 5000, 0, NULL), \
            (6, 1, 6, 3, \(epoch("2026-01-14T09:00:00Z")), NULL, NULL, 1, 0, NULL, 0, 0, 0, 500, 1006, 'message-6@a.test', NULL, 6000, 0, NULL);
            """
        )
    }

    deinit {
        sqlite3_close(writer)
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes the `.emlx` file of an inbox message: a byte count, the MIME message, and a trailer plist.
    func writeMessage(rowID: Int64, mime: String) throws {
        let payload = Data(mime.utf8)
        let data = Data("\(payload.count)\n".utf8) + payload + Data("\n<plist version=\"1.0\"><dict/></plist>\n".utf8)
        try data.write(to: inbox.appendingPathComponent("Data/Messages/\(rowID).emlx"))
    }

    /// Writes a MailData property list.
    func writePlist(_ name: String, _ object: Any) throws {
        let url = version.appendingPathComponent("MailData/\(name)")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0).write(to: url)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }
}

/// Tests for the remaining Mail run-command reads (engines#10 mail-misc):
/// high-impact and send-later lists, businesses, senders, VIPs, flags,
/// the schema census, per-message events, and the body-scan path.
final class MailMiscTests: XCTestCase {
    private var fixture: MailMiscFixture!
    private var service: MailService!

    override func setUpWithError() throws {
        fixture = try MailMiscFixture()
        service = MailService(mailDirectoryURL: fixture.root)
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    // MARK: helpers

    private func call(
        _ tool: String,
        _ arguments: [String: Value] = [:],
        service: MailService? = nil
    ) async throws -> Value {
        let result = try await (service ?? self.service).call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }

    private func rowIDs(_ result: Value) -> [Int64] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue.flatMap(Envelope.Message.Identifier.init)?.rowID
        }
    }

    private func items(_ result: Value) -> [[String: Value]] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap(\.objectValue)
    }

    // MARK: high-impact and send-later

    func testHighImpactList() async throws {
        let result = try await call("mail_messages_high_impact")
        // Message 5 is high-impact but deleted, so it is not listed.
        XCTAssertEqual(rowIDs(result), [2])
        XCTAssertEqual(result.objectValue?["count"], .int(1))
        let row = try XCTUnwrap(items(result).first)
        XCTAssertEqual(row["highImpact"], .bool(true))
        XCTAssertEqual(row["primaryReason"], "category")
        XCTAssertEqual(row["category"]?.objectValue?["type"], .string("primary"))

        let threads = try await call("mail_messages_high_impact", ["threads": true])
        let thread = try XCTUnwrap(threads.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(thread["conversationId"], .int(200))
    }

    func testSendLaterListJoinsDateAndMailboxRows() async throws {
        let result = try await call("mail_messages_send_later")
        // Newest first: the Send Later mailbox row, then the dated row.
        XCTAssertEqual(rowIDs(result), [4, 3])
        XCTAssertEqual(result.objectValue?["count"], .int(2))
        XCTAssertNil(result.objectValue?["unavailable"])
    }

    func testSendLaterWithoutDateColumnListsMailboxRowsOnly() async throws {
        let noColumn = try MailMiscFixture(intelColumns: false, sendLaterMailbox: true, intelTables: false)
        let noColumnService = MailService(mailDirectoryURL: noColumn.root)
        let result = try await call("mail_messages_send_later", service: noColumnService)
        XCTAssertEqual(rowIDs(result), [4])
        let note = result.objectValue?["unavailable"]?.objectValue?["sendLaterDate"]?.stringValue
        XCTAssertTrue(note?.contains("send_later_date") ?? false, "note: \(String(describing: note))")
        withExtendedLifetime(noColumn) {}
    }

    func testHighImpactAndSendLaterRefuseOnMinimalStore() async throws {
        let minimal = try MailMiscFixture(intelColumns: false, sendLaterMailbox: false, intelTables: false)
        let minimalService = MailService(mailDirectoryURL: minimal.root)
        for (tool, needle) in [
            ("mail_messages_high_impact", "model_high_impact"),
            ("mail_messages_send_later", "send_later_date"),
        ] {
            do {
                _ = try await call(tool, service: minimalService)
                XCTFail("\(tool) must refuse on a schema without the column.")
            } catch {
                XCTAssertTrue(String(describing: error).contains(needle), "\(tool): \(error)")
            }
        }
        withExtendedLifetime(minimal) {}
    }

    // MARK: businesses and senders

    func testBusinessesListSearchAndPaging() async throws {
        let all = try await call("mail_businesses_list")
        XCTAssertEqual(all.objectValue?["count"], .int(2))
        XCTAssertEqual(items(all).compactMap { $0["id"] }, [.int(1), .int(2)])
        let first = try XCTUnwrap(items(all).first)
        XCTAssertEqual(first["domain"], "acme.example")
        XCTAssertEqual(first["name"], "Acme Corporation")
        XCTAssertEqual(first["localized_brand_name"], "Acme")
        XCTAssertEqual(first["extra"], "keep-me")
        let second = try XCTUnwrap(items(all).last)
        XCTAssertEqual(second["address_comment"], .null)
        XCTAssertEqual(second["localized_brand_name"], .null)

        let byDomain = try await call("mail_businesses_list", ["search": "ACME"])
        XCTAssertEqual(items(byDomain).compactMap { $0["id"] }, [.int(1)])
        let byRowID = try await call("mail_businesses_list", ["search": "2"])
        XCTAssertEqual(items(byRowID).compactMap { $0["id"] }, [.int(2)])
        let page = try await call("mail_businesses_list", ["limit": 1, "offset": 1])
        XCTAssertEqual(items(page).compactMap { $0["id"] }, [.int(2)])
        XCTAssertEqual(page.objectValue?["count"], .int(2))
    }

    func testSendersListSearchAndShape() async throws {
        let all = try await call("mail_senders_list")
        XCTAssertEqual(all.objectValue?["count"], .int(2))
        let first = try XCTUnwrap(items(all).first)
        XCTAssertEqual(first["id"], .int(1))
        XCTAssertEqual(first["bucket"], .int(2))
        XCTAssertEqual(first["userInitiated"], .int(1))
        XCTAssertEqual(first["contact_identifier"], "VIP-1")
        let second = try XCTUnwrap(items(all).last)
        XCTAssertEqual(second["bucket"], .int(0))
        XCTAssertEqual(second["userInitiated"], .int(0))
        XCTAssertEqual(second["contact_identifier"], .null)

        // Sender 1 matches through two addresses and a comment, once.
        let byAddress = try await call("mail_senders_list", ["search": "alice"])
        XCTAssertEqual(items(byAddress).compactMap { $0["id"] }, [.int(1)])
        XCTAssertEqual(byAddress.objectValue?["count"], .int(1))
        let byComment = try await call("mail_senders_list", ["search": "Alice Two"])
        XCTAssertEqual(items(byComment).compactMap { $0["id"] }, [.int(1)])
        let byOther = try await call("mail_senders_list", ["search": "bob@a.test"])
        XCTAssertEqual(items(byOther).compactMap { $0["id"] }, [.int(2)])
        let byContact = try await call("mail_senders_list", ["search": "VIP-1"])
        XCTAssertEqual(items(byContact).compactMap { $0["id"] }, [.int(1)])
    }

    func testBusinessesAndSendersRefuseWithoutTables() async throws {
        let minimal = try MailMiscFixture(intelColumns: false, sendLaterMailbox: false, intelTables: false)
        let minimalService = MailService(mailDirectoryURL: minimal.root)
        for (tool, needle) in [
            ("mail_businesses_list", "businesses"),
            ("mail_senders_list", "senders"),
        ] {
            do {
                _ = try await call(tool, service: minimalService)
                XCTFail("\(tool) must refuse without its table.")
            } catch {
                XCTAssertTrue(String(describing: error).contains(needle), "\(tool): \(error)")
            }
        }
        withExtendedLifetime(minimal) {}
    }

    // MARK: VIPs and flags plists

    func testVipsListTool() async throws {
        let vips: [String: Any] = [
            "data": [
                "alice@a.test": ["value": ["name": "Alice A", "tier": NSNumber(value: 2)]],
                "bob@a.test": ["value": "Bob B"],
            ]
        ]
        try fixture.writePlist(MailPlists.vipsName, vips)
        let mailboxes: [String: Any] = [
            "data": ["vipbox-1": ["value": ["MailboxUnreadCount": NSNumber(value: 4)]]]
        ]
        try fixture.writePlist(MailPlists.vipMailboxesName, mailboxes)

        let result = try await call("mail_vips_list")
        XCTAssertEqual(result.objectValue?["count"], .int(2))
        let entries = result.objectValue?["vips"]?.arrayValue?.compactMap(\.objectValue) ?? []
        XCTAssertEqual(entries.count, 2)
        let alice = try XCTUnwrap(entries.first { $0["email"] == .string("alice@a.test") })
        XCTAssertEqual(alice["key"], "alice@a.test")
        XCTAssertEqual(alice["name"], "Alice A")
        XCTAssertEqual(alice["raw"]?.objectValue?["tier"], .int(2))
        let bob = try XCTUnwrap(entries.first { $0["email"] == .string("bob@a.test") })
        XCTAssertEqual(bob["name"], "Bob B")
        let boxes = result.objectValue?["vipMailboxes"]?.arrayValue?.compactMap(\.objectValue) ?? []
        XCTAssertEqual(boxes.count, 1)
        XCTAssertEqual(boxes.first?["mailbox"], "vipbox-1")
        XCTAssertEqual(boxes.first?["unreadCount"], .int(4))
    }

    func testVipsAndFlagsPlistDecoders() {
        // List form: a mapping entry and a bare address string.
        let listed = MailPlists.vips(
            in: [
                ["email": "a@x.test", "name": "A"],
                "b@x.test",
            ] as [Any]
        )
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed[0].objectValue?["email"], .string("a@x.test"))
        XCTAssertEqual(listed[0].objectValue?["name"], .string("A"))
        XCTAssertEqual(listed[1].objectValue?["email"], .string("b@x.test"))
        XCTAssertEqual(listed[1].objectValue?["name"], .null)

        // Scalar VIP mailbox counts pass through as the unread count.
        let boxes = MailPlists.vipMailboxes(in: ["box": NSNumber(value: 3)])
        XCTAssertEqual(boxes.first?.objectValue?["unreadCount"], .int(3))

        // Flag mailboxes sort by numeric id, then key; scalars count.
        let flags = MailPlists.flagMailboxes(in: [
            "flag-2": ["MailboxUnreadCount": NSNumber(value: 5)],
            "flag-1": NSNumber(value: 3),
            "other": NSNumber(value: 7),
        ])
        XCTAssertEqual(flags.count, 3)
        XCTAssertEqual(flags[0].objectValue?["id"], .int(1))
        XCTAssertEqual(flags[0].objectValue?["unreadCount"], .int(3))
        XCTAssertEqual(flags[1].objectValue?["id"], .int(2))
        XCTAssertEqual(flags[2].objectValue?["id"], .null)
        XCTAssertEqual(flags[2].objectValue?["key"], "other")

        // Names attach from prefs only, by id; unnamed rows stay bare.
        let prefs: [String: Any] = ["FlagNames": ["1": "Important"]]
        let named = MailPlists.applyingFlagNames(flags, prefs: prefs)
        XCTAssertEqual(named[0].objectValue?["name"], "Important")
        XCTAssertEqual(named[0].objectValue?["nameSource"], "prefs")
        XCTAssertNil(named[2].objectValue?["name"])
        XCTAssertEqual(MailPlists.applyingFlagNames(flags, prefs: nil), flags)
    }

    func testFlagsListTool() async throws {
        let flags: [String: Any] = [
            "flag-2": ["MailboxUnreadCount": NSNumber(value: 5)],
            "flag-1": NSNumber(value: 3),
        ]
        try fixture.writePlist(MailPlists.flagMailboxesName, flags)
        let result = try await call("mail_flags_list")
        XCTAssertEqual(result.objectValue?["count"], .int(2))
        let rows = result.objectValue?["flags"]?.arrayValue?.compactMap(\.objectValue) ?? []
        XCTAssertEqual(rows.first?["id"], .int(1))
        XCTAssertEqual(rows.first?["unreadCount"], .int(3))
        XCTAssertEqual(rows.last?["id"], .int(2))
        XCTAssertEqual(rows.last?["unreadCount"], .int(5))
    }

    // MARK: schema census

    func testIndexSchemaCensus() async throws {
        let result = try await call("mail_index_schema")
        XCTAssertEqual(result.objectValue?["status"], "ok")
        let store = result.objectValue?["store"]?.objectValue
        XCTAssertEqual(store?["version"], "V10")
        XCTAssertEqual(store?["schema"], "4.2")
        XCTAssertEqual(store?["uuid"], .string(MailMiscFixture.storeUUID))
        XCTAssertEqual(store?["writeGeneration"], .int(77))
        XCTAssertEqual(store?["categorizationVersion"], .int(5))
        let tables = result.objectValue?["tables"]?.objectValue
        XCTAssertEqual(tables?["businesses"]?.objectValue?["count"], .int(2))
        XCTAssertEqual(tables?["messages"]?.objectValue?["count"], .int(6))
        XCTAssertEqual(tables?["events"]?.objectValue?["count"], .int(1))
        XCTAssertTrue(
            tables?["businesses"]?.objectValue?["columns"]?.arrayValue?.contains(.string("domain")) ?? false
        )
        XCTAssertNil(tables?["emails"]?.objectValue?["count"])
        let optional = result.objectValue?["optionalColumns"]?.objectValue
        XCTAssertEqual(optional?["message_global_data.model_high_impact"], .bool(true))
        XCTAssertEqual(optional?["message_global_data.send_later_date"], .bool(true))
        XCTAssertEqual(optional?["messages.is_urgent"], .bool(true))
        let features = result.objectValue?["features"]?.objectValue
        XCTAssertEqual(features?["highImpact"], .bool(true))
        XCTAssertEqual(features?["sendLater"], .bool(true))
        XCTAssertEqual(features?["events"], .bool(true))
        XCTAssertEqual(features?["bodyIndex"], .bool(false))
        XCTAssertEqual(features?["biome"], "absent")
        XCTAssertEqual(result.objectValue?["warnings"]?.arrayValue, [])

        let minimal = try MailMiscFixture(intelColumns: false, sendLaterMailbox: false, intelTables: false)
        let minimalService = MailService(mailDirectoryURL: minimal.root)
        let minimalResult = try await call("mail_index_schema", service: minimalService)
        XCTAssertEqual(minimalResult.objectValue?["store"]?.objectValue?["schema"], "unknown")
        XCTAssertEqual(
            minimalResult.objectValue?["optionalColumns"]?.objectValue?["message_global_data.model_high_impact"],
            .bool(false)
        )
        XCTAssertEqual(
            minimalResult.objectValue?["features"]?.objectValue?["highImpact"],
            .bool(false)
        )
        XCTAssertNil(minimalResult.objectValue?["tables"]?.objectValue?["businesses"])
        let warnings = minimalResult.objectValue?["warnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(warnings.contains("schema_version_unknown"), "warnings: \(warnings)")
        withExtendedLifetime(minimal) {}
    }

    // MARK: events

    func testMessagesEventsToolJoinsTableAndCalendarParts() async throws {
        let ics = [
            "BEGIN:VCALENDAR",
            "BEGIN:VEVENT",
            "UID:evt-9",
            "SUMMARY:Planning meeting ",
            " continued",
            "DTSTART;TZID=America/New_York:20260302T100000",
            "DTEND:20260302T110000",
            "LOCATION:Room 4",
            "END:VEVENT",
            "END:VCALENDAR",
        ].joined(separator: "\r\n")
        let mime = [
            "Message-ID: <message-1@a.test>",
            "From: alice@a.test",
            "To: bob@a.test",
            "Subject: Quarterly budget",
            "MIME-Version: 1.0",
            "Content-Type: multipart/mixed; boundary=b",
            "",
            "--b",
            "Content-Type: text/plain; charset=utf-8",
            "",
            "Hello there.",
            "--b",
            "Content-Type: text/calendar; charset=utf-8",
            "",
            ics,
            "--b--",
            "",
        ].joined(separator: "\r\n")
        try fixture.writeMessage(rowID: 1, mime: mime)

        let result = try await call("mail_messages_events", ["id": "1"])
        XCTAssertEqual(result.objectValue?["id"], .int(1))
        let events = result.objectValue?["events"]?.arrayValue?.compactMap(\.objectValue) ?? []
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first?["source"], "table")
        XCTAssertEqual(events.first?["uid"], "uid-1")
        XCTAssertEqual(events.first?["location"], "Office")
        XCTAssertEqual(events.first?["start"], "2026-03-01T10:00:00Z")
        XCTAssertEqual(events.last?["source"], "text/calendar")
        XCTAssertEqual(events.last?["uid"], "evt-9")
        XCTAssertEqual(events.last?["summary"], "Planning meeting continued")
        XCTAssertEqual(events.last?["start"], "20260302T100000")
        XCTAssertEqual(events.last?["end"], "20260302T110000")
        XCTAssertEqual(events.last?["location"], "Room 4")
        XCTAssertNil(result.objectValue?["status"])
    }

    func testMessagesEventsWithoutLocalFileIsPartial() async throws {
        let result = try await call("mail_messages_events", ["id": "6"])
        XCTAssertEqual(result.objectValue?["events"]?.arrayValue, [])
        XCTAssertEqual(result.objectValue?["status"], "partial")
        XCTAssertEqual(result.objectValue?["bodyAvailability"], "not_downloaded")
        let warnings = result.objectValue?["warnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(warnings.contains("emlx_missing"), "warnings: \(warnings)")
    }

    func testCalendarPayloadsAndVEventParsing() {
        let ics =
            "BEGIN:VEVENT\r\nUID:u1\r\nSUMMARY:One \r\n two\r\nDTSTART;TZID=X:20260101T000000\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nEND:VEVENT"
        let parts = [
            MailMimePart(
                partID: "1",
                contentType: "text/plain",
                filename: nil,
                size: 5,
                downloaded: true,
                isStub: false,
                encodedPayload: .inline(Data("hello".utf8)),
                isAttachment: false,
                charset: "utf-8"
            ),
            MailMimePart(
                partID: "2",
                contentType: "application/octet-stream",
                filename: "invite.ICS",
                size: ics.count,
                downloaded: true,
                isStub: false,
                encodedPayload: .inline(Data(ics.utf8)),
                isAttachment: true,
                charset: nil
            ),
            MailMimePart(
                partID: "3",
                contentType: "application/ics",
                filename: nil,
                size: ics.count,
                downloaded: true,
                isStub: false,
                encodedPayload: .inline(Data(ics.utf8)),
                isAttachment: false,
                charset: nil
            ),
        ]
        XCTAssertEqual(MailCalendarEvents.payloads(in: parts), [ics, ics])

        let events = MailCalendarEvents.parseVEvents(ics)
        XCTAssertEqual(events.count, 1)
        let event = events.first?.objectValue
        XCTAssertEqual(event?["source"], "text/calendar")
        XCTAssertEqual(event?["uid"], "u1")
        XCTAssertEqual(event?["summary"], "One two")
        XCTAssertEqual(event?["start"], "20260101T000000")
        XCTAssertEqual(event?["end"], .null)
        XCTAssertEqual(event?["description"], .null)
    }

    // MARK: body search scan path

    func testSearchBodyScanReportsScanPath() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@a.test>
                From: alice@a.test
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: text/plain; charset=utf-8

                The invoice total is SECRETWORD.
                """
        )
        let result = try await call("mail_messages_search", ["query": "SECRETWORD", "body": true])
        XCTAssertEqual(rowIDs(result), [1])
        let bodySearch = result.objectValue?["bodySearch"]?.objectValue
        XCTAssertEqual(bodySearch?["index"], "scan")
        // Six rows minus deleted message 5 are candidates.
        XCTAssertEqual(bodySearch?["scanned"], .int(5))
        XCTAssertEqual(bodySearch?["truncated"], .bool(false))
        let row = try XCTUnwrap(items(result).first)
        XCTAssertTrue(row["snippet"]?.stringValue?.contains("SECRETWORD") ?? false)
    }

    func testMailScriptSourceCompiles() {
        let script = NSAppleScript(source: MailScript.source)
        XCTAssertNotNil(script)
        var error: NSDictionary?
        let compiled = script?.compileAndReturnError(&error) ?? false
        XCTAssertTrue(compiled, "MailScript.source failed to compile: \(String(describing: error))")
    }

    func testLocalhostFileMailboxURLParsing() {
        let url = "file://localhost/Users/tester/Library/Mail/V10/LOCAL-ACCOUNT/Archive.mbox"
        XCTAssertEqual(MailAccountsDirectory.path(ofURL: url), "Archive")
    }
}
