import Foundation

// What the app and iMCP Helper exchange to sign a shortcut file. See `ShortcutSigning` in the helper.

/// The unsigned `.shortcut` file's bytes. The request never names a path, so the helper only ever reads and writes its own folder.
struct ShortcutSignRequest: Codable, Equatable, Sendable {
    var unsigned: Data
}

struct ShortcutSignResponse: Codable, Equatable, Sendable {
    var signed: Data?
    var error: String?

    static func failure(_ message: String) -> Self { .init(signed: nil, error: message) }
}
