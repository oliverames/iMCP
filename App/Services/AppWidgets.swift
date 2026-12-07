import CryptoKit
import Foundation
import MCP

/// Views that iMCP's own tools show their results in, for clients that support MCP Apps.
///
/// Each widget is an HTML file in the app's resources. Its address carries a digest of the file,
/// because clients keep a widget by its address; an older address still gets the current file.
enum AppWidget: String, CaseIterable, Sendable {
    /// A note drawn like a note in the Notes app. Reads its note from the result's `_meta[noteKey]`.
    case noteCard = "note-card"

    static let mimeType = "text/html;profile=mcp-app"
    /// The `_meta` key of a result that holds the note for ``noteCard``.
    static let noteKey = "imcp/note"
    private static let scheme = "ui://imcp/"

    var html: String? {
        guard let url = Bundle.main.url(forResource: rawValue, withExtension: "html") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    var uri: String {
        let digest = html.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() } ?? ""
        return Self.scheme + rawValue + "-" + digest.prefix(12) + ".html"
    }

    /// The widget at `uri`, at this address or an earlier one.
    init?(uri: String) {
        guard uri.hasPrefix(Self.scheme), uri.hasSuffix(".html") else { return nil }
        let name = uri.dropFirst(Self.scheme.count).dropLast(".html".count)
        guard let widget = Self.allCases.first(where: { name == $0.rawValue || name.hasPrefix($0.rawValue + "-") })
        else { return nil }
        self = widget
    }

    /// The `_meta` of a tool whose results this widget shows.
    var toolMeta: [String: Value] {
        let uri = uri
        return [
            "ui": ["resourceUri": .string(uri)],
            "ui/resourceUri": .string(uri),
            "openai/outputTemplate": .string(uri),
        ]
    }

    /// The widget's `resources/list` entry.
    var resource: Resource {
        Resource(
            name: "imcp-" + rawValue,
            uri: uri,
            title: "Note",
            mimeType: Self.mimeType,
            _meta: Metadata(additionalFields: ["ui": Self.policy])
        )
    }

    /// The widget's contents for `resources/read`.
    func contents(for requested: String) -> ReadResource.Result? {
        guard let html else { return nil }
        return ReadResource.Result(contents: [
            .text(html, uri: requested, mimeType: Self.mimeType, _meta: Metadata(additionalFields: ["ui": Self.policy]))
        ])
    }

    /// No network access and no outside files. The card draws its own border.
    private static let policy: Value = [
        "prefersBorder": false,
        "csp": ["connectDomains": [], "resourceDomains": []],
    ]

    /// The result for a tool whose value the widget shows: the same text a client gets
    /// for `value`, with `widgetData` in `_meta` for the widget alone.
    static func reply(text value: Value, widgetData: [String: Value]) throws -> ToolReply {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(value), as: UTF8.self)
        return ToolReply(
            content: [["type": "text", "text": .string(text)]],
            structuredContent: nil,
            meta: widgetData,
            isError: false
        )
    }
}
