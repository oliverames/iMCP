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
}
