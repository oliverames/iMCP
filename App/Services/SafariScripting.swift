import Foundation

// The Reading List tool of the Safari service, and what it checks.
//
// Safari's scripting interface can add to the Reading List,
// and it has no command that reads or changes bookmarks.
// This file holds the logic that needs no Safari, so that tests can cover it.

/// A request that the Safari service refuses, and the reason.
enum SafariError: LocalizedError, CustomStringConvertible, Equatable {
    case invalid(String)
    case notRunning
    case automationDenied
    case scriptFailed(String)
    case noExport
    case exportUnreadable(String)
    case noBookmarks(String)
    case libraryMissing(String)
    case libraryUnreadable(String, String)
    case noSuchTab
    case tabChanged(String)
    case noSuchDevice(String)

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .invalid(let message):
            return "Invalid argument: \(message)"
        case .notRunning:
            return "Safari isn't open. iMCP+ doesn't start it. Open Safari and try again."
        case .automationDenied:
            return
                "Not authorized to send Apple events to Safari. Enable iMCP+ in System Settings > Privacy & Security > Automation."
        case .scriptFailed(let message):
            return "Safari could not complete the request: \(message)"
        case .noExport:
            return
                "iMCP+ has no exported bookmarks file. In Safari, choose File > Export > Bookmarks and save the file. Then switch the Safari service off and on in iMCP+, and choose that file."
        case .exportUnreadable(let reason):
            return
                "The exported bookmarks file can't be read: \(reason). Export the bookmarks again from Safari, then switch the Safari service off and on in iMCP+ and choose the file."
        case .noBookmarks(let reason):
            return
                "iMCP+ can't read Safari's bookmarks (\(reason)), and no exported bookmarks file is chosen. Give iMCP+ Full Disk Access in System Settings > Privacy & Security, or export the bookmarks from Safari with File > Export > Bookmarks, then switch the Safari service off and on in iMCP+ and choose that file."
        case .libraryMissing(let file):
            return "Safari has no \(file) on this Mac yet."
        case .libraryUnreadable(let file, let reason):
            return
                "iMCP+ can't read Safari's \(file): \(reason). Reading it needs Full Disk Access for iMCP+ in System Settings > Privacy & Security > Full Disk Access."
        case .noSuchTab:
            return
                "Safari has no tab at that window and position any more. List the tabs again and use what the list says."
        case .tabChanged(let url):
            return
                "The tab at that window and position now shows \(url), not the page that was named. Nothing was closed. List the tabs again."
        case .noSuchDevice(let device):
            return "No device named \(device) has tabs in iCloud Tabs. List iCloud Tabs to see the devices."
        }
    }
}

/// A web address to add to the Reading List, once checked.
struct SafariReadingListItem: Equatable, Sendable {
    static let maximumURLLength = 2_048
    static let maximumTitleLength = 500
    static let maximumPreviewLength = 2_000

    let url: String
    let title: String
    let previewText: String

    /// Checks the arguments of `safari_reading_list_add`.
    ///
    /// Only `http` and `https` addresses are added:
    /// the Reading List holds web pages, and other schemes could name files or run script.
    init(url: String, title: String?, previewText: String?) throws {
        let url = try SafariWebAddress.checked(url)
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard title.count <= Self.maximumTitleLength else {
            throw SafariError.invalid("title can have at most \(Self.maximumTitleLength) characters")
        }
        let preview = previewText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard preview.count <= Self.maximumPreviewLength else {
            throw SafariError.invalid("previewText can have at most \(Self.maximumPreviewLength) characters")
        }
        self.url = url
        self.title = title
        self.previewText = preview
    }
}

/// The web addresses that the Safari tools open or add.
enum SafariWebAddress {
    static let maximumLength = SafariReadingListItem.maximumURLLength

    /// Trims an address and accepts it only when it is an `http` or `https` address with a host.
    ///
    /// Other schemes could name files or run script, so they are refused.
    static func checked(_ url: String, name: String = "url") throws -> String {
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { throw SafariError.invalid("\(name) can't be empty") }
        guard url.count <= maximumLength else {
            throw SafariError.invalid("\(name) can have at most \(maximumLength) characters")
        }
        guard let components = URLComponents(string: url),
            let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty
        else {
            throw SafariError.invalid("\(name) must be a web address that starts with http:// or https://")
        }
        return url
    }
}

enum SafariScripts {
    static let bundleID = "com.apple.Safari"

    /// A fixed script. Addresses, titles, and positions reach it as arguments, never as source text.
    static let source = """
        on addreadinglistitem(theURL, theTitle, thePreview)
            tell application id "\(bundleID)"
                if theTitle is "" and thePreview is "" then
                    add reading list item theURL
                else if thePreview is "" then
                    add reading list item theURL with title theTitle
                else if theTitle is "" then
                    add reading list item theURL and preview text thePreview
                else
                    add reading list item theURL and preview text thePreview with title theTitle
                end if
                return true
            end tell
        end addreadinglistitem

        on listtabs()
            tell application id "\(bundleID)"
                set output to {}
                repeat with windowIndex from 1 to count of windows
                    set theWindow to window windowIndex
                    try
                        set tabNames to name of every tab of theWindow
                        set tabURLs to URL of every tab of theWindow
                        set currentIndex to index of current tab of theWindow
                        set windowID to id of theWindow
                        repeat with tabIndex from 1 to count of tabNames
                            set tabName to item tabIndex of tabNames
                            if tabName is missing value then set tabName to ""
                            set tabURL to item tabIndex of tabURLs
                            if tabURL is missing value then set tabURL to ""
                            set end of output to {windowIndex, windowID, tabIndex, (tabIndex = currentIndex), tabName, tabURL}
                        end repeat
                    end try
                end repeat
                return output
            end tell
        end listtabs

        on openurls(theURLs, inNewWindow)
            tell application id "\(bundleID)"
                if inNewWindow or (count of windows) is 0 then
                    make new document with properties {URL:(item 1 of theURLs)}
                    set theWindow to front window
                    set remaining to rest of theURLs
                else
                    set theWindow to front window
                    set remaining to theURLs
                end if
                repeat with theURL in remaining
                    tell theWindow
                        set current tab to (make new tab at end of tabs with properties {URL:(contents of theURL)})
                    end tell
                end repeat
                return id of theWindow
            end tell
        end openurls

        on closetab(theWindowID, theTabIndex, theExpectedURL)
            tell application id "\(bundleID)"
                set theTab to tab (theTabIndex as integer) of window id (theWindowID as integer)
                set theURL to URL of theTab
                if theURL is missing value then set theURL to ""
                considering case
                    if theURL is not theExpectedURL then error theURL number \(tabChangedErrorNumber)
                end considering
                close theTab
                return theURL
            end tell
        end closetab
        """

    /// The error number that `closetab` raises when the tab shows another page than the one named.
    static let tabChangedErrorNumber = 31_001

    static func addReadingListItem(_ item: SafariReadingListItem) -> NSAppleScript.Subroutine {
        .init("addreadinglistitem", [.string(item.url), .string(item.title), .string(item.previewText)])
    }

    static let listTabs = NSAppleScript.Subroutine("listtabs", [])

    /// Opens checked addresses: the first in a new window, or every one as a new tab of the front window.
    static func openURLs(_ urls: [String], inNewWindow: Bool) -> NSAppleScript.Subroutine {
        .init("openurls", [.strings(urls), .boolean(inNewWindow)])
    }

    static func closeTab(windowID: Int, tabIndex: Int, expectedURL: String) -> NSAppleScript.Subroutine {
        .init("closetab", [.string(String(windowID)), .string(String(tabIndex)), .string(expectedURL)])
    }
}

/// The dates that the bookmark search accepts.
enum SafariDates {
    /// Reads an ISO 8601 date or date and time, or a date alone, which means midnight in the local time zone.
    static func parse(_ text: String) -> Date? {
        let text = text.trimmingCharacters(in: .whitespaces)
        for options: ISO8601DateFormatter.Options in [
            [.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds],
        ] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: text) { return date }
        }
        let dateOnly = DateFormatter()
        dateOnly.locale = Locale(identifier: "en_US_POSIX")
        dateOnly.timeZone = .current
        dateOnly.dateFormat = "yyyy-MM-dd"
        return dateOnly.date(from: text)
    }
}
