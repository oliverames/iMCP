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
                MailStoreStats.MailboxRow(id: "V10:1", name: "INBOX", role: .inbox, indexedMessageCount: 3),
                MailStoreStats.MailboxRow(id: "V10:2", name: "Archive", role: .archive, indexedMessageCount: nil),
            ],
            accountCount: 1
        )
        XCTAssertEqual(value.objectValue?["indexedMessageCount"], .int(4))
        XCTAssertEqual(value.objectValue?["mailboxCount"], .int(2))
        XCTAssertEqual(value.objectValue?["accountCount"], .int(1))
        let mailboxes = value.objectValue?["mailboxes"]?.arrayValue
        XCTAssertEqual(mailboxes?.first?.objectValue?["role"], .string("inbox"))
        XCTAssertEqual(mailboxes?.last?.objectValue?["indexedMessageCount"], .null)
        XCTAssertTrue(
            value.objectValue?["unavailable"]?.objectValue?["flagged"]?.stringValue?.contains("Envelope") ?? false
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
        XCTAssertEqual(mailboxes.compactMap { $0.objectValue?["@id"]?.stringValue }, ["V10:2", "V10:1"])
        XCTAssertEqual(mailboxes.compactMap { $0.objectValue?["name"]?.stringValue }, ["Archive", "INBOX"])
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
        XCTAssertEqual(mailboxes[0].objectValue?["role"], .string("archive"))
        XCTAssertEqual(mailboxes[1].objectValue?["role"], .string("inbox"))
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
                    "index": .int(0), "name": .string("budget.csv"),
                    "encodingFormat": .string("text/csv"), "isStoredSeparately": .bool(false),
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

    func testAddressing() {
        XCTAssertEqual(MailAddressing.extract("Sender <sender@example.com>"), "sender@example.com")
        XCTAssertEqual(MailAddressing.extract("sender@example.com"), "sender@example.com")
        XCTAssertTrue(MailAddressing.equal("A <SENDER@example.com>", "sender@example.com"))
        XCTAssertTrue(MailAddressing.isValidAddress("Sender <a@b.example>"))
        XCTAssertFalse(MailAddressing.isValidAddress("not-an-address"))
        XCTAssertFalse(MailAddressing.isValidAddress("@example.com"))
        XCTAssertFalse(MailAddressing.isValidAddress("a@"))
        XCTAssertFalse(MailAddressing.isValidAddress("a@b.example\nBcc: x@y.example"))
        XCTAssertThrowsError(try MailAddressing.validated(["nope"], field: "to"))
    }

    // MARK: message writes over the fake runner

    func testFlagWriteHappyPathReadsBack() async throws {
        let runner = FakeMailRunner()
        runner.responses["listAccounts"] = [accountsFields()]
        runner.responses["messageRows"] = [candidateFields()]
        runner.responses["messageSource"] = [["Message-ID: <abc123@example.com>\nFrom: sender@example.com\n\nbody"]]
        runner.responses["applyToMessage"] = [["ok", "101", "Hello", "sender@example.com", "false", "true", "INBOX"]]

        let payload = try await changePayload(runner: runner, snapshots: [snapshot()], action: .setFlagged(true))
        let results = payload.objectValue?["results"]?.arrayValue
        XCTAssertEqual(payload.objectValue?["status"], .string("ok"))
        XCTAssertEqual(payload.objectValue?["changed"], .int(1))
        XCTAssertEqual(results?.first?.objectValue?["verified"], .bool(true))
        XCTAssertEqual(results?.first?.objectValue?["flagged"], .bool(true))
        XCTAssertEqual(runner.handlers, ["listAccounts", "messageRows", "messageSource", "applyToMessage"])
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
        runner.responses["messageSource"] = [["Message-ID: abc123@example.com\n\nbody"]]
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
        runner.responses["messageSource"] = [["Message-ID: abc123@example.com\n\nbody"]]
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
        runner.responses["messageSource"] = [["Message-ID: abc123@example.com\n\nbody"]]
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
        runner.responses["messageSource"] = [["Message-ID: <abc123@example.com>\nFrom: sender@example.com\n\nbody"]]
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
        runner.responses["messageSource"] = [["Message-ID: abc123@example.com\n\nbody"]]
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
        runner.responses["messageSource"] = [["Message-ID: abc123@example.com\n\nbody"]]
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
        ] {
            XCTAssertTrue(names.contains(expected), "missing \(expected)")
        }
        let writeNames = service.writeToolNames
        XCTAssertTrue(writeNames.contains("mail_messages_flag"))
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
}
