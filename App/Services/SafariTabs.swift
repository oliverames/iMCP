import Foundation

// The tabs that Safari has open on this Mac, read and changed through Safari's scripting interface.
//
// This part uses only Safari's public scripting dictionary,
// so it doesn't depend on the files in `SafariLibrary.swift`.
// Safari's dictionary has no property for Private Browsing,
// so the tools can't say which windows are private.

/// An open tab, as `listtabs` reports it.
struct SafariTab: Equatable, Sendable {
    /// The window's place in Safari's window order, front window first, from 1.
    let windowIndex: Int
    /// Safari's identifier for the window, which stays the same while it is open.
    let windowID: Int
    /// The tab's place in its window, left to right, from 1.
    let tabIndex: Int
    /// Whether this is the window's current tab.
    let isCurrent: Bool
    let title: String
    let url: String

    /// Reads the list of lists that `listtabs` returns:
    /// `{windowIndex, windowID, tabIndex, isCurrent, title, url}` for each tab.
    /// An entry in another shape is skipped.
    static func list(from descriptor: NSAppleEventDescriptor) -> [SafariTab] {
        guard descriptor.numberOfItems > 0 else { return [] }
        return (1 ... descriptor.numberOfItems).compactMap { index in
            guard let entry = descriptor.atIndex(index), entry.numberOfItems == 6,
                let windowIndex = entry.atIndex(1)?.int32Value,
                let windowID = entry.atIndex(2)?.int32Value,
                let tabIndex = entry.atIndex(3)?.int32Value,
                let isCurrent = entry.atIndex(4)?.booleanValue
            else { return nil }
            return SafariTab(
                windowIndex: Int(windowIndex),
                windowID: Int(windowID),
                tabIndex: Int(tabIndex),
                isCurrent: isCurrent,
                title: entry.atIndex(5)?.stringValue ?? "",
                url: entry.atIndex(6)?.stringValue ?? ""
            )
        }
    }
}

/// What `safari_open_url` and `safari_cloud_tabs_open` open, once checked.
struct SafariOpenRequest: Equatable, Sendable {
    /// The most tabs that one call opens. A device with more is opened a part at a time.
    static let maximumURLs = 100

    let urls: [String]
    let inNewWindow: Bool

    init(urls: [String], inNewWindow: Bool) throws {
        guard !urls.isEmpty else { throw SafariError.invalid("there is nothing to open") }
        guard urls.count <= Self.maximumURLs else {
            throw SafariError.invalid("at most \(Self.maximumURLs) pages can be opened at once")
        }
        self.urls = try urls.map { try SafariWebAddress.checked($0) }
        self.inNewWindow = inNewWindow
    }
}
