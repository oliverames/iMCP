import AppKit
import Foundation
import MCP
import SQLite3
import XCTest
import os

/// These tests read fixture text and databases that they build, and send no Apple events to Safari.
final class SafariTests: XCTestCase {
    /// A file in the shape that Safari's File > Export > Bookmarks writes.
    private let export = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <HTML>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <Title>Bookmarks</Title>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 FOLDED ADD_DATE="1700000000">Favorites</H3>
            <DL><p>
                <DT><A HREF="https://swift.org/" ADD_DATE="1700000100">Swift.org</A>
                <DT><H3 ADD_DATE="1700000200">News</H3>
                <DL><p>
                    <DT><A HREF="https://example.com/a?x=1&amp;y=2" ADD_DATE="1710000000">Tom &amp; Jerry&#39;s &#x41;</A>
                </DL><p>
            </DL><p>
            <DT><H3>Favorites 2</H3>
            <DL><p>
                <dt><a href='https://apple.com/' add_date=1720000000>Apple</a>
            </DL><p>
            <DT><A HREF="https://top.example/">Unfiled <b>bold</b> page</A>
            <DT><A ADD_DATE="1">No address</A>
            <DT><A HREF="https://untitled.example/"></A>
        </DL><p>
        </HTML>
        """

    private var snapshot: SafariBookmarksSnapshot {
        SafariBookmarksFile.parse(Data(export.utf8))
    }

    // MARK: - The file

    func testFoldersNestAndLinksKeepTheirFolders() {
        let bookmarks = snapshot.bookmarks
        XCTAssertEqual(
            bookmarks.map(\.title),
            ["Swift.org", "Tom & Jerry's A", "Apple", "Unfiled bold page", "https://untitled.example/"]
        )
        XCTAssertEqual(bookmarks.map(\.folderPath), ["Favorites", "Favorites/News", "Favorites 2", "", ""])
        XCTAssertEqual(snapshot.folderPaths, ["Favorites", "Favorites/News", "Favorites 2"])
    }

    func testAddressesDatesAndOddMarkupAreRead() {
        let bookmarks = snapshot.bookmarks
        XCTAssertEqual(bookmarks[1].url, "https://example.com/a?x=1&y=2")
        XCTAssertEqual(bookmarks[0].addedDate, Date(timeIntervalSince1970: 1_700_000_100))
        // Lowercase tags and bare attribute values.
        XCTAssertEqual(bookmarks[2].url, "https://apple.com/")
        XCTAssertEqual(bookmarks[2].addedDate, Date(timeIntervalSince1970: 1_720_000_000))
        XCTAssertNil(bookmarks[3].addedDate)
    }

    func testAFileWithNoLinksHasNoBookmarks() {
        XCTAssertTrue(SafariBookmarksFile.parse(Data("<html><body>nothing</body></html>".utf8)).bookmarks.isEmpty)
        XCTAssertTrue(SafariBookmarksFile.parse(Data()).bookmarks.isEmpty)
        // A tag that never closes ends the read without a crash.
        XCTAssertTrue(SafariBookmarksFile.parse(Data("<A HREF=\"https://x".utf8)).bookmarks.isEmpty)
    }

    func testEntitiesAreDecodedAndUnknownOnesKept() {
        XCTAssertEqual(SafariBookmarksFile.decodeEntities("a &amp; b &lt;c&gt; &quot;d&quot;"), "a & b <c> \"d\"")
        XCTAssertEqual(SafariBookmarksFile.decodeEntities("&#233;&#xe9;"), "éé")
        XCTAssertEqual(SafariBookmarksFile.decodeEntities("AT&T &bogus; &#xZZ; tail&"), "AT&T &bogus; &#xZZ; tail&")
    }

    // MARK: - Searching

    func testSearchWordsAllMustAppearInTitleAddressOrFolder() {
        func titles(_ text: String) -> [String] {
            SafariBookmarkQuery(text: text).run(on: snapshot).page.map(\.title)
        }
        XCTAssertEqual(titles("swift"), ["Swift.org"])
        XCTAssertEqual(titles("EXAMPLE news"), ["Tom & Jerry's A"])
        XCTAssertEqual(titles("jerry nonexistent"), [])
        XCTAssertEqual(titles("  "), snapshot.bookmarks.map(\.title))
    }

    func testFolderFilterIncludesSubfoldersButNotNeighbours() {
        func titles(_ folder: String) -> [String] {
            SafariBookmarkQuery(folder: folder).run(on: snapshot).page.map(\.title)
        }
        XCTAssertEqual(titles("Favorites"), ["Swift.org", "Tom & Jerry's A"])
        XCTAssertEqual(titles("favorites/news/"), ["Tom & Jerry's A"])
        XCTAssertEqual(titles("Favorites 2"), ["Apple"])
        XCTAssertEqual(titles("Fav"), [])
    }

    func testDateFiltersLeaveOutBookmarksWithoutADate() {
        let query = SafariBookmarkQuery(addedAfter: Date(timeIntervalSince1970: 1_705_000_000))
        XCTAssertEqual(query.run(on: snapshot).page.map(\.title), ["Tom & Jerry's A", "Apple"])
        let range = SafariBookmarkQuery(
            addedAfter: Date(timeIntervalSince1970: 1_700_000_000),
            addedBefore: Date(timeIntervalSince1970: 1_710_000_000)
        )
        XCTAssertEqual(range.run(on: snapshot).page.map(\.title), ["Swift.org"])
    }

    func testPagingReportsTheTotalBeforeTheLimit() {
        var query = SafariBookmarkQuery(limit: 2, offset: 1)
        var result = query.run(on: snapshot)
        XCTAssertEqual(result.total, 5)
        XCTAssertEqual(result.page.map(\.title), ["Tom & Jerry's A", "Apple"])
        query.offset = 9
        result = query.run(on: snapshot)
        XCTAssertEqual(result.total, 5)
        XCTAssertTrue(result.page.isEmpty)
    }

    func testBadPagingIsRefused() {
        XCTAssertThrowsError(try SafariBookmarkQuery(limit: 0).validated())
        XCTAssertThrowsError(try SafariBookmarkQuery(limit: 201).validated())
        XCTAssertThrowsError(try SafariBookmarkQuery(offset: -1).validated())
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertThrowsError(try SafariBookmarkQuery(addedAfter: day, addedBefore: day).validated())
        XCTAssertNoThrow(try SafariBookmarkQuery(limit: 200).validated())
    }

    func testDatesReadAsISOOrDateOnly() throws {
        XCTAssertEqual(SafariDates.parse("2026-01-02T03:04:05Z"), Date(timeIntervalSince1970: 1_767_323_045))
        XCTAssertNotNil(SafariDates.parse("2026-01-02T03:04:05.250Z"))
        XCTAssertEqual(
            SafariDates.parse("2026-01-02"),
            Calendar.current.date(from: DateComponents(year: 2026, month: 1, day: 2))
        )
        XCTAssertNil(SafariDates.parse("yesterday"))
    }

    // MARK: - Reading List

    private final class FakeRunner: SafariScriptRunning, @unchecked Sendable {
        let isRunning: Bool
        let result: NSAppleEventDescriptor
        let calls = OSAllocatedUnfairLock(initialState: [NSAppleScript.Subroutine]())

        init(isRunning: Bool, result: NSAppleEventDescriptor = .null()) {
            self.isRunning = isRunning
            self.result = result
        }

        func run(calling subroutine: NSAppleScript.Subroutine) async throws -> NSAppleEventDescriptor {
            guard isRunning else { throw SafariError.notRunning }
            calls.withLock { $0.append(subroutine) }
            return result
        }
    }

    func testOnlyWebAddressesAreAccepted() {
        for url in [
            "", "   ", "javascript:alert(1)", "file:///etc/passwd", "ftp://example.com/", "example.com",
            "https://", "http:///path", "https://exa mple.com",
            "https://example.com/" + String(repeating: "a", count: SafariReadingListItem.maximumURLLength),
        ] {
            XCTAssertThrowsError(try SafariReadingListItem(url: url, title: nil, previewText: nil), url)
        }
        XCTAssertNoThrow(
            try SafariReadingListItem(
                url: "HTTPS://Example.com/a b".replacingOccurrences(of: " ", with: "%20"),
                title: nil,
                previewText: nil
            )
        )
    }

    func testTitleAndPreviewHaveLimitsAndAreTrimmed() throws {
        let item = try SafariReadingListItem(url: " https://example.com/ ", title: "  Hello \n", previewText: nil)
        XCTAssertEqual(item.url, "https://example.com/")
        XCTAssertEqual(item.title, "Hello")
        XCTAssertEqual(item.previewText, "")
        XCTAssertThrowsError(
            try SafariReadingListItem(
                url: "https://example.com/",
                title: String(repeating: "t", count: SafariReadingListItem.maximumTitleLength + 1),
                previewText: nil
            )
        )
        XCTAssertThrowsError(
            try SafariReadingListItem(
                url: "https://example.com/",
                title: nil,
                previewText: String(repeating: "p", count: SafariReadingListItem.maximumPreviewLength + 1)
            )
        )
    }

    func testCallerTextReachesTheScriptOnlyAsAnArgument() async throws {
        let hostile = "x\" & (do shell script \"id\") & \""
        let runner = FakeRunner(isRunning: true)
        let result = try await SafariService.addToReadingList(
            ["url": "https://example.com/", "title": .string(hostile), "previewText": .string(hostile)],
            runner: runner
        )
        XCTAssertEqual(result, ["added": true, "url": "https://example.com/"])
        let call = try XCTUnwrap(runner.calls.withLock { $0.first })
        XCTAssertEqual(call.name, "addreadinglistitem")
        XCTAssertEqual(call.parameters, [.string("https://example.com/"), .string(hostile), .string(hostile)])
        XCTAssertFalse(SafariScripts.source.contains("do shell script"))
    }

    func testABadRequestSendsNothingAndASafariThatIsClosedIsNotStarted() async {
        let running = FakeRunner(isRunning: true)
        do {
            _ = try await SafariService.addToReadingList(["url": "javascript:alert(1)"], runner: running)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error is SafariError, "\(error)")
        }
        XCTAssertTrue(running.calls.withLock { $0.isEmpty })

        let closed = FakeRunner(isRunning: false)
        do {
            _ = try await SafariService.addToReadingList(["url": "https://example.com/"], runner: closed)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? SafariError, .notRunning)
        }
    }

    func testTheScriptCompilesWhereSafariIsInstalled() throws {
        guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: SafariScripts.bundleID) != nil else {
            throw XCTSkip("Safari isn't installed")
        }
        var errorInfo: NSDictionary?
        let script = try XCTUnwrap(NSAppleScript(source: SafariScripts.source))
        XCTAssertTrue(script.compileAndReturnError(&errorInfo), String(describing: errorInfo))
    }

    // MARK: - Writes

    func testTheWriteToolsAreExactlyTheOnesThatChangeSafari() {
        let tools = SafariService.shared.tools
        XCTAssertEqual(
            Set(tools.filter(\.isWrite).map(\.name)),
            ["safari_reading_list_add", "safari_open_url", "safari_close_tab", "safari_cloud_tabs_open"]
        )
        XCTAssertFalse(SafariService.shared.writesEnabledByDefault)
    }

    func testWriteToolsAreRefusedWhileTheSwitchIsOff() async throws {
        let suite = "SafariTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = SafariService.shared
        XCTAssertFalse(service.areWritesEnabled(defaults: defaults))
        for tool in service.tools where tool.isWrite {
            do {
                _ = try await ToolCallApproval.execute(
                    tool: tool,
                    in: service,
                    arguments: ["url": "https://example.com/", "device": "x", "windowID": 1, "tabIndex": 1],
                    clientName: nil,
                    defaults: defaults
                )
                XCTFail("\(tool.name) ran while writes were off")
            } catch {
                XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: tool.name))
            }
        }
        XCTAssertFalse(service.listedTools(defaults: defaults).contains(where: \.isWrite))
    }

    // MARK: - Tabs on this Mac

    private func tabEntry(_ window: Int32, _ id: Int32, _ tab: Int32, _ current: Bool, _ title: String, _ url: String)
        -> NSAppleEventDescriptor
    {
        let entry = NSAppleEventDescriptor.list()
        entry.insert(NSAppleEventDescriptor(int32: window), at: 1)
        entry.insert(NSAppleEventDescriptor(int32: id), at: 2)
        entry.insert(NSAppleEventDescriptor(int32: tab), at: 3)
        entry.insert(NSAppleEventDescriptor(boolean: current), at: 4)
        entry.insert(NSAppleEventDescriptor(string: title), at: 5)
        entry.insert(NSAppleEventDescriptor(string: url), at: 6)
        return entry
    }

    func testTabsAreGroupedByWindowAndOddEntriesSkipped() async throws {
        let list = NSAppleEventDescriptor.list()
        list.insert(tabEntry(1, 501, 1, false, "Swift", "https://swift.org/"), at: 1)
        list.insert(tabEntry(1, 501, 2, true, "Apple", "https://apple.com/"), at: 2)
        list.insert(NSAppleEventDescriptor(string: "not a tab"), at: 3)
        list.insert(tabEntry(2, 777, 1, true, "", ""), at: 4)

        let tabs = SafariTab.list(from: list)
        XCTAssertEqual(tabs.map(\.windowID), [501, 501, 777])
        XCTAssertEqual(tabs.map(\.isCurrent), [false, true, true])

        let value = try await SafariService.listTabs(runner: FakeRunner(isRunning: true, result: list))
        let windows = try XCTUnwrap(value.objectValue?["windows"]?.arrayValue)
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].objectValue?["tabs"]?.arrayValue?.count, 2)
        XCTAssertEqual(value.objectValue?["numberOfTabs"], 3)
    }

    func testClosingATabNamesItsAddressAndOpeningChecksAddresses() async throws {
        let runner = FakeRunner(isRunning: true, result: NSAppleEventDescriptor(int32: 9))
        _ = try await SafariService.closeTab(
            ["windowID": 501, "tabIndex": 2, "url": "https://apple.com/"],
            runner: runner
        )
        let close = try XCTUnwrap(runner.calls.withLock { $0.last })
        XCTAssertEqual(close, SafariScripts.closeTab(windowID: 501, tabIndex: 2, expectedURL: "https://apple.com/"))

        do {
            _ = try await SafariService.closeTab(["windowID": 501, "tabIndex": 2], runner: runner)
            XCTFail("a close without the tab's address must be refused")
        } catch {
            XCTAssertTrue(error is SafariError)
        }

        let opened = try await SafariService.openURL(["url": "https://swift.org/", "newWindow": true], runner: runner)
        XCTAssertEqual(opened.objectValue?["windowID"], 9)
        XCTAssertEqual(
            runner.calls.withLock { $0.last },
            SafariScripts.openURLs(["https://swift.org/"], inNewWindow: true)
        )

        do {
            _ = try await SafariService.openURL(["url": "file:///etc/passwd"], runner: runner)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error is SafariError)
        }
        XCTAssertEqual(runner.calls.withLock { $0.count }, 2)
    }

    // MARK: - Safari's files

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SafariTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// Builds a database in a temporary folder, the way Safari keeps one open:
    /// in WAL mode, still open, and not checkpointed, so the rows are only in the log
    /// and a copy without its log would have none.
    private func database(_ name: String, _ sql: String) throws -> URL {
        let url = try temporaryFolder().appending(path: name)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        addTeardownBlock { sqlite3_close(connection) }
        XCTAssertEqual(
            sqlite3_exec(connection, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;", nil, nil, nil),
            SQLITE_OK
        )
        XCTAssertEqual(
            sqlite3_exec(connection, sql, nil, nil, nil),
            SQLITE_OK,
            String(cString: sqlite3_errmsg(connection))
        )
        return url
    }

    func testBookmarksPlistGivesFoldersBookmarksAndTheReadingList() throws {
        let added = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let plist: [String: Any] = [
            "WebBookmarkType": "WebBookmarkTypeList",
            "Children": [
                ["WebBookmarkType": "WebBookmarkTypeProxy", "Title": "History"],
                [
                    "WebBookmarkType": "WebBookmarkTypeList", "Title": "BookmarksBar",
                    "Children": [
                        [
                            "WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://swift.org/",
                            "URIDictionary": ["title": "Swift"],
                        ],
                        [
                            "WebBookmarkType": "WebBookmarkTypeList", "Title": "News",
                            "Children": [
                                ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://example.com/"]
                            ],
                        ],
                    ],
                ],
                [
                    "WebBookmarkType": "WebBookmarkTypeList", "Title": "com.apple.ReadingList",
                    "Children": [
                        [
                            "WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://read.example/",
                            "URIDictionary": ["title": "Later"],
                            "ReadingList": ["DateAdded": added, "PreviewText": " First lines "],
                        ],
                        [
                            "WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://seen.example/",
                            "ReadingList": ["DateAdded": added, "DateLastViewed": added],
                        ],
                    ],
                ],
                ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": " "],
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let library = try SafariBookmarksPlist.parse(data)

        XCTAssertEqual(library.bookmarks.bookmarks.map(\.title), ["Swift", "https://example.com/"])
        XCTAssertEqual(library.bookmarks.bookmarks.map(\.folderPath), ["Favorites", "Favorites/News"])
        XCTAssertEqual(library.bookmarks.folderPaths, ["Favorites", "Favorites/News"])
        XCTAssertEqual(library.readingList.map(\.title), ["Later", "https://seen.example/"])
        XCTAssertEqual(library.readingList.map(\.isUnread), [true, false])
        XCTAssertEqual(library.readingList[0].previewText, "First lines")
        XCTAssertEqual(library.readingList[0].addedDate, added)

        XCTAssertThrowsError(try SafariBookmarksPlist.parse(Data("not a plist".utf8)))
    }

    func testCloudTabsAreReadFromACopyWithItsLogInDeviceOrder() throws {
        let url = try database(
            "CloudTabs.db",
            """
            CREATE TABLE cloud_tab_devices (device_uuid TEXT PRIMARY KEY, device_name TEXT,
                                            device_type_identifier TEXT, last_modified REAL);
            CREATE TABLE cloud_tabs (tab_uuid TEXT PRIMARY KEY, device_uuid TEXT, position BLOB, title TEXT,
                                     url TEXT, is_pinned INTEGER, is_showing_reader INTEGER);
            INSERT INTO cloud_tab_devices VALUES ('D2', 'Chickadee', 'com.apple.iphone-duo-2', 700000000),
              ('D1', 'iPad', NULL, NULL), ('D3', 'MacBook Pro', 'com.apple.macbookpro-14-2023-silver', 0);
            INSERT INTO cloud_tabs VALUES
              ('T2', 'D2', CAST('{"sortValues":[{"sortValue":2}]}' AS BLOB), 'Second', 'https://two.example/', 0, 1),
              ('T1', 'D2', CAST('{"sortValues":[{"sortValue":1}]}' AS BLOB), '', 'https://one.example/', 1, 0),
              ('T3', 'D1', NULL, 'Pad', 'https://pad.example/', 0, 0),
              ('T4', 'D1', NULL, 'Blank', '', 0, 0);
            """
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + "-wal"))

        let devices = try SafariDatabase.withCopy(of: url, SafariCloudTabs.read)
        XCTAssertEqual(devices.map(\.name), ["Chickadee", "iPad", "MacBook Pro"])
        XCTAssertEqual(devices.map { $0.isThisMac(computerName: "macbook pro") }, [false, false, true])
        let listed = try SafariService.cloudTabsValue(
            devices,
            device: nil,
            query: nil,
            includeThisMac: false,
            computerName: "MacBook Pro"
        )
        XCTAssertEqual(listed.objectValue?["devices"]?.arrayValue?.count, 2)
        XCTAssertEqual(devices[0].tabs.map(\.id), ["T1", "T2"])
        XCTAssertEqual(devices[0].tabs[0].title, "https://one.example/")
        XCTAssertTrue(devices[0].tabs[0].isPinned)
        XCTAssertTrue(devices[0].tabs[1].isShowingReader)
        XCTAssertEqual(devices[0].lastModified, Date(timeIntervalSinceReferenceDate: 700_000_000))
        XCTAssertEqual(devices[1].tabs.map(\.url), ["https://pad.example/"])
    }

    func testTabPositionsAreReadFromSafarisCompressedJSON() throws {
        // A position as Safari 26 stores it: zlib (header 78 DA) around the JSON.
        let json = Data(#"{"sortValues":[{"changeID":0,"sortValue":37360,"deviceIdentifier":"C0B6"}]}"#.utf8)
        let deflated = try (json as NSData).compressed(using: .zlib) as Data
        var zlib = Data([0x78, 0xDA])
        zlib.append(deflated)
        zlib.append(contentsOf: [0, 0, 0, 0])
        XCTAssertEqual(SafariCloudTabs.position(of: .blob(zlib)), 37_360)
        XCTAssertEqual(SafariCloudTabs.position(of: .blob(json)), 37_360)
        XCTAssertNil(SafariCloudTabs.position(of: .blob(Data("x".utf8))))
    }

    func testOpeningCloudTabsChecksTheDeviceAndTabIds() async throws {
        let devices = [
            SafariCloudDevice(
                id: "D2",
                name: "Chickadee",
                typeIdentifier: "com.apple.iphone-duo-2",
                lastModified: nil,
                tabs: [
                    SafariCloudTab(
                        id: "T1",
                        title: "One",
                        url: "https://one.example/",
                        isPinned: false,
                        isShowingReader: false
                    ),
                    SafariCloudTab(id: "T2", title: "Note", url: "notes://x", isPinned: false, isShowingReader: false),
                ]
            )
        ]
        let runner = FakeRunner(isRunning: true, result: NSAppleEventDescriptor(int32: 4))
        let result = try await SafariService.openCloudTabs(["device": "chickadee"], devices: devices, runner: runner)
        XCTAssertEqual(result.objectValue?["opened"], 1)
        XCTAssertEqual(result.objectValue?["skipped"], ["notes://x"])
        XCTAssertEqual(
            runner.calls.withLock { $0.last },
            SafariScripts.openURLs(["https://one.example/"], inNewWindow: true)
        )

        for arguments: [String: Value] in [["device": "Toaster"], ["device": "D2", "tabIds": ["T9"]]] {
            do {
                _ = try await SafariService.openCloudTabs(arguments, devices: devices, runner: runner)
                XCTFail("expected a refusal for \(arguments)")
            } catch {
                XCTAssertTrue(error is SafariError)
            }
        }
        XCTAssertEqual(runner.calls.withLock { $0.count }, 1)
    }

    func testHistoryGroupsVisitsByPageNewestFirst() throws {
        let url = try database(
            "History.db",
            """
            CREATE TABLE history_items (id INTEGER PRIMARY KEY, url TEXT, visit_count INTEGER);
            CREATE TABLE history_visits (id INTEGER PRIMARY KEY, history_item INTEGER, visit_time REAL, title TEXT);
            INSERT INTO history_items VALUES (1, 'https://swift.org/blog', 3), (2, 'https://apple.com/', 1);
            INSERT INTO history_visits VALUES
              (1, 1, 100, 'Old title'), (2, 1, 300, 'Swift Blog'), (3, 1, 400, NULL),
              (4, 2, 200, 'Apple');
            """
        )
        try SafariDatabase.withCopy(of: url) { database in
            var query = SafariHistoryQuery()
            var (page, total) = try query.run(on: database)
            XCTAssertEqual(total, 2)
            XCTAssertEqual(page.map(\.url), ["https://swift.org/blog", "https://apple.com/"])
            XCTAssertEqual(page[0].title, "Swift Blog")
            XCTAssertEqual(page[0].lastVisited, Date(timeIntervalSinceReferenceDate: 400))
            XCTAssertEqual(page[0].visitCount, 3)

            query.text = "swift BLOG"
            (page, total) = try query.run(on: database)
            XCTAssertEqual(page.map(\.url), ["https://swift.org/blog"])

            query.text = nil
            query.before = Date(timeIntervalSinceReferenceDate: 250)
            (page, total) = try query.run(on: database)
            XCTAssertEqual(page.map(\.url), ["https://apple.com/", "https://swift.org/blog"])
            XCTAssertEqual(page[1].lastVisited, Date(timeIntervalSinceReferenceDate: 100))

            query.before = nil
            query.limit = 1
            query.offset = 1
            (page, total) = try query.run(on: database)
            XCTAssertEqual(total, 2)
            XCTAssertEqual(page.map(\.url), ["https://apple.com/"])
        }
    }
}
