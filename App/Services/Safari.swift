import AppKit
import Foundation
import MCP
import OSLog
import UniformTypeIdentifiers

private let log = Logger.service("safari")
private let exportBookmarkKey = "me.mattt.iMCP.safariBookmarksExportBookmark"

/// Runs a handler of the fixed Safari script.
///
/// The Safari service uses Safari through `NSAppleScript`;
/// tests use a stand-in that sends nothing.
protocol SafariScriptRunning: Sendable {
    /// Whether Safari is open. A script would start it otherwise, which iMCP never does.
    var isRunning: Bool { get }

    @discardableResult
    func run(calling subroutine: NSAppleScript.Subroutine) async throws -> NSAppleEventDescriptor
}

/// Runs the script in Safari, which asks the person to allow it the first time.
struct AppleSafariRunner: SafariScriptRunning {
    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: SafariScripts.bundleID).isEmpty
    }

    @discardableResult
    func run(calling subroutine: NSAppleScript.Subroutine) async throws -> NSAppleEventDescriptor {
        guard isRunning else { throw SafariError.notRunning }
        do {
            return try await NSAppleScript.execute(SafariScripts.source, calling: subroutine)
        } catch let error as NSAppleScript.ExecutionError {
            if error.number == Int(errAEEventNotPermitted) { throw SafariError.automationDenied }
            if error.number == SafariScripts.tabChangedErrorNumber { throw SafariError.tabChanged(error.message) }
            if error.number == Int(errAENoSuchObject) { throw SafariError.noSuchTab }
            log.error("Safari script failed: \(error.message)")
            throw SafariError.scriptFailed(error.message)
        }
    }
}

/// Reads Safari's tabs, iCloud Tabs, bookmarks, Reading List, and History,
/// and opens and closes tabs and adds to the Reading List.
///
/// Tabs on this Mac go through Safari's scripting interface, which needs Automation permission.
/// Bookmarks, the Reading List, History, and iCloud Tabs have no scripting interface,
/// so iMCP reads the files that Safari keeps them in, which needs Full Disk Access
/// (see `SafariLibrary.swift`).
/// When iMCP can't read the bookmarks file, the bookmark tools read a file
/// that the person exported with Safari's File > Export > Bookmarks instead.
/// Nothing can change or remove a bookmark, or move one between folders.
final class SafariService: NSObject, Service {
    static let shared = SafariService()

    /// The write tools start off until the person turns on "Allow tools that make changes".
    var writesEnabledByDefault: Bool { false }

    /// Asks for an exported bookmarks file when iMCP can't read Safari's own and none is chosen yet.
    ///
    /// The other tools need no file, so a canceled or unreadable choice leaves the service on.
    func activate() async throws {
        guard !Task.isCancelled else { return }
        if (try? await Self.readLibrary()) != nil { return }
        if (try? resolveExportURL()) != nil { return }
        guard let url = await showFilePicker() else { return }
        do {
            try Self.withAccess(url) { url in
                _ = try Self.snapshot(of: url)
                try storeBookmark(for: url)
            }
        } catch {
            log.error("The exported bookmarks file was not usable: \(error.localizedDescription)")
            await showAlert(
                title: "That file has no bookmarks",
                message:
                    "Choose the file that Safari writes with File > Export > Bookmarks. The other Safari tools still work."
            )
        }
    }

    var tools: [Tool] {
        // An explicit return keeps the protocol's result builder from rewriting the array.
        return [
            Tool(
                name: "safari_tabs_list",
                description:
                    "List the tabs open in Safari on this Mac, window by window, front window first, with each tab's title, address, position, and whether it is its window's current tab. Safari's scripting interface doesn't say which windows use Private Browsing, so private windows can't be told apart. Safari must be open; iMCP+ doesn't start it. Pass windowID, tabIndex, and url to safari_close_tab to close a tab.",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(
                    title: "List Open Safari Tabs",
                    readOnlyHint: true,
                    openWorldHint: false
                )
            ) { _ in
                try await Self.listTabs(runner: AppleSafariRunner())
            },

            Tool(
                name: "safari_cloud_tabs",
                description:
                    "List the tabs that Safari has open on the person's other devices, from iCloud Tabs, device by device, with each tab's title and address. A device that has no tabs open is listed with none. Devices sync their tabs through iCloud, so a device's list can be a little behind. This Mac's own entry is left out unless includeThisMac is true; safari_tabs_list reads this Mac's tabs directly. Reading iCloud Tabs needs Full Disk Access for iMCP+. Pass a device's id and tab ids to safari_cloud_tabs_open to open them on this Mac.",
                inputSchema: .object(
                    properties: [
                        "device": .string(
                            description: "Only this device, by its name or id (case-insensitive)"
                        ),
                        "query": .string(
                            description:
                                "Words to look for in each tab's title and address. Every word must appear (case-insensitive)"
                        ),
                        "includeThisMac": .boolean(
                            description: "Also list the entry that this Mac publishes to iCloud Tabs",
                            default: false
                        ),
                    ],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "List iCloud Tabs",
                    readOnlyHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                let devices = try await Self.readCloudTabs()
                return try Self.cloudTabsValue(
                    devices,
                    device: try Self.string("device", in: arguments),
                    query: try Self.string("query", in: arguments),
                    includeThisMac: try Self.bool("includeThisMac", in: arguments) ?? false,
                    computerName: SafariCloudDevice.computerName
                )
            },

            Tool(
                name: "safari_bookmarks_search",
                description:
                    "Search Safari's bookmarks, in Safari's order. iMCP+ reads them from Safari when it has Full Disk Access, and otherwise from a file exported with Safari's File > Export > Bookmarks; the result's source says which, and when the file last changed. Bookmarks read from Safari often have no added date. Filters combine with AND. To get the next page, pass nextOffset as offset. Bookmarks can't be changed or removed through iMCP+.",
                inputSchema: .object(
                    properties: [
                        "query": .string(
                            description:
                                "Words to look for in the bookmark's title, address, and folder. Every word must appear (case-insensitive)"
                        ),
                        "folder": .string(
                            description:
                                "Only bookmarks in this folder and its subfolders, written as Parent/Child, as safari_bookmark_folders lists them"
                        ),
                        "addedAfter": .string(
                            description:
                                "Only bookmarks added at or after this ISO 8601 date or date and time. Bookmarks that have no added date don't match. A date alone means midnight in the local time zone",
                            format: .dateTime
                        ),
                        "addedBefore": .string(
                            description:
                                "Only bookmarks added before this ISO 8601 date or date and time. Bookmarks that have no added date don't match",
                            format: .dateTime
                        ),
                        "limit": .integer(
                            description: "Maximum bookmarks to return",
                            default: .int(SafariBookmarkQuery.defaultLimit),
                            minimum: 1,
                            maximum: SafariBookmarkQuery.maximumLimit
                        ),
                        "offset": .integer(
                            description: "Number of matching bookmarks to skip",
                            default: .int(0),
                            minimum: 0
                        ),
                    ],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Search Safari Bookmarks",
                    readOnlyHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                var query = SafariBookmarkQuery()
                query.text = try Self.string("query", in: arguments)
                query.folder = try Self.string("folder", in: arguments)
                query.addedAfter = try Self.date("addedAfter", in: arguments)
                query.addedBefore = try Self.date("addedBefore", in: arguments)
                if let limit = try Self.integer("limit", in: arguments) { query.limit = limit }
                if let offset = try Self.integer("offset", in: arguments) { query.offset = offset }
                query = try query.validated()

                let (snapshot, source) = try await self.loadBookmarks()
                let (page, total) = query.run(on: snapshot)
                let next = query.offset + page.count
                return [
                    "@context": "https://schema.org",
                    "@type": "ItemList",
                    "name": "Safari Bookmarks",
                    "source": source,
                    "numberOfItems": .int(total),
                    "nextOffset": next < total ? .int(next) : .null,
                    "itemListElement": .array(page.map(Self.value(of:))),
                ] as Value
            },

            Tool(
                name: "safari_bookmark_folders",
                description:
                    "List Safari's bookmark folders, as paths such as Favorites/News, with the number of bookmarks directly in each. iMCP+ reads them from Safari when it has Full Disk Access, and otherwise from an exported bookmarks file. Use a path as the folder of safari_bookmarks_search.",
                inputSchema: .object(
                    properties: [:],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "List Safari Bookmark Folders",
                    readOnlyHint: true,
                    openWorldHint: false
                )
            ) { _ in
                let (snapshot, source) = try await self.loadBookmarks()
                var counts: [String: Int] = [:]
                for bookmark in snapshot.bookmarks { counts[bookmark.folderPath, default: 0] += 1 }
                return [
                    "source": source,
                    "folders": .array(
                        snapshot.folderPaths.map { ["path": .string($0), "bookmarks": .int(counts[$0] ?? 0)] }
                    ),
                    "unfiledBookmarks": .int(counts[""] ?? 0),
                ] as Value
            },

            Tool(
                name: "safari_reading_list",
                description:
                    "List the pages in Safari's Reading List, in Safari's order, with when each was added and whether it is unread. Reading it needs Full Disk Access for iMCP+. To get the next page, pass nextOffset as offset.",
                inputSchema: .object(
                    properties: [
                        "query": .string(
                            description:
                                "Words to look for in the item's title, address, and preview. Every word must appear (case-insensitive)"
                        ),
                        "unreadOnly": .boolean(
                            description: "Only items that haven't been opened from the Reading List",
                            default: false
                        ),
                        "limit": .integer(
                            description: "Maximum items to return",
                            default: .int(SafariBookmarkQuery.defaultLimit),
                            minimum: 1,
                            maximum: SafariBookmarkQuery.maximumLimit
                        ),
                        "offset": .integer(
                            description: "Number of matching items to skip",
                            default: .int(0),
                            minimum: 0
                        ),
                    ],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "List Reading List",
                    readOnlyHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                let library = try await Self.readLibrary()
                return try Self.readingListValue(library.readingList, arguments: arguments)
            },

            Tool(
                name: "safari_history_search",
                description:
                    "Search Safari's History on this Mac, most recently visited first. Each page appears once, with its title, its latest visit in the range, and how many times it was visited in all. Reading History needs Full Disk Access for iMCP+. Filters combine with AND. To get the next page, pass nextOffset as offset.",
                inputSchema: .object(
                    properties: [
                        "query": .string(
                            description:
                                "Words to look for in the page's address and title. Every word must appear (case-insensitive)"
                        ),
                        "after": .string(
                            description:
                                "Only visits at or after this ISO 8601 date or date and time. A date alone means midnight in the local time zone",
                            format: .dateTime
                        ),
                        "before": .string(
                            description: "Only visits before this ISO 8601 date or date and time",
                            format: .dateTime
                        ),
                        "limit": .integer(
                            description: "Maximum pages to return",
                            default: .int(SafariHistoryQuery.defaultLimit),
                            minimum: 1,
                            maximum: SafariHistoryQuery.maximumLimit
                        ),
                        "offset": .integer(
                            description: "Number of matching pages to skip",
                            default: .int(0),
                            minimum: 0
                        ),
                    ],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Search Safari History",
                    readOnlyHint: true,
                    openWorldHint: false
                )
            ) { arguments in
                var query = SafariHistoryQuery()
                query.text = try Self.string("query", in: arguments)
                query.after = try Self.date("after", in: arguments)
                query.before = try Self.date("before", in: arguments)
                if let limit = try Self.integer("limit", in: arguments) { query.limit = limit }
                if let offset = try Self.integer("offset", in: arguments) { query.offset = offset }
                query = try query.validated()
                let (page, total) = try await Self.searchHistory(query)
                let next = query.offset + page.count
                return [
                    "numberOfItems": .int(total),
                    "nextOffset": next < total ? .int(next) : .null,
                    "pages": .array(page.map(Self.value(of:))),
                ] as Value
            },

            Tool(
                name: "safari_reading_list_add",
                description:
                    "Add a web page to Safari's Reading List. Only http and https addresses are accepted. Safari must be open, and iMCP+ doesn't start it. Allowed only while \"Allow tools that make changes\" is on in iMCP+'s Safari settings.",
                inputSchema: .object(
                    properties: [
                        "url": .string(
                            description:
                                "The page's address, starting with http:// or https://, up to \(SafariReadingListItem.maximumURLLength) characters"
                        ),
                        "title": .string(
                            description:
                                "A title for the item. Leave it out to let Safari use the page's title"
                        ),
                        "previewText": .string(
                            description:
                                "The text that the Reading List shows under the title, such as the article's first sentences"
                        ),
                    ],
                    required: ["url"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Add to Reading List",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                try await Self.addToReadingList(arguments, runner: AppleSafariRunner())
            },

            Tool(
                name: "safari_open_url",
                description:
                    "Open a web page in Safari on this Mac, in a new tab of the front window or in a new window. Only http and https addresses are accepted. Safari must be open, and iMCP+ doesn't start it. Allowed only while \"Allow tools that make changes\" is on in iMCP+'s Safari settings.",
                inputSchema: .object(
                    properties: [
                        "url": .string(description: "The page's address, starting with http:// or https://"),
                        "newWindow": .boolean(
                            description: "Open the page in a new window rather than a new tab of the front window",
                            default: false
                        ),
                    ],
                    required: ["url"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Open Page in Safari",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: true
                )
            ) { arguments in
                try await Self.openURL(arguments, runner: AppleSafariRunner())
            },

            Tool(
                name: "safari_close_tab",
                description:
                    "Close one tab in Safari on this Mac. Name it with the windowID, tabIndex, and url that safari_tabs_list returned. If the tab at that place now shows another address, nothing is closed. A closed tab can be reopened in Safari with History > Reopen Last Closed Tab. Allowed only while \"Allow tools that make changes\" is on in iMCP+'s Safari settings.",
                inputSchema: .object(
                    properties: [
                        "windowID": .integer(description: "The window's windowID from safari_tabs_list"),
                        "tabIndex": .integer(description: "The tab's tabIndex from safari_tabs_list", minimum: 1),
                        "url": .string(
                            description:
                                "The tab's address from safari_tabs_list, which must still match exactly"
                        ),
                    ],
                    required: ["windowID", "tabIndex", "url"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Close Safari Tab",
                    readOnlyHint: false,
                    destructiveHint: true,
                    idempotentHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                try await Self.closeTab(arguments, runner: AppleSafariRunner())
            },

            Tool(
                name: "safari_cloud_tabs_open",
                description:
                    "Open tabs from another device's iCloud Tabs in Safari on this Mac: all of the device's tabs, or the ones named by tabIds, up to \(SafariOpenRequest.maximumURLs) at a time. They open in a new window unless newWindow is false. Only http and https tabs are opened; others are reported as skipped. Needs Full Disk Access to read iCloud Tabs, and Safari must be open. Allowed only while \"Allow tools that make changes\" is on in iMCP+'s Safari settings.",
                inputSchema: .object(
                    properties: [
                        "device": .string(
                            description: "The device, by its name or id from safari_cloud_tabs (case-insensitive)"
                        ),
                        "tabIds": .array(
                            description: "Only these tabs, by their ids from safari_cloud_tabs. Leave out to open all",
                            items: .string()
                        ),
                        "newWindow": .boolean(
                            description: "Open the tabs in a new window rather than in the front window",
                            default: true
                        ),
                    ],
                    required: ["device"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Open iCloud Tabs on This Mac",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: true
                )
            ) { arguments in
                let devices = try await Self.readCloudTabs()
                return try await Self.openCloudTabs(arguments, devices: devices, runner: AppleSafariRunner())
            },
        ]
    }

    // MARK: - Tabs on this Mac

    static func listTabs(runner: any SafariScriptRunning) async throws -> Value {
        let tabs = SafariTab.list(from: try await runner.run(calling: SafariScripts.listTabs))
        var windows: [(index: Int, id: Int, tabs: [SafariTab])] = []
        for tab in tabs {
            if windows.last?.id == tab.windowID {
                windows[windows.count - 1].tabs.append(tab)
            } else {
                windows.append((tab.windowIndex, tab.windowID, [tab]))
            }
        }
        return [
            "privateBrowsing": "unknown: Safari's scripting interface doesn't say which windows are private",
            "numberOfTabs": .int(tabs.count),
            "windows": .array(
                windows.map { window in
                    [
                        "windowIndex": .int(window.index),
                        "windowID": .int(window.id),
                        "tabs": .array(
                            window.tabs.map { tab in
                                [
                                    "tabIndex": .int(tab.tabIndex),
                                    "title": .string(tab.title),
                                    "url": .string(tab.url),
                                    "isCurrent": .bool(tab.isCurrent),
                                ] as Value
                            }
                        ),
                    ] as Value
                }
            ),
        ] as Value
    }

    static func openURL(_ arguments: [String: Value], runner: any SafariScriptRunning) async throws -> Value {
        guard let url = try string("url", in: arguments) else { throw SafariError.invalid("url is required") }
        let request = try SafariOpenRequest(urls: [url], inNewWindow: try bool("newWindow", in: arguments) ?? false)
        let window = try await runner.run(
            calling: SafariScripts.openURLs(request.urls, inNewWindow: request.inNewWindow)
        )
        return [
            "opened": .string(request.urls[0]),
            "windowID": .int(Int(window.int32Value)),
            "newWindow": .bool(request.inNewWindow),
        ] as Value
    }

    static func closeTab(_ arguments: [String: Value], runner: any SafariScriptRunning) async throws -> Value {
        guard let windowID = try integer("windowID", in: arguments) else {
            throw SafariError.invalid("windowID is required")
        }
        guard let tabIndex = try integer("tabIndex", in: arguments), tabIndex >= 1 else {
            throw SafariError.invalid("tabIndex is required and starts at 1")
        }
        guard let url = try string("url", in: arguments), !url.isEmpty else {
            throw SafariError.invalid("url is required")
        }
        try await runner.run(calling: SafariScripts.closeTab(windowID: windowID, tabIndex: tabIndex, expectedURL: url))
        return ["closed": true, "url": .string(url), "windowID": .int(windowID), "tabIndex": .int(tabIndex)] as Value
    }

    // MARK: - iCloud Tabs

    private static func readCloudTabs() async throws -> [SafariCloudDevice] {
        try await Task.detached {
            try SafariDatabase.withCopy(of: SafariLibraryFiles.cloudTabs, SafariCloudTabs.read)
        }.value
    }

    /// The device named by its id or name, ignoring case.
    static func device(_ name: String, in devices: [SafariCloudDevice]) throws -> SafariCloudDevice {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let match =
            devices.first { $0.id.caseInsensitiveCompare(wanted) == .orderedSame }
            ?? devices.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
        guard let match else { throw SafariError.noSuchDevice(wanted) }
        return match
    }

    static func cloudTabsValue(
        _ devices: [SafariCloudDevice],
        device: String?,
        query: String?,
        includeThisMac: Bool,
        computerName: String?
    ) throws -> Value {
        let others = devices.filter { includeThisMac || !$0.isThisMac(computerName: computerName) }
        let chosen = try device.map { [try Self.device($0, in: devices)] } ?? others
        let words = (query ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        return [
            "devices": .array(
                chosen.map { device in
                    let tabs = device.tabs.filter { tab in
                        let haystack = "\(tab.title)\n\(tab.url)".lowercased()
                        return words.allSatisfy { haystack.contains($0) }
                    }
                    var value: [String: Value] = [
                        "id": .string(device.id),
                        "name": .string(device.name),
                        "numberOfTabs": .int(device.tabs.count),
                        "tabs": .array(
                            tabs.map { tab in
                                var value: [String: Value] = [
                                    "id": .string(tab.id),
                                    "title": .string(tab.title),
                                    "url": .string(tab.url),
                                ]
                                if tab.isPinned { value["pinned"] = true }
                                if tab.isShowingReader { value["reader"] = true }
                                return .object(value)
                            }
                        ),
                    ]
                    if let type = device.typeIdentifier { value["type"] = .string(type) }
                    if device.isThisMac(computerName: computerName) { value["thisMac"] = true }
                    if let modified = device.lastModified {
                        value["lastModified"] = .string(ISO8601DateFormatter().string(from: modified))
                    }
                    return .object(value)
                }
            )
        ] as Value
    }

    static func openCloudTabs(
        _ arguments: [String: Value],
        devices: [SafariCloudDevice],
        runner: any SafariScriptRunning
    ) async throws -> Value {
        guard let name = try string("device", in: arguments) else { throw SafariError.invalid("device is required") }
        let device = try Self.device(name, in: devices)
        var tabs = device.tabs
        if let ids = try strings("tabIds", in: arguments) {
            let known = Dictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let missing = ids.filter { known[$0] == nil }
            guard missing.isEmpty else {
                throw SafariError.invalid(
                    "\(device.name) has no tab with id \(missing.joined(separator: ", ")). List iCloud Tabs again"
                )
            }
            tabs = ids.compactMap { known[$0] }
        }
        let openable = tabs.filter { (try? SafariWebAddress.checked($0.url)) != nil }
        let skipped = tabs.filter { (try? SafariWebAddress.checked($0.url)) == nil }
        guard !openable.isEmpty else { throw SafariError.invalid("\(device.name) has no web pages to open") }
        guard openable.count <= SafariOpenRequest.maximumURLs else {
            throw SafariError.invalid(
                "\(device.name) has \(openable.count) tabs. Pass up to \(SafariOpenRequest.maximumURLs) of their ids as tabIds"
            )
        }
        let request = try SafariOpenRequest(
            urls: openable.map(\.url),
            inNewWindow: try bool("newWindow", in: arguments) ?? true
        )
        let window = try await runner.run(
            calling: SafariScripts.openURLs(request.urls, inNewWindow: request.inNewWindow)
        )
        return [
            "device": .string(device.name),
            "opened": .int(request.urls.count),
            "windowID": .int(Int(window.int32Value)),
            "skipped": .array(skipped.map { .string($0.url) }),
        ] as Value
    }

    // MARK: - Bookmarks, Reading List, and History

    /// Reads Safari's own bookmarks file.
    static func readLibrary() async throws -> SafariBookmarksLibrary {
        try await Task.detached {
            try SafariBookmarksPlist.parse(SafariLibraryFiles.data(of: SafariLibraryFiles.bookmarks))
        }.value
    }

    /// The bookmarks from Safari's own file, or from the exported file when iMCP can't read Safari's.
    private func loadBookmarks() async throws -> (SafariBookmarksSnapshot, Value) {
        let library: SafariBookmarksLibrary
        do {
            library = try await Self.readLibrary()
        } catch {
            log.info("Reading Safari's bookmarks failed, so the export is used: \(error.localizedDescription)")
            guard (try? resolveExportURL()) != nil else {
                throw SafariError.noBookmarks(Self.reason(error))
            }
            let (snapshot, exportedAt, fileName) = try await loadSnapshot()
            return (
                snapshot,
                Self.sourceValue(kind: "export", file: fileName, modified: exportedAt, count: snapshot.bookmarks.count)
            )
        }
        return (
            library.bookmarks,
            Self.sourceValue(
                kind: "safari",
                file: SafariLibraryFiles.bookmarks.lastPathComponent,
                modified: SafariLibraryFiles.modificationDate(of: SafariLibraryFiles.bookmarks),
                count: library.bookmarks.bookmarks.count
            )
        )
    }

    private static func searchHistory(_ query: SafariHistoryQuery) async throws -> (
        page: [SafariHistoryItem], total: Int
    ) {
        try await Task.detached {
            try SafariDatabase.withCopy(of: SafariLibraryFiles.history) { try query.run(on: $0) }
        }.value
    }

    static func readingListValue(_ entries: [SafariReadingListEntry], arguments: [String: Value]) throws -> Value {
        let limit = try integer("limit", in: arguments) ?? SafariBookmarkQuery.defaultLimit
        let offset = try integer("offset", in: arguments) ?? 0
        guard (1 ... SafariBookmarkQuery.maximumLimit).contains(limit) else {
            throw SafariError.invalid("limit must be from 1 to \(SafariBookmarkQuery.maximumLimit)")
        }
        guard offset >= 0 else { throw SafariError.invalid("offset can't be negative") }
        let unreadOnly = try bool("unreadOnly", in: arguments) ?? false
        let words = (try string("query", in: arguments) ?? "").lowercased()
            .split(whereSeparator: \.isWhitespace).map(String.init)
        let matches = entries.filter { entry in
            if unreadOnly, !entry.isUnread { return false }
            let haystack = "\(entry.title)\n\(entry.url)\n\(entry.previewText ?? "")".lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
        let page = matches.dropFirst(offset).prefix(limit)
        let next = offset + page.count
        let formatter = ISO8601DateFormatter()
        return [
            "numberOfItems": .int(matches.count),
            "unread": .int(entries.filter(\.isUnread).count),
            "nextOffset": next < matches.count ? .int(next) : .null,
            "items": .array(
                page.map { entry in
                    var value: [String: Value] = [
                        "title": .string(entry.title),
                        "url": .string(entry.url),
                        "unread": .bool(entry.isUnread),
                    ]
                    if let added = entry.addedDate { value["dateAdded"] = .string(formatter.string(from: added)) }
                    if let viewed = entry.lastViewedDate {
                        value["lastViewed"] = .string(formatter.string(from: viewed))
                    }
                    if let preview = entry.previewText { value["previewText"] = .string(preview) }
                    return .object(value)
                }
            ),
        ] as Value
    }

    // MARK: - Reading List writes

    /// Checks a request to add to the Reading List, then runs it.
    static func addToReadingList(_ arguments: [String: Value], runner: any SafariScriptRunning) async throws -> Value {
        guard let url = try string("url", in: arguments) else { throw SafariError.invalid("url is required") }
        let item = try SafariReadingListItem(
            url: url,
            title: try string("title", in: arguments),
            previewText: try string("previewText", in: arguments)
        )
        try await runner.run(calling: SafariScripts.addReadingListItem(item))
        return ["added": true, "url": .string(item.url)] as Value
    }

    // MARK: - Results

    private static func value(of bookmark: SafariBookmark) -> Value {
        var value: [String: Value] = [
            "@type": "WebPage",
            "name": .string(bookmark.title),
            "url": .string(bookmark.url),
        ]
        if !bookmark.folders.isEmpty { value["folder"] = .string(bookmark.folderPath) }
        if let added = bookmark.addedDate {
            value["dateCreated"] = .string(ISO8601DateFormatter().string(from: added))
        }
        return .object(value)
    }

    private static func value(of item: SafariHistoryItem) -> Value {
        [
            "title": .string(item.title),
            "url": .string(item.url),
            "lastVisited": .string(ISO8601DateFormatter().string(from: item.lastVisited)),
            "visitCount": .int(item.visitCount),
        ]
    }

    /// Where the bookmarks came from: Safari's own file, or the exported one.
    private static func sourceValue(kind: String, file: String, modified: Date?, count: Int) -> Value {
        [
            "type": .string(kind),
            "file": .string(file),
            "modifiedAt": modified.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
            "bookmarks": .int(count),
        ]
    }

    /// A short reason for a failed read, to fit inside another message.
    private static func reason(_ error: any Error) -> String {
        switch error as? SafariError {
        case .libraryUnreadable(_, let reason): reason
        case .libraryMissing(let file): "Safari has no \(file)"
        default: error.localizedDescription
        }
    }

    // MARK: - The exported file

    private func loadSnapshot() async throws -> (SafariBookmarksSnapshot, Date?, String) {
        let url = try resolveExportURL()
        return try await Task.detached {
            try Self.withAccess(url) { url in
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                return (try Self.snapshot(of: url), values?.contentModificationDate, url.lastPathComponent)
            }
        }.value
    }

    /// Reads and parses a file, refusing one that is too big or holds no bookmarks.
    static func snapshot(of url: URL) throws -> SafariBookmarksSnapshot {
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= SafariBookmarksFile.maximumBytes else {
                throw SafariError.exportUnreadable(
                    "it is larger than \(SafariBookmarksFile.maximumBytes / 1_000_000) MB"
                )
            }
            let snapshot = SafariBookmarksFile.parse(try Data(contentsOf: url))
            guard !snapshot.bookmarks.isEmpty else {
                throw SafariError.exportUnreadable("it holds no bookmarks")
            }
            return snapshot
        } catch let error as SafariError {
            throw error
        } catch {
            throw SafariError.exportUnreadable(error.localizedDescription)
        }
    }

    private func resolveExportURL() throws -> URL {
        guard let data = UserDefaults.standard.data(forKey: exportBookmarkKey) else { throw SafariError.noExport }
        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale { try? Self.withAccess(url) { try storeBookmark(for: $0) } }
            return url
        } catch {
            throw SafariError.exportUnreadable("iMCP+ can no longer open the file that was chosen")
        }
    }

    private func storeBookmark(for url: URL) throws {
        let data = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(data, forKey: exportBookmarkKey)
    }

    private static func withAccess<T>(_ url: URL, _ operation: (URL) throws -> T) rethrows -> T {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        return try operation(url)
    }

    // MARK: - UI

    @MainActor
    private func showFilePicker() -> URL? {
        guard !ToolCallContext.isClientCall else { return nil }
        let panel = NSOpenPanel()
        panel.message =
            "iMCP+ can't read Safari's bookmarks without Full Disk Access. Choose the file that Safari wrote with File > Export > Bookmarks, or cancel and give iMCP+ Full Disk Access. The other Safari tools work either way."
        panel.prompt = "Choose"
        panel.allowedContentTypes = [.html]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    @MainActor
    private func showAlert(title: String, message: String) {
        guard !ToolCallContext.isClientCall else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    // MARK: - Arguments

    private static func string(_ name: String, in arguments: [String: Value]) throws -> String? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let string = value.stringValue else { throw SafariError.invalid("\(name) must be a string") }
        return string
    }

    private static func bool(_ name: String, in arguments: [String: Value]) throws -> Bool? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let bool = value.boolValue else { throw SafariError.invalid("\(name) must be true or false") }
        return bool
    }

    private static func strings(_ name: String, in arguments: [String: Value]) throws -> [String]? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let array = value.arrayValue else { throw SafariError.invalid("\(name) must be a list of strings") }
        return try array.map { item in
            guard let string = item.stringValue else { throw SafariError.invalid("\(name) must be a list of strings") }
            return string
        }
    }

    private static func integer(_ name: String, in arguments: [String: Value]) throws -> Int? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let integer = value.intValue else { throw SafariError.invalid("\(name) must be an integer") }
        return integer
    }

    private static func date(_ name: String, in arguments: [String: Value]) throws -> Date? {
        guard let text = try string(name, in: arguments) else { return nil }
        guard let date = SafariDates.parse(text) else {
            throw SafariError.invalid("\(name) must be an ISO 8601 date")
        }
        return date
    }
}
