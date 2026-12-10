import CryptoKit
import Foundation
import TopoText

// Turning the HTML that the Notes app reports for a note into Markdown, JSON, and a standalone HTML page.
//
// This is iMCP's own converter, for the HTML that Notes' scripting interface returns:
// `div`, `h1` to `h3`, `b`, `i`, `u`, `strike`, `tt`, `a`, `ul`, `ol`, `li`, `table`, `br`, `img`, and `span`.
// It keeps what Markdown can say, and drops styling that it can't, such as colors and fonts.
// It needs no Notes app, so that tests can cover it.

enum NotesHTMLToMarkdown {
    static func markdown(fromHTML html: String) -> String {
        var converter = Converter()
        converter.run(html)
        return converter.result()
    }

    // MARK: - Converter

    private struct Converter {
        var lines: [String] = []
        var current = ""
        /// The Markdown that starts the line being built: a heading's hashes or a list item's bullet.
        var linePrefix = ""
        var lists: [(ordered: Bool, counter: Int)] = []
        var anchors: [(start: String.Index?, href: String, outputLength: Int)] = []
        var skipDepth = 0
        var table: [[String]] = []
        var row: [String]?
        var inCell = false
        var inQuote = 0

        mutating func run(_ html: String) {
            var index = html.startIndex
            while index < html.endIndex {
                if html[index] == "<" {
                    if html[index...].hasPrefix("<!--") {
                        if let end = html.range(of: "-->", range: index ..< html.endIndex) {
                            index = end.upperBound
                        } else {
                            index = html.endIndex
                        }
                        continue
                    }
                    guard let end = Self.tagEnd(in: html, from: index) else {
                        text("<")
                        index = html.index(after: index)
                        continue
                    }
                    tag(String(html[html.index(after: index) ..< end]))
                    index = html.index(after: end)
                } else {
                    var next = index
                    while next < html.endIndex, html[next] != "<" { next = html.index(after: next) }
                    text(Self.decode(String(html[index ..< next])))
                    index = next
                }
            }
            flush()
        }

        /// The index of the `>` that ends the tag that starts at `start`, skipping quoted attribute values.
        private static func tagEnd(in html: String, from start: String.Index) -> String.Index? {
            var quote: Character?
            var index = html.index(after: start)
            while index < html.endIndex {
                let character = html[index]
                if let open = quote {
                    if character == open { quote = nil }
                } else if character == "\"" || character == "'" {
                    quote = character
                } else if character == ">" {
                    return index
                }
                index = html.index(after: index)
            }
            return nil
        }

        mutating func text(_ value: String) {
            guard skipDepth == 0 else { return }
            // Source line breaks and runs of spaces are one space in HTML.
            var collapsed = ""
            var lastWasSpace = current.last == " " || current.isEmpty
            for character in value {
                if character == "\n" || character == "\r" || character == "\t" || character == " " {
                    if !lastWasSpace { collapsed.append(" ") }
                    lastWasSpace = true
                } else {
                    collapsed.append(character)
                    lastWasSpace = false
                }
            }
            current += collapsed
        }

        /// Ends the line being built. `force` writes an empty line too, as a line break does.
        mutating func flush(force: Bool = false) {
            if inCell {
                if !current.isEmpty, current.last != " " { current += " " }
                return
            }
            var line = current
            while line.last == " " { line.removeLast() }
            if line.isEmpty && !force {
                linePrefix = ""
                current = ""
                return
            }
            let quote = inQuote > 0 ? "> " : ""
            lines.append(line.isEmpty ? (inQuote > 0 ? ">" : "") : quote + linePrefix + line)
            current = ""
            linePrefix = ""
        }

        mutating func tag(_ raw: String) {
            let isClosing = raw.hasPrefix("/")
            let body = isClosing ? String(raw.dropFirst()) : raw
            let name = body.prefix(while: { !$0.isWhitespace && $0 != "/" }).lowercased()
            let attributes = String(body.dropFirst(name.count))

            if skipDepth > 0 {
                if name == "script" || name == "style" || name == "head" {
                    if isClosing { skipDepth -= 1 } else { skipDepth += 1 }
                }
                return
            }

            switch name {
            case "script", "style", "head":
                if !isClosing { skipDepth += 1 }
            case "br":
                if inCell { current += " " } else { flush(force: true) }
            case "div", "p":
                flush()
            case "h1", "h2", "h3", "h4", "h5", "h6":
                flush()
                if !isClosing { linePrefix = String(repeating: "#", count: Int(String(name.dropFirst())) ?? 1) + " " }
            case "blockquote":
                flush()
                inQuote = max(0, inQuote + (isClosing ? -1 : 1))
            case "ul", "ol":
                flush()
                if isClosing {
                    if !lists.isEmpty { lists.removeLast() }
                } else {
                    lists.append((name == "ol", 0))
                }
            case "li":
                flush()
                if !isClosing, !lists.isEmpty {
                    lists[lists.count - 1].counter += 1
                    let list = lists[lists.count - 1]
                    let indent = String(repeating: "  ", count: lists.count - 1)
                    linePrefix = indent + (list.ordered ? "\(list.counter). " : "- ")
                }
            case "b", "strong":
                current += "**"
            case "i", "em":
                current += "*"
            case "s", "strike", "del":
                current += "~~"
            case "tt", "code":
                current += "`"
            case "a":
                if isClosing {
                    closeAnchor()
                } else {
                    anchors.append((nil, Self.attribute("href", in: attributes) ?? "", current.count))
                }
            case "img":
                let alt = Self.attribute("alt", in: attributes) ?? ""
                current += alt.isEmpty ? "[image]" : "[image: \(alt)]"
            case "table":
                flush()
                if isClosing { emitTable() } else { table = [] }
            case "tr":
                if isClosing {
                    if let finished = row { table.append(finished) }
                    row = nil
                } else {
                    row = []
                }
            case "td", "th":
                if isClosing {
                    row?.append(current.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "|", with: "\\|"))
                    current = ""
                    inCell = false
                } else {
                    flush()
                    inCell = true
                    current = ""
                }
            default:
                break
            }
        }

        mutating func closeAnchor() {
            guard let anchor = anchors.popLast() else { return }
            let label = String(current.dropFirst(anchor.outputLength))
            guard !anchor.href.isEmpty else { return }
            let visible = label.trimmingCharacters(in: .whitespaces)
            current =
                String(current.prefix(anchor.outputLength))
                + (visible.isEmpty ? anchor.href : "[\(visible)](\(anchor.href))")
        }

        mutating func emitTable() {
            guard let width = table.map(\.count).max(), width > 0 else { return }
            let rows = table.map { cells in cells + Array(repeating: "", count: width - cells.count) }
            for (offset, cells) in rows.enumerated() {
                lines.append("| " + cells.joined(separator: " | ") + " |")
                if offset == 0 {
                    lines.append("|" + String(repeating: " --- |", count: width))
                }
            }
            table = []
        }

        func result() -> String {
            var output: [String] = []
            for line in lines {
                // One blank line at most in a row.
                if line.isEmpty, output.last?.isEmpty ?? true { continue }
                output.append(line)
            }
            while output.last?.isEmpty == true { output.removeLast() }
            return output.joined(separator: "\n")
        }

        static func attribute(_ name: String, in attributes: String) -> String? {
            let lowered = attributes.lowercased()
            guard let range = lowered.range(of: name + "=") else { return nil }
            let start = attributes.index(
                attributes.startIndex,
                offsetBy: lowered.distance(from: lowered.startIndex, to: range.upperBound)
            )
            guard start < attributes.endIndex else { return nil }
            let first = attributes[start]
            if first == "\"" || first == "'" {
                let rest = attributes[attributes.index(after: start)...]
                guard let end = rest.firstIndex(of: first) else { return nil }
                return decode(String(rest[..<end]))
            }
            return decode(String(attributes[start...].prefix(while: { !$0.isWhitespace })))
        }

        static func decode(_ text: String) -> String {
            guard text.contains("&") else { return text }
            var output = ""
            var index = text.startIndex
            while index < text.endIndex {
                if text[index] == "&", let semicolon = text[index...].prefix(12).firstIndex(of: ";") {
                    let name = String(text[text.index(after: index) ..< semicolon])
                    if let decoded = entity(name) {
                        output += decoded
                        index = text.index(after: semicolon)
                        continue
                    }
                }
                // Notes sometimes leaves the semicolon off a named entity ("&amp Gear"). Plain text that
                // really holds "&amp" arrives as "&amp;amp;", so a bare name ending at a non-letter is an entity.
                if text[index] == "&", let (name, decoded) = bareEntity(in: text[text.index(after: index)...]) {
                    output += decoded
                    index = text.index(index, offsetBy: name.count + 1)
                    continue
                }
                output.append(text[index])
                index = text.index(after: index)
            }
            return output
        }

        private static func bareEntity(in rest: Substring) -> (name: String, decoded: String)? {
            for name in ["quot", "apos", "nbsp", "amp", "lt", "gt"] where rest.hasPrefix(name) {
                let after = rest.dropFirst(name.count).first
                if after == nil || !(after!.isLetter || after!.isNumber), let decoded = entity(name) {
                    return (name, decoded)
                }
            }
            return nil
        }

        static func entity(_ name: String) -> String? {
            switch name {
            case "amp": return "&"
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos": return "'"
            case "nbsp": return " "
            default:
                var digits = Substring(name)
                guard digits.first == "#" else { return nil }
                digits = digits.dropFirst()
                let value: UInt32?
                if digits.first == "x" || digits.first == "X" {
                    value = UInt32(digits.dropFirst(), radix: 16)
                } else {
                    value = UInt32(digits)
                }
                return value.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            }
        }
    }
}

/// A note, ready to be written out in one of the export formats.
struct NotesExportItem: Equatable, Sendable {
    /// The id that the Notes app uses for the note.
    let id: String
    /// The note's database UUID, when it is known.
    let uuid: String?
    let title: String
    let folder: String
    let account: String
    let created: Date?
    let modified: Date?
    let plainText: String
    let bodyHTML: String
    let isPasswordProtected: Bool
    let attachmentCount: Int

    init(_ note: NotesScriptNote, uuid: String? = nil) {
        id = note.id
        self.uuid = uuid
        title = note.title
        folder = note.folder
        account = note.account
        created = note.created
        modified = note.modified
        plainText = note.plainText
        bodyHTML = note.bodyHTML
        isPasswordProtected = note.isPasswordProtected
        attachmentCount = note.attachmentCount
    }
}

enum NotesExportFormat: String, CaseIterable, Sendable {
    case json
    case markdown
    case html
}

/// One attachment file an HTML export can embed, as the Notes database reports it through
/// TopoText (`snapshot.fileURL(for:)`): its UUID, its file name, the file itself when it is
/// downloaded to this Mac, and its type identifier. A nil `url` is a file Notes keeps only
/// in iCloud; the export then keeps its reference and says so.
struct NotesExportAsset: Equatable, Sendable {
    let identifier: String?
    let fileName: String
    let url: URL?
    let typeIdentifier: String?

    /// The name the export calls the attachment by: its file name, else its identifier.
    var displayName: String {
        if !fileName.isEmpty { return fileName }
        if let identifier, !identifier.isEmpty { return identifier }
        return url?.lastPathComponent.isEmpty == false ? url!.lastPathComponent : "Attachment"
    }
}

/// The attachment files of one note, by the note's scripting id, for an HTML export.
/// It throws when the files can't be read; the export then keeps every reference and
/// names the note in its result, rather than failing.
typealias NotesExportAssetLookup = @Sendable (String) async throws -> [NotesExportAsset]

/// The engine-shaped record of one note, by its scripting id, as a templated
/// export renders it: blocks with runs, tags, token runs, and attachments with
/// their placement, file paths, decoded table rows, and drawing SVG when the
/// caller decoded them. Nil (or a throw) means no record could be built, and
/// the export falls back to the note's scripting Markdown body for that note,
/// as a templated export did before records existed.
typealias NotesTemplateRecordLookup = @Sendable (String) async throws -> [String: Any]?

/// Embeds attachment files in a note's HTML body as data URIs, as the Notes engine's HTML
/// export does (`html_export.py`, MIT, Federico Viticci; see App/THIRD-PARTY-NOTICES.md):
/// a media reference the body already has is rewritten in place, and an attachment the body
/// does not name follows it — as an image, media element, file link, or unavailable figure.
///
/// The engine embeds a file of at most 10 MiB (`MAX_EMBED_BYTES`) and dresses a missing or
/// oversized one as unavailable. This embedder adds a total budget across the export, so
/// embedding alone cannot push the file past the export's own size cap: past the budget, a
/// file keeps its reference. Every attachment that is not embedded is named in
/// `notEmbeddedAttachments`; nothing degrades silently.
struct NotesHTMLAssetEmbedder: Sendable {
    /// The largest single file embedded, in bytes: the engine's `MAX_EMBED_BYTES`.
    static let maximumAssetBytes = 10 * 1024 * 1024
    /// The most bytes embedded across one export. Base64 grows them by a third, so this
    /// keeps the embedded data well under the export's 96 MiB file cap.
    static let maximumTotalBytes = 32 * 1024 * 1024

    let maximumAssetBytes: Int
    let maximumTotalBytes: Int

    /// The raw bytes embedded so far, charged once per attachment.
    private(set) var embeddedBytes = 0
    /// The names of the attachments that kept their reference instead of embedding.
    private(set) var notEmbeddedAttachments: [String] = []

    init(
        maximumAssetBytes: Int = NotesHTMLAssetEmbedder.maximumAssetBytes,
        maximumTotalBytes: Int = NotesHTMLAssetEmbedder.maximumTotalBytes
    ) {
        self.maximumAssetBytes = maximumAssetBytes
        self.maximumTotalBytes = maximumTotalBytes
    }

    /// The body with its media references embedded, followed by the attachments it did not name.
    mutating func embed(bodyHTML: String, assets: [NotesExportAsset]) -> String {
        guard !assets.isEmpty else { return bodyHTML }
        var result = ""
        var matched: Set<Int> = []
        var embedded: [Int: String] = [:]
        var failed: Set<Int> = []
        var index = bodyHTML.startIndex
        while index < bodyHTML.endIndex {
            if bodyHTML[index] == "<",
                let (sourceRange, tagEnd) = Self.mediaSource(in: bodyHTML, from: index),
                let assetIndex = Self.assetIndex(forSource: String(bodyHTML[sourceRange]), in: assets)
            {
                matched.insert(assetIndex)
                if let uri = dataURI(for: assetIndex, in: assets, embedded: &embedded, failed: &failed) {
                    result += bodyHTML[index ..< sourceRange.lowerBound]
                    result += uri
                    index = sourceRange.upperBound
                    continue
                }
                recordNotEmbedded(assets[assetIndex])
                result += bodyHTML[index ... tagEnd]
                index = bodyHTML.index(after: tagEnd)
                continue
            }
            result.append(bodyHTML[index])
            index = bodyHTML.index(after: index)
        }
        for (assetIndex, asset) in assets.enumerated() where !matched.contains(assetIndex) {
            if let uri = dataURI(for: assetIndex, in: assets, embedded: &embedded, failed: &failed) {
                result += Self.trailingHTML(for: asset, uri: uri)
            } else {
                recordNotEmbedded(asset)
                result += Self.unavailableHTML(for: asset)
            }
        }
        return result
    }

    /// The data URI for one attachment, or nil when its file is missing, unreadable, over
    /// the per-file cap, or past the total budget. A file is read and charged once.
    private mutating func dataURI(
        for assetIndex: Int,
        in assets: [NotesExportAsset],
        embedded: inout [Int: String],
        failed: inout Set<Int>
    ) -> String? {
        if let uri = embedded[assetIndex] { return uri }
        guard !failed.contains(assetIndex) else { return nil }
        let asset = assets[assetIndex]
        let uri: String? = {
            guard let url = asset.url,
                let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                size <= maximumAssetBytes,
                size <= maximumTotalBytes - embeddedBytes,
                let data = try? Data(contentsOf: url),
                data.count <= maximumAssetBytes,
                data.count <= maximumTotalBytes - embeddedBytes
            else { return nil }
            embeddedBytes += data.count
            return "data:\(Self.mimeType(for: asset));base64,\(data.base64EncodedString())"
        }()
        if let uri {
            embedded[assetIndex] = uri
        } else {
            failed.insert(assetIndex)
        }
        return uri
    }

    private mutating func recordNotEmbedded(_ asset: NotesExportAsset) {
        let name = asset.displayName
        if !notEmbeddedAttachments.contains(name) { notEmbeddedAttachments.append(name) }
    }

    // MARK: - Matching a reference to an attachment

    /// The media elements whose `src` an embedding may rewrite.
    private static let mediaTags: Set<String> = ["img", "source", "video", "audio", "embed", "iframe"]

    /// The first attachment a source names: by its identifier in the source, by the file's
    /// own path, or by the source's last path component matching the attachment's file name.
    private static func assetIndex(forSource src: String, in assets: [NotesExportAsset]) -> Int? {
        var decoded = decodeEntities(src)
        // Notes' scripting HTML names an attachment's media by content id ("cid:…").
        if decoded.lowercased().hasPrefix("cid:") { decoded = String(decoded.dropFirst(4)) }
        let name = fileNameComponent(decoded)
        for (index, asset) in assets.enumerated() {
            if let identifier = asset.identifier, !identifier.isEmpty,
                decoded.range(of: identifier, options: .caseInsensitive) != nil
            {
                return index
            }
            if let url = asset.url, decoded == url.path || decoded == url.absoluteString {
                return index
            }
            if !name.isEmpty, name == asset.fileName || name == asset.url?.lastPathComponent {
                return index
            }
        }
        return nil
    }

    private static func decodeEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func fileNameComponent(_ source: String) -> String {
        let last = source.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? source
        let unescaped = last.split(separator: "\\", omittingEmptySubsequences: false).last.map(String.init) ?? last
        return unescaped.removingPercentEncoding ?? unescaped
    }

    /// The `src` value range and closing bracket of the media tag starting at `start`, or nil
    /// when the tag there is not a media element with a quoted or bare `src`.
    private static func mediaSource(
        in html: String,
        from start: String.Index
    ) -> (value: Range<String.Index>, end: String.Index)? {
        guard let tagEnd = tagEnd(in: html, from: start) else { return nil }
        var index = html.index(after: start)
        if index < tagEnd, html[index] == "/" { return nil }
        let nameStart = index
        while index < tagEnd, html[index].isLetter || html[index].isNumber { index = html.index(after: index) }
        guard mediaTags.contains(html[nameStart ..< index].lowercased()) else { return nil }
        while index < tagEnd {
            let character = html[index]
            let ahead = String(html[index...].prefix(3)).lowercased()
            if (character.isLetter || character.isNumber)
                && ahead == "src"
                && (index == nameStart || html[html.index(before: index)].isWhitespace)
            {
                var cursor = html.index(index, offsetBy: 3, limitedBy: tagEnd) ?? tagEnd
                while cursor < tagEnd, html[cursor].isWhitespace { cursor = html.index(after: cursor) }
                guard cursor < tagEnd, html[cursor] == "=" else {
                    index = html.index(after: index)
                    continue
                }
                cursor = html.index(after: cursor)
                while cursor < tagEnd, html[cursor].isWhitespace { cursor = html.index(after: cursor) }
                guard cursor < tagEnd else { return nil }
                let quote = html[cursor]
                if quote == "\"" || quote == "'" {
                    let valueStart = html.index(after: cursor)
                    var valueEnd = valueStart
                    while valueEnd < tagEnd, html[valueEnd] != quote { valueEnd = html.index(after: valueEnd) }
                    return valueEnd < tagEnd ? (valueStart ..< valueEnd, tagEnd) : nil
                }
                var valueEnd = cursor
                while valueEnd < tagEnd, !html[valueEnd].isWhitespace, html[valueEnd] != "/" {
                    valueEnd = html.index(after: valueEnd)
                }
                return (cursor ..< valueEnd, tagEnd)
            }
            index = html.index(after: index)
        }
        return nil
    }

    /// The index of the `>` that ends the tag that starts at `start`, skipping quoted values.
    private static func tagEnd(in html: String, from start: String.Index) -> String.Index? {
        var quote: Character?
        var index = html.index(after: start)
        while index < html.endIndex {
            let character = html[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return index
            }
            index = html.index(after: index)
        }
        return nil
    }

    // MARK: - Rendering an embedded or unavailable attachment

    private static func trailingHTML(for asset: NotesExportAsset, uri: String) -> String {
        let name = NotesHTML.escape(asset.displayName)
        let attributeName = NotesHTML.escapeAttribute(asset.displayName)
        let mime = mimeType(for: asset)
        if mime.hasPrefix("image/") {
            return "\n<figure class=\"attachment image\"><img src=\"\(uri)\" alt=\"\(attributeName)\"></figure>"
        }
        if mime.hasPrefix("video/") {
            return
                "\n<figure class=\"attachment video\"><video controls preload=\"metadata\" src=\"\(uri)\"></video></figure>"
        }
        if mime.hasPrefix("audio/") {
            return
                "\n<figure class=\"attachment audio\"><audio controls preload=\"metadata\" src=\"\(uri)\"></audio></figure>"
        }
        if mime == "application/pdf" {
            return
                "\n<figure class=\"attachment pdf\"><iframe src=\"\(uri)\" title=\"\(attributeName)\"></iframe></figure>"
        }
        return "\n<figure class=\"attachment other\"><a href=\"\(uri)\" class=\"file-link\">\(name)</a></figure>"
    }

    private static func unavailableHTML(for asset: NotesExportAsset) -> String {
        "\n<figure class=\"attachment unavailable\"><figcaption>\(NotesHTML.escape(asset.displayName)) unavailable</figcaption></figure>"
    }

    /// The media type of an attachment: its type identifier's known type (the engine's
    /// `UTI_MIME` table), else its file name's extension, else a generic binary type.
    static func mimeType(for asset: NotesExportAsset) -> String {
        if let uti = asset.typeIdentifier?.lowercased(), let mime = utiMimeTypes[uti] { return mime }
        let extensionName =
            (asset.url?.pathExtension.isEmpty == false ? asset.url?.pathExtension : nil)
            ?? (asset.fileName as NSString).pathExtension
        return extensionMimeTypes[extensionName.lowercased()] ?? "application/octet-stream"
    }

    private static let utiMimeTypes: [String: String] = [
        "public.png": "image/png",
        "public.jpeg": "image/jpeg",
        "public.heic": "image/heic",
        "public.tiff": "image/tiff",
        "public.gif": "image/gif",
        "public.svg-image": "image/svg+xml",
        "public.mpeg-4": "video/mp4",
        "public.mpeg-4-audio": "audio/mp4",
        "com.apple.m4a-audio": "audio/mp4",
        "public.mp3": "audio/mpeg",
        "com.adobe.pdf": "application/pdf",
        "public.url": "text/html",
    ]

    private static let extensionMimeTypes: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "heic": "image/heic",
        "heif": "image/heif",
        "tif": "image/tiff",
        "tiff": "image/tiff",
        "svg": "image/svg+xml",
        "mp4": "video/mp4",
        "mov": "video/quicktime",
        "m4a": "audio/mp4",
        "mp3": "audio/mpeg",
        "wav": "audio/wav",
        "pdf": "application/pdf",
        "txt": "text/plain",
        "html": "text/html",
        "htm": "text/html",
    ]
}

enum NotesExporter {
    static func export(_ items: [NotesExportItem], as format: NotesExportFormat) throws -> String {
        switch format {
        case .json: return try json(items)
        case .markdown: return markdown(items)
        case .html: return html(items)
        }
    }

    /// A note as Markdown. A note locked with a password has no text to convert.
    static func markdown(_ item: NotesExportItem) -> String {
        item.isPasswordProtected ? "" : NotesHTMLToMarkdown.markdown(fromHTML: item.bodyHTML)
    }

    static func json(_ items: [NotesExportItem]) throws -> String {
        struct Entry: Encodable {
            let identifier: String?
            let scriptIdentifier: String
            let title: String
            let folder: String
            let account: String
            let created: String?
            let modified: String?
            let plainText: String
            let html: String
            let locked: Bool
        }
        let entries = items.map {
            Entry(
                identifier: $0.uuid,
                scriptIdentifier: $0.id,
                title: $0.title,
                folder: $0.folder,
                account: $0.account,
                created: NotesDates.iso($0.created),
                modified: NotesDates.iso($0.modified),
                plainText: $0.plainText,
                html: $0.bodyHTML,
                locked: $0.isPasswordProtected
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(entries), as: UTF8.self)
    }

    /// Each note as Markdown after a block of front matter, with a line between notes.
    static func markdown(_ items: [NotesExportItem]) -> String {
        items.map { item in
            var front = ["---", "title: \(quoted(item.title))"]
            if let uuid = item.uuid { front.append("id: \(quoted(uuid))") }
            front.append("scriptId: \(quoted(item.id))")
            front.append("folder: \(quoted(item.folder))")
            front.append("account: \(quoted(item.account))")
            if let created = NotesDates.iso(item.created) { front.append("created: \(created)") }
            if let modified = NotesDates.iso(item.modified) { front.append("modified: \(modified)") }
            front.append("---")
            return front.joined(separator: "\n") + "\n\n" + markdown(item) + "\n"
        }.joined(separator: "\n")
    }

    /// One page with a section for each note, titled for the export it is written for.
    static func html(_ items: [NotesExportItem], title: String = "Notes") -> String {
        html(items, title: title, assetsByNoteID: [:]).html
    }

    /// The Downloads HTML page, with each note's attachment files embedded as data where
    /// `assetsByNoteID` provides them, and the names of the attachments that could not be
    /// embedded (missing, too large, or past the embedding budget) kept as references.
    static func downloadsHTML(
        _ items: [NotesExportItem],
        title: String,
        assetsByNoteID: [String: [NotesExportAsset]]
    ) -> (html: String, notEmbeddedAttachments: [String]) {
        html(items, title: title, assetsByNoteID: assetsByNoteID)
    }

    private static func html(
        _ items: [NotesExportItem],
        title: String,
        assetsByNoteID: [String: [NotesExportAsset]]
    ) -> (html: String, notEmbeddedAttachments: [String]) {
        var embedder = NotesHTMLAssetEmbedder()
        var notEmbedded: [String] = []
        let sections = items.map { item -> String in
            let meta = [item.account, item.folder, NotesDates.iso(item.modified)]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")
            var body = item.isPasswordProtected ? "<p>This note is locked with a password.</p>" : item.bodyHTML
            if !item.isPasswordProtected, let assets = assetsByNoteID[item.id], !assets.isEmpty {
                body = embedder.embed(bodyHTML: body, assets: assets)
            }
            return """
                <article data-note-id="\(attribute(item.uuid ?? item.id))" data-note-script-id="\(attribute(item.id))">
                <p><small>\(NotesHTML.escape(meta))</small></p>
                \(body)
                </article>
                """
        }
        notEmbedded = embedder.notEmbeddedAttachments
        return (
            """
            <!DOCTYPE html>
            <html>
            <head><meta charset="utf-8"><title>\(escape(title))</title></head>
            <body>
            \(sections.joined(separator: "\n<hr>\n"))
            </body>
            </html>
            """,
            notEmbedded
        )
    }

    // MARK: - Downloads exports, in the Notes engine's shapes

    /// An export written to the Downloads folder, in the shape the Notes engine's
    /// `notes_export_notes` wrote there: Markdown with an id/folder/modified header per note,
    /// a JSON envelope of format, count, and notes, and an HTML page titled for the export.
    ///
    /// For HTML, `assetsByNoteID` (keyed by each item's scripting id) embeds each note's
    /// attachment files as data, as the engine's HTML export does; an attachment whose file
    /// is missing or too large keeps the body's own reference (or, when the body names no
    /// media for it, an unavailable figure) and is named in the returned
    /// `notEmbeddedAttachments`, so the degradation is never silent.
    static func downloadsExport(
        _ items: [NotesExportItem],
        as format: NotesExportFormat,
        title: String,
        assetsByNoteID: [String: [NotesExportAsset]] = [:]
    ) throws -> (content: String, notEmbeddedAttachments: [String]) {
        switch format {
        case .json: return (try downloadsJSON(items), [])
        case .markdown: return (downloadsMarkdown(items), [])
        case .html:
            let page = downloadsHTML(items, title: title, assetsByNoteID: assetsByNoteID)
            return (page.html, page.notEmbeddedAttachments)
        }
    }

    /// The engine's `render_markdown_export` (MIT, Federico Viticci;
    /// see App/THIRD-PARTY-NOTICES.md), over notes read through scripting.
    static func downloadsMarkdown(_ items: [NotesExportItem]) -> String {
        let chunks = items.map { item in
            var lines = [
                "# \(item.title)",
                "",
                "- ID: \(item.uuid ?? item.id)",
                "- Folder: \(item.folder)",
                "- Modified: \(NotesDates.iso(item.modified) ?? "")",
            ]
            if item.attachmentCount > 0 {
                lines.append("- Attachments: \(item.attachmentCount)")
            }
            lines.append(contentsOf: ["", bodyWithoutTitleLine(markdown(item), title: item.title)])
            return lines.joined(separator: "\n")
        }
        return chunks.isEmpty ? "" : chunks.joined(separator: "\n\n---\n\n") + "\n"
    }

    /// Drops the body's first line when it repeats the export heading, as the engine does:
    /// Notes takes a note's title from its first line, so the body starts with the title again.
    static func bodyWithoutTitleLine(_ body: String, title: String) -> String {
        guard !title.isEmpty else { return body }
        let firstLine: String
        let rest: Substring
        if let newline = body.firstIndex(of: "\n") {
            firstLine = String(body[..<newline])
            rest = body[body.index(after: newline)...]
        } else {
            firstLine = body
            rest = ""
        }
        guard firstLine == "# \(title)" || firstLine == title else { return body }
        return rest.hasPrefix("\n") ? String(rest.dropFirst()) : String(rest)
    }

    /// The engine's JSON envelope: format, count, and the notes with what scripting reads of them.
    static func downloadsJSON(_ items: [NotesExportItem]) throws -> String {
        struct Entry: Encodable {
            let id: String
            let identifier: String?
            let scriptIdentifier: String
            let title: String
            let folder: String
            let account: String
            let created: String?
            let modified: String?
            let markdown: String
            let plainText: String
            let html: String
            let locked: Bool
            let attachmentCount: Int
        }
        struct Envelope: Encodable {
            let format: String
            let count: Int
            let notes: [Entry]
        }
        let entries = items.map {
            Entry(
                id: $0.uuid ?? $0.id,
                identifier: $0.uuid,
                scriptIdentifier: $0.id,
                title: $0.title,
                folder: $0.folder,
                account: $0.account,
                created: NotesDates.iso($0.created),
                modified: NotesDates.iso($0.modified),
                markdown: markdown($0),
                plainText: $0.plainText,
                html: $0.bodyHTML,
                locked: $0.isPasswordProtected,
                attachmentCount: $0.attachmentCount
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(
            decoding: try encoder.encode(Envelope(format: "json", count: entries.count, notes: entries)),
            as: UTF8.self
        ) + "\n"
    }

    private static func escape(_ text: String) -> String {
        NotesHTML.escape(text)
    }

    private static func attribute(_ text: String) -> String {
        NotesHTML.escape(text).replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// A string in double quotes, which is valid YAML and JSON.
    private static func quoted(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text), let string = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return string.replacingOccurrences(of: "\\/", with: "/")
    }
}

// MARK: - Template rendering

/// One note the template exporter could not render in full, in the shape the
/// Notes engine's `notesctl export --template` warnings take: a code, a
/// message, the note it concerns, and the attachment when there is one. The
/// export continues past a warning; it does not abort.
/// Ported from the Notes engine's `template_render.py` (MIT, Federico Viticci;
/// see App/THIRD-PARTY-NOTICES.md).
struct NotesTemplateWarning: Equatable, Sendable {
    let code: String
    let message: String
    let noteId: String?
    let attachmentIdentifier: String?

    init(code: String, message: String, noteId: String? = nil, attachmentIdentifier: String? = nil) {
        self.code = code
        self.message = message
        self.noteId = noteId
        self.attachmentIdentifier = attachmentIdentifier
    }
}

/// What a templated export produced: the Markdown, the asset files it wrote or
/// referenced (absolute paths, in the order they were first used), its
/// warnings, how many notes it rendered, and the template's name.
struct NotesTemplateRenderResult: Equatable, Sendable {
    let markdown: String
    let assets: [String]
    let warnings: [NotesTemplateWarning]
    let count: Int
    let templateName: String
}

/// Renders notes with a validated export template: the rule modes, block and
/// inline formatting, attachment placement, and asset handling of the Notes
/// engine's template renderer, over note records shaped like the engine's
/// note dictionaries (`id`, `identifier`, `title`, `tags`, `blocks` with
/// `runs`, `attachments`, `tokenRuns`).
///
/// Ported from the engine's `template_render.py` (MIT, Federico Viticci; see
/// App/THIRD-PARTY-NOTICES.md), which itself reads the template grammar
/// `NotesTemplates` validates. The engine decodes table and drawing blobs
/// itself; here a record carries the decode when a caller made one (`rows`
/// for a table, `svg` for a drawing, as `topoRecord` below builds them), and
/// a table or drawing with neither warns `table_decode_failed` /
/// `drawing_decode_failed` and is omitted instead of fabricated, mirroring
/// the engine's warnings. Hosted capability outputs are
/// not modelled: asset files are written directly, with the engine's direct
/// mode protections (no writing through a symlinked assets root or onto a
/// symlinked destination, and a template assets directory that escapes the
/// output folder refuses the export).
enum NotesTemplateExporter {
    /// Renders `records` with `template` (validated and normalized first, so
    /// an invalid template throws `NotesWriteError.invalid` with the paths
    /// that failed, before anything is rendered or written).
    ///
    /// `outputParent` is the folder the Markdown file will be written to, when
    /// one is known: a template's assets directory is resolved inside it, and
    /// relative asset paths are written against it. `explicitAssetsDirectory`
    /// is an assets folder chosen by the caller, which a template directory
    /// does not override. With neither, asset files have no home: `copy` falls
    /// back to referencing the source file, as the engine does for standard
    /// output, and a generated drawing warns `assets_dir_required`.
    static func render(
        template rawTemplate: [String: Any],
        records: [[String: Any]],
        exportStem: String = "notesctl-export",
        outputParent: URL? = nil,
        explicitAssetsDirectory: URL? = nil,
        sampleMode: Bool = false
    ) throws -> NotesTemplateRenderResult {
        try Renderer(
            template: NotesTemplates.validated(rawTemplate),
            exportStem: exportStem,
            outputParent: outputParent,
            explicitAssetsDirectory: explicitAssetsDirectory,
            sampleMode: sampleMode
        ).run(records: records)
    }

    /// Renders scripting export items through the record form above. Scripting
    /// reports no blocks, runs, or tags, so each record falls back to the
    /// engine's body fallback (the note's Markdown with its title line
    /// dropped, which the title fallback then restores as a heading); the
    /// template's header, footer, separator, and body rules still apply.
    /// Attachments come from `assetsByNoteID` when a caller fetched their
    /// files, and trail the body as unplaced attachments, as the engine
    /// renders attachments no marker placed.
    static func render(
        template rawTemplate: [String: Any],
        items: [NotesExportItem],
        assetsByNoteID: [String: [NotesExportAsset]] = [:],
        exportStem: String = "notesctl-export",
        outputParent: URL? = nil,
        explicitAssetsDirectory: URL? = nil
    ) throws -> NotesTemplateRenderResult {
        try render(
            template: rawTemplate,
            records: records(from: items, assetsByNoteID: assetsByNoteID),
            exportStem: exportStem,
            outputParent: outputParent,
            explicitAssetsDirectory: explicitAssetsDirectory
        )
    }

    /// The engine-shaped records for scripting export items, as `render`
    /// above consumes them.
    static func records(
        from items: [NotesExportItem],
        assetsByNoteID: [String: [NotesExportAsset]] = [:]
    ) -> [[String: Any]] {
        items.map { item in
            var record: [String: Any] = [
                "title": item.title,
                "folder": item.folder,
                "account": item.account,
                "tags": [String](),
                "blocks": [[String: Any]](),
                "attachments": (assetsByNoteID[item.id] ?? []).map(attachmentRecord),
                "tokenRuns": [[String: Any]](),
                "body": NotesExporter.bodyWithoutTitleLine(
                    NotesExporter.markdown(item),
                    title: item.title
                ),
            ]
            if let uuid = item.uuid {
                record["id"] = uuid
                record["identifier"] = uuid
            } else {
                record["id"] = item.id
            }
            if let created = NotesDates.iso(item.created) { record["created"] = created }
            if let modified = NotesDates.iso(item.modified) { record["modified"] = modified }
            return record
        }
    }

    private static func attachmentRecord(_ asset: NotesExportAsset) -> [String: Any] {
        var record: [String: Any] = [
            "kind": attachmentKind(for: asset),
            "filename": asset.fileName,
            "uti": asset.typeIdentifier ?? "",
        ]
        if let identifier = asset.identifier, !identifier.isEmpty {
            record["identifier"] = identifier
        }
        if let url = asset.url {
            record["paths"] = [url.path]
        }
        return record
    }

    private static func attachmentKind(for asset: NotesExportAsset) -> String {
        let uti = (asset.typeIdentifier ?? "").lowercased()
        let mime = NotesHTMLAssetEmbedder.mimeType(for: asset)
        if uti.contains("table") { return "table" }
        if uti == "com.apple.paper" || uti.contains("drawing") || uti.contains("pencilkit") {
            return "drawing"
        }
        if mime.hasPrefix("image/") { return "image" }
        if mime.hasPrefix("audio/") { return "audio" }
        if mime.hasPrefix("video/") { return "video" }
        if mime == "application/pdf" { return "pdf" }
        if uti == "public.url" { return "url" }
        return "other"
    }

    // MARK: - Records from TopoText

    /// The engine-shaped record of a note read from the Notes database through
    /// TopoText, as `render` consumes it: the note's typed blocks (the same
    /// builder `notes_read` formats as blocks), its tags, and its attachments
    /// in first-seen body order with the metadata the renderer places them by
    /// — identifier, numeric id and kind where the caller resolved them, file
    /// name, title, URL, and the file `fileURLs` found for the asset resolver
    /// (keyed by uppercased attachment UUID; an attachment with no entry has
    /// no readable file and renders a `missing_asset` warning). Inline
    /// attachments become token runs. A table attachment carries its decoded
    /// `rows` when TopoText decoded its cells, and a drawing carries `svg`
    /// when `drawingSVG` (keyed likewise) decoded its strokes; without them
    /// the renderer warns and omits, as the engine does for a blob it cannot
    /// decode. Nothing here fabricates a decode.
    static func topoRecord(
        identifier: String,
        numericID: Int64?,
        title: String,
        folder: String,
        account: String,
        created: Date?,
        modified: Date?,
        tags: [String],
        folderIdentifier: String?,
        content: TopoText.Note.Content,
        fileURLs: [String: URL] = [:],
        attachmentNumericIDs: [String: Int64] = [:],
        drawingSVG: [String: String] = [:]
    ) -> [String: Any] {
        let blocks = noteBlocks(in: content, identifier: identifier, folderIdentifier: folderIdentifier)
            .compactMap { NotesOrganizeTools.templatePlain($0) as? [String: Any] }
        var attachments: [[String: Any]] = []
        var tokenRuns: [[String: Any]] = []
        var seenAttachments: Set<TopoText.Note.Attachment.ID> = []
        var seenTokens: Set<TopoText.Note.Attachment.ID> = []
        for paragraph in content.paragraphs {
            for attachment in paragraph.runs.compactMap(\.attachment) {
                let key = attachment.id.description.uppercased()
                if attachment.kind.isInline {
                    guard seenTokens.insert(attachment.id).inserted else { continue }
                    var token: [String: Any] = [
                        "identifier": attachment.id.description,
                        "uti": attachment.typeIdentifier ?? "",
                    ]
                    if let displayText = attachment.displayText {
                        token["displayText"] = displayText
                        token["altText"] = displayText
                    }
                    if let tokenContent = attachment.tokenIdentifier ?? attachment.displayText {
                        token["tokenContentIdentifier"] = tokenContent
                    }
                    tokenRuns.append(token)
                    continue
                }
                guard seenAttachments.insert(attachment.id).inserted else { continue }
                attachments.append(
                    topoAttachmentRecord(
                        attachment,
                        fileURL: fileURLs[key],
                        numericID: attachmentNumericIDs[key],
                        svg: drawingSVG[key]
                    )
                )
            }
        }
        var record: [String: Any] = [
            "id": numericID.map { NSNumber(value: $0) } ?? identifier,
            "identifier": identifier,
            "title": title,
            "folder": folder,
            "account": account,
            "tags": tags,
            "blocks": blocks,
            "attachments": attachments,
            "tokenRuns": tokenRuns,
            "markdown": content.markdown(),
        ]
        if let created = NotesDates.iso(created) { record["created"] = created }
        if let modified = NotesDates.iso(modified) { record["modified"] = modified }
        return record
    }

    private static func topoAttachmentRecord(
        _ attachment: TopoText.Note.Attachment,
        fileURL: URL?,
        numericID: Int64?,
        svg: String?
    ) -> [String: Any] {
        let uti = attachment.typeIdentifier ?? ""
        var record: [String: Any] = [
            "identifier": attachment.id.description,
            "kind": topoAttachmentKind(uti: uti, kind: attachment.kind),
            "uti": uti,
        ]
        if let numericID { record["id"] = NSNumber(value: numericID) }
        let fileName = attachment.fileName ?? attachment.title ?? fileURL?.lastPathComponent ?? ""
        if !fileName.isEmpty { record["filename"] = fileName }
        if let title = attachment.title, !title.isEmpty { record["title"] = title }
        if let url = attachment.url { record["url"] = url.absoluteString }
        if let fileURL { record["paths"] = [fileURL.path] }
        if attachment.kind == .table, let table = attachment.table, !table.rows.isEmpty {
            record["rows"] = table.rows.map { row in row.map(tableCellText) }
        }
        if let svg, !svg.isEmpty { record["svg"] = svg }
        return record
    }

    /// The engine's `classify_attachment_kind` (MIT, Federico Viticci; see
    /// App/THIRD-PARTY-NOTICES.md): the kind from the attachment's type
    /// identifier. TopoText's kind, which it derives from the same identifier,
    /// stands in only when the identifier is missing.
    private static func topoAttachmentKind(uti: String, kind: TopoText.Note.Attachment.Kind) -> String {
        let lowered = uti.lowercased()
        if lowered.isEmpty {
            switch kind {
            case .image: return "image"
            case .pdf: return "pdf"
            case .audio: return "audio"
            case .video: return "video"
            case .drawing: return "drawing"
            case .table: return "table"
            case .scannedDocument: return "scan"
            case .webLink: return "url"
            default: return "other"
            }
        }
        if lowered == "public.url" || lowered.hasPrefix("public.url") { return "url" }
        if lowered.contains("audio") || lowered == "public.mp3" { return "audio" }
        if lowered.contains("video") || lowered.contains("movie") || lowered.hasPrefix("public.mpeg")
            || lowered == "public.avi"
        {
            return "video"
        }
        if lowered.contains("pdf") || lowered == "com.adobe.pdf" { return "pdf" }
        if lowered == "com.apple.paper" || lowered.contains("drawing") || lowered.contains("pencilkit") {
            return "drawing"
        }
        if lowered.contains("scan") { return "scan" }
        if lowered.contains("table") || lowered.contains("mergable") { return "table" }
        if lowered.contains("map") { return "map" }
        if lowered.contains("image") || lowered == "public.tiff" || lowered == "public.heif"
            || lowered == "com.compuserve.gif" || lowered == "org.webmproject.webp"
            || lowered == "com.microsoft.bmp" || lowered.hasPrefix("public.jpeg")
            || lowered.hasPrefix("public.png") || lowered.hasPrefix("public.heic")
        {
            return "image"
        }
        return "other"
    }

    /// Renders the comprehensive in-memory preview note the engine's
    /// `render_sample_template` renders, with no file writes: the same sample
    /// record, in sample mode, for every construct the template rules cover.
    static func sample(template rawTemplate: [String: Any]) throws -> NotesTemplateRenderResult {
        let normalized = try NotesTemplates.validated(rawTemplate)
        let rendered = try Renderer(
            template: normalized,
            exportStem: "notesctl-export",
            outputParent: nil,
            explicitAssetsDirectory: nil,
            sampleMode: true
        ).run(records: [sampleRecord()])
        // The engine's sample result reports no assets or warnings.
        return NotesTemplateRenderResult(
            markdown: rendered.markdown,
            assets: [],
            warnings: [],
            count: 1,
            templateName: rendered.templateName
        )
    }

    /// The sample note the preview renders, as the engine builds it.
    static func sampleRecord() -> [String: Any] {
        func run(_ text: String) -> [String: Any] { ["text": text] }
        return [
            "id": 42,
            "identifier": "SAMPLE-NOTE-UUID",
            "title": "Template Preview",
            "folder": "Samples",
            "account": "iCloud",
            "created": "2026-07-10T10:00:00+02:00",
            "modified": "2026-07-10T10:05:00+02:00",
            "tags": ["preview", "notesctl"],
            "blocks": [
                ["style": "title", "text": "Template Preview", "runs": [run("Template Preview")]] as [String: Any],
                ["style": "heading", "text": "Blocks", "runs": [run("Blocks")]] as [String: Any],
                [
                    "style": "body",
                    "text": "Bold, italic, underline, strike, color, link, and blue highlight.",
                    "runs": [
                        ["text": "Bold", "bold": true] as [String: Any],
                        run(", "),
                        ["text": "italic", "italic": true] as [String: Any],
                        run(", "),
                        ["text": "underline", "underlined": true] as [String: Any],
                        run(", "),
                        ["text": "strike", "strikethrough": true] as [String: Any],
                        run(", "),
                        ["text": "color", "color": "#3366FF"] as [String: Any],
                        run(", "),
                        ["text": "link", "link": "https://example.com"] as [String: Any],
                        run(", and "),
                        ["text": "blue highlight", "highlight": "Blue", "bold": true] as [String: Any],
                        run("."),
                    ],
                ] as [String: Any],
                [
                    "style": "body", "text": "A quoted paragraph",
                    "runs": [run("A quoted paragraph")], "blockQuote": true,
                ] as [String: Any],
                ["style": "bulleted", "text": "Bulleted item", "runs": [run("Bulleted item")]] as [String: Any],
                ["style": "dashed", "text": "Dashed item", "runs": [run("Dashed item")]] as [String: Any],
                ["style": "numbered", "text": "Numbered item", "runs": [run("Numbered item")]] as [String: Any],
                [
                    "style": "checklist", "text": "Completed", "checked": true,
                    "runs": [run("Completed")],
                ] as [String: Any],
                [
                    "style": "checklist", "text": "Open", "checked": false,
                    "runs": [run("Open")],
                ] as [String: Any],
                [
                    "style": "monospaced", "text": "let preview = true",
                    "runs": [run("let preview = true")],
                ] as [String: Any],
                [
                    "style": "body",
                    "text": "x2 and H2O",
                    "runs": [
                        run("x"),
                        ["text": "2", "superscript": 1] as [String: Any],
                        run(" and H"),
                        ["text": "2", "superscript": -1] as [String: Any],
                        run("O"),
                    ],
                ] as [String: Any],
                [
                    "style": "body",
                    "text": "\u{FFFC}",
                    "lineBreaksBefore": 1,
                    "alignment": "left",
                    "indent": 0,
                    "blockQuote": false,
                    "runs": [
                        [
                            "text": "[attachment]",
                            "attachmentMarker": true,
                            "attachmentIdentifier": "SAMPLE-RICH-LINK-IMAGE",
                            "attachmentUti": "public.url",
                        ] as [String: Any]
                    ],
                ] as [String: Any],
                [
                    "style": "body",
                    "text": "A rich-link image caption",
                    "lineBreaksBefore": 1,
                    "alignment": "left",
                    "indent": 0,
                    "blockQuote": false,
                    "runs": [
                        ["text": "A rich-link ", "italic": true] as [String: Any],
                        ["text": "image caption", "italic": true] as [String: Any],
                    ],
                ] as [String: Any],
            ],
            "attachments": [
                [
                    "identifier": "SAMPLE-RICH-LINK-IMAGE",
                    "kind": "url",
                    "uti": "public.url",
                    "title": "Rich-link preview image",
                    "url": "https://example.com/template-preview.png?size=large#preview",
                ] as [String: Any],
                [
                    "identifier": "SAMPLE-IMAGE",
                    "kind": "image",
                    "uti": "public.png",
                    "filename": "sample image.png",
                    "__samplePath": "sample-assets/sample image.png",
                ] as [String: Any],
                [
                    "identifier": "SAMPLE-TABLE",
                    "kind": "table",
                    "uti": "com.apple.notes.table",
                    "__sampleContent": "| Feature | Status |\n| --- | --- |\n| Templates | Ready |",
                ] as [String: Any],
                [
                    "identifier": "SAMPLE-DRAWING",
                    "kind": "drawing",
                    "uti": "com.apple.paper",
                    "filename": "sample drawing.svg",
                    "__samplePath": "sample-assets/sample drawing.svg",
                ] as [String: Any],
                [
                    "identifier": "SAMPLE-FILE",
                    "kind": "pdf",
                    "uti": "com.adobe.pdf",
                    "filename": "sample.pdf",
                    "__samplePath": "sample-assets/sample.pdf",
                ] as [String: Any],
            ],
        ]
    }

    // MARK: - Renderer

    private final class Renderer {
        private let template: [String: Any]
        private let rules: [String: [String: Any]]
        private let exportStem: String
        private let outputParent: URL?
        private let explicitAssetsDirectory: URL?
        private let sampleMode: Bool

        private(set) var assets: [String] = []
        private(set) var warnings: [NotesTemplateWarning] = []
        private var assetSet: Set<String> = []
        private var reservedDestinations: Set<String> = []
        private var roots: [AttachmentBox] = []
        private var attachmentByIdentifier: [String: AttachmentBox] = [:]
        private var tokenByIdentifier: [String: [String: Any]] = [:]
        private var richLinkImageCaptions: [String: String] = [:]
        private var placed: Set<String> = []
        private var note: [String: Any] = [:]
        private var objectCounter = 0

        init(
            template: [String: Any],
            exportStem: String,
            outputParent: URL?,
            explicitAssetsDirectory: URL?,
            sampleMode: Bool
        ) {
            self.template = template
            self.rules = (template["rules"] as? [String: Any] ?? [:]).mapValues {
                $0 as? [String: Any] ?? [:]
            }
            self.exportStem = exportStem
            self.outputParent = outputParent
            self.explicitAssetsDirectory = explicitAssetsDirectory
            self.sampleMode = sampleMode
        }

        func run(records: [[String: Any]]) throws -> NotesTemplateRenderResult {
            var parts: [String] = []
            for (index, record) in records.enumerated() {
                if index > 0 {
                    // A separator introduces the following note, so its
                    // placeholders resolve against that note.
                    note = record
                    parts.append(try applyRule("document.separator", "", context(record)))
                }
                parts.append(try renderNote(record))
            }
            var markdown = parts.joined()
            if !markdown.isEmpty, !markdown.hasSuffix("\n") { markdown += "\n" }
            let name = configString(template["name"])
            return NotesTemplateRenderResult(
                markdown: markdown,
                assets: assets,
                warnings: warnings,
                count: records.count,
                templateName: name.isEmpty ? "standard-markdown" : name
            )
        }

        private func renderNote(_ record: [String: Any]) throws -> String {
            note = record
            roots = creationOrder(dictList(record["attachments"])).map(attachmentBox)
            let flattened = roots.flatMap(flatten)
            var byIdentifier: [String: AttachmentBox] = [:]
            for box in flattened {
                if truthy(box.value["identifier"]) {
                    byIdentifier[configString(box.value["identifier"]).lowercased()] = box
                }
            }
            attachmentByIdentifier = byIdentifier
            var tokens: [String: [String: Any]] = [:]
            for token in dictList(record["tokenRuns"]) where truthy(token["identifier"]) {
                tokens[configString(token["identifier"]).lowercased()] = token
            }
            tokenByIdentifier = tokens
            placed = []

            var blocks = dictList(record["blocks"])
            if blocks.isEmpty {
                var body = pyStr(firstTruthy(record["body"], record["markdown"]))
                let title = pyStr(record["title"])
                if !title.isEmpty, body.hasPrefix(title + "\n") {
                    body = String(body.dropFirst(title.count + 1))
                }
                if !body.isEmpty {
                    blocks.append(["style": "body", "text": body])
                }
            }
            if truthyOption("titleFallback", default: true) {
                let hasTitle = blocks.contains { blockKind($0) == "title" }
                let title = pyStr(record["title"])
                let firstContent = blocks.first {
                    !blockPlainText($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                let titleIsFirst = firstContent.map { blockMatchesTitle($0, title: title) } ?? false
                if !title.isEmpty, !hasTitle, !titleIsFirst {
                    blocks.insert(
                        ["style": "title", "text": title, "runs": [["text": title] as [String: Any]]],
                        at: 0
                    )
                }
            }

            var body = try renderBlocks(blocks)
            var trailing: [String] = []
            for box in roots {
                if placed.contains(box.key) || isTokenAttachment(box.value) { continue }
                placed.insert(box.key)
                let rendered = try renderAttachment(box)
                if !rendered.isEmpty { trailing.append(rendered) }
            }
            if !trailing.isEmpty {
                body = Self.joinSections([body] + trailing, separator: "\n\n")
            }
            let header = try applyRule("document.header", "", context(record))
            let footer = try applyRule("document.footer", "", context(record))
            return header + body + footer
        }

        private func renderBlocks(_ input: [Any]) throws -> String {
            let blocks = mergeCodeBlocks(input.map { $0 as? [String: Any] ?? [:] })
            let pairing = richLinkImageCaptionPairing(blocks)
            richLinkImageCaptions = pairing.captions
            let consumed = pairing.consumed

            var rendered: [(output: String, join: String, group: String)] = []
            var numbers: [Int] = []
            var widths: [Int] = []
            for (blockIndex, block) in blocks.enumerated() where !consumed.contains(blockIndex) {
                let position = blockIndex + 1
                let kind = blockKind(block)
                if isDividerBlock(block) {
                    numbers.removeAll()
                    widths.removeAll()
                    rendered.append(("---", "paragraph", "divider"))
                    continue
                }
                let indent = boundedIndent(block["indent"])
                if listKinds.contains(kind) {
                    if numbers.count > indent + 1 {
                        numbers.removeSubrange((indent + 1) ..< numbers.count)
                        widths.removeSubrange((indent + 1) ..< widths.count)
                    }
                    while numbers.count <= indent {
                        numbers.append(0)
                        widths.append(2)
                    }
                    numbers[indent] = kind == "numbered" ? numbers[indent] + 1 : 0
                } else {
                    numbers.removeAll()
                    widths.removeAll()
                }
                let index = kind == "numbered" ? numbers[indent] : position

                let ruleID = blockRuleID(kind: kind, block: block)
                let inline: String
                if kind == "code" {
                    inline = codeText(block)
                } else {
                    inline = try renderBlockContent(block)
                }
                var output = try applyRule(
                    ruleID,
                    inline,
                    context(block, content: inline, index: index, checked: truthy(block["checked"]))
                )
                var join = configString(rule(ruleID)["join"])
                if join.isEmpty { join = "paragraph" }
                var group = listKinds.contains(kind) ? kind : ruleID
                if listKinds.contains(kind) {
                    widths[indent] = listMarkerWidth(of: output) ?? 2
                }

                if truthy(block["blockQuote"]) || kind == "quote" {
                    output = try applyRule("paragraph.quote", output, context(block, content: output, index: index))
                    let quoteJoin = configString(rule("paragraph.quote")["join"])
                    join = quoteJoin.isEmpty ? "paragraph" : quoteJoin
                    group = "quote"
                }

                if !output.isEmpty, indent > 0 {
                    let prefix =
                        listKinds.contains(kind)
                        ? String(repeating: " ", count: widths.prefix(indent).reduce(0, +))
                        : "  "
                    output =
                        output
                        .components(separatedBy: "\n")
                        .map { $0.isEmpty ? $0 : prefix + $0 }
                        .joined(separator: "\n")
                }
                if !output.isEmpty {
                    rendered.append((output, join, group))
                }
            }

            guard let first = rendered.first else { return "" }
            var out = first.output
            for (previous, current) in zip(rendered, rendered.dropFirst()) {
                let sameLine = previous.join == "line" && current.join == "line" && previous.group == current.group
                out += (sameLine ? "\n" : "\n\n") + current.output
            }
            return out
        }

        // MARK: Rich-link image captions

        private func richLinkImageCaptionPairing(
            _ blocks: [[String: Any]]
        ) -> (captions: [String: String], consumed: Set<Int>) {
            guard truthyOption("richLinkImages", default: false),
                configString(optionValue("richLinkImageCaption")) == "followingItalicParagraph",
                configString(rule("attachment.url.image")["mode"]) != "omit",
                blocks.count > 1
            else { return ([:], []) }
            var captions: [String: String] = [:]
            var consumed: Set<Int> = []
            for index in 0 ..< (blocks.count - 1) {
                guard let box = standaloneAttachment(for: blocks[index]),
                    isRichLinkImageAttachment(box.value),
                    let caption = italicCaptionText(blocks[index + 1]),
                    captions[box.key] == nil
                else { continue }
                captions[box.key] = caption
                consumed.insert(index + 1)
            }
            return (captions, consumed)
        }

        private func standaloneAttachment(for block: [String: Any]) -> AttachmentBox? {
            guard isOrdinaryBodyBlock(block), let runs = block["runs"] as? [Any], !runs.isEmpty else {
                return nil
            }
            var markerIdentifier: String?
            var markerCount = 0
            for raw in runs {
                guard let run = raw as? [String: Any] else { return nil }
                let text = pyStr(run["text"])
                let identifier = pyStr(run["attachmentIdentifier"])
                let isMarker = truthy(run["attachmentMarker"]) && (text == "[attachment]" || text == "\u{FFFC}")
                if isMarker {
                    if identifier.isEmpty { return nil }
                    markerCount += 1
                    markerIdentifier = identifier
                    continue
                }
                if truthy(run["attachmentIdentifier"]) || truthy(run["attachmentUti"])
                    || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    return nil
                }
            }
            // The engine removes the first raw glyph, then the first bracketed
            // marker, in that order.
            var withoutMarker = removingFirst(blockPlainText(block), needle: "\u{FFFC}")
            withoutMarker = removingFirst(withoutMarker, needle: "[attachment]")
            guard markerCount == 1,
                withoutMarker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let identifier = markerIdentifier
            else { return nil }
            return attachmentByIdentifier[identifier.lowercased()]
        }

        private func italicCaptionText(_ block: [String: Any]) -> String? {
            guard isOrdinaryBodyBlock(block) else { return nil }
            let breaks = block["lineBreaksBefore"]
            if NotesTemplates.isBoolean(breaks ?? false) { return nil }
            guard numericEquals(breaks, 1) else { return nil }
            guard let runs = block["runs"] as? [Any], !runs.isEmpty else { return nil }

            var parts: [String] = []
            var hasNonWhitespace = false
            for raw in runs {
                guard let run = raw as? [String: Any] else { return nil }
                let text = pyStr(run["text"])
                if truthy(run["attachmentMarker"]) || truthy(run["attachmentIdentifier"])
                    || truthy(run["attachmentUti"]) || text.contains("\u{FFFC}")
                {
                    return nil
                }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    hasNonWhitespace = true
                    if !truthy(run["italic"]) { return nil }
                }
                parts.append(text)
            }
            guard hasNonWhitespace else { return nil }
            return parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private func isOrdinaryBodyBlock(_ block: [String: Any]) -> Bool {
            guard blockKind(block) == "body", !truthy(block["blockQuote"]) else { return false }
            let indent = block["indent"]
            if indent == nil || indent is NSNull { return true }
            if NotesTemplates.isBoolean(indent ?? false) { return false }
            return numericEquals(indent, 0)
        }

        // MARK: Block helpers

        private let listKinds: Set<String> = ["bulleted", "dashed", "numbered", "checklist"]

        private func blockKind(_ block: [String: Any]) -> String {
            var kind = pyStr(firstTruthy(block["type"], block["style"]))
            if kind.isEmpty { kind = "body" }
            if kind == "monospaced" { return "code" }
            if kind == "paragraph" { return "body" }
            return kind
        }

        private func blockRuleID(kind: String, block: [String: Any]) -> String {
            if kind == "quote" { return "block.body" }
            if kind == "checklist" {
                return "block.checklist.\(truthy(block["checked"]) ? "checked" : "unchecked")"
            }
            if ["title", "heading", "subheading", "body", "bulleted", "dashed", "numbered", "code"].contains(kind) {
                return "block.\(kind)"
            }
            return "block.body"
        }

        private func blockPlainText(_ block: [String: Any]) -> String {
            if let text = block["text"], !(text is NSNull) {
                return pyStr(text)
            }
            if let runs = block["runs"] as? [Any] {
                return runs.compactMap { $0 as? [String: Any] }.map { pyStr($0["text"]) }.joined()
            }
            return ""
        }

        private func blockMatchesTitle(_ block: [String: Any], title: String) -> Bool {
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTitle.isEmpty else { return false }
            let plain = blockPlainText(block).trimmingCharacters(in: .whitespacesAndNewlines)
            let blockText =
                plain.components(separatedBy: "\n").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if blockText == trimmedTitle { return true }
            if trimmedTitle.count == 160, blockText.hasPrefix(trimmedTitle) { return true }
            let ellipsisPrefix = trimmedTitle.hasSuffix("\u{2026}") ? String(trimmedTitle.dropLast()) : ""
            return ellipsisPrefix.count == 67 && blockText.count > ellipsisPrefix.count
                && blockText.hasPrefix(ellipsisPrefix)
        }

        private func isDividerBlock(_ block: [String: Any]) -> Bool {
            let runs = block["runs"] as? [Any] ?? []
            let remainder = pyStr(block["text"])
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard runs.count == 1, remainder.isEmpty,
                let run = runs.first as? [String: Any]
            else { return false }
            return pyStr(run["attachmentUti"]) == "com.apple.notes.inlinetextattachment.dividerline"
        }

        private func isCodeBlock(_ block: [String: Any]) -> Bool {
            let kind = pyStr(firstTruthy(block["type"], block["style"]))
            return kind == "monospaced" || kind == "code"
        }

        private func codeBlockRuns(_ block: [String: Any]) -> [[String: Any]] {
            if let runs = block["runs"] as? [Any], !runs.isEmpty {
                return runs.compactMap { $0 as? [String: Any] }
            }
            let text = block["text"]
            return truthy(text) ? [["text": pyStr(text)]] : []
        }

        private func mergeCodeBlocks(_ blocks: [[String: Any]]) -> [[String: Any]] {
            var merged: [[String: Any]] = []
            var previous: [String: Any]?
            for block in blocks {
                guard isCodeBlock(block) else {
                    merged.append(block)
                    previous = nil
                    continue
                }
                let breaks = block["lineBreaksBefore"]
                let continues =
                    previous != nil
                    && boundedIndent(previous?["indent"]) == boundedIndent(block["indent"])
                    && truthy(previous?["blockQuote"]) == truthy(block["blockQuote"])
                    && (intStrict(breaks) == nil || (intStrict(breaks) ?? 0) <= 1
                        || !truthy(previous?["text"]) || !truthy(block["text"]))
                if continues {
                    var head = merged[merged.count - 1]
                    if truthy(head["runs"]) || truthy(block["runs"]) {
                        head["runs"] = codeBlockRuns(head) + [["text": "\n"]] + codeBlockRuns(block)
                    }
                    head["text"] = pyStr(head["text"]) + "\n" + pyStr(block["text"])
                    merged[merged.count - 1] = head
                } else {
                    merged.append(block)
                }
                previous = block
            }
            return merged
        }

        private func codeText(_ block: [String: Any]) -> String {
            guard let rawRuns = block["runs"] as? [Any], !rawRuns.isEmpty else {
                return pyStr(block["text"]).replacingOccurrences(of: "\u{FFFC}", with: "")
            }
            var parts: [String] = []
            for raw in rawRuns {
                guard let run = raw as? [String: Any] else { continue }
                let text = pyStr(run["text"])
                if truthy(run["attachmentMarker"]), text == "[attachment]" || text == "\u{FFFC}" {
                    continue
                }
                parts.append(text.replacingOccurrences(of: "\u{FFFC}", with: ""))
            }
            return parts.joined()
        }

        private func renderBlockContent(_ block: [String: Any]) throws -> String {
            if let runs = block["runs"] as? [Any], !runs.isEmpty {
                return try renderRuns(runs)
            }
            return try replaceAttachmentMarkers(pyStr(block["text"]))
        }

        // MARK: Runs

        private func renderRuns(_ runs: [Any]) throws -> String {
            var parts: [String] = []
            var linked: [(run: [String: Any], text: String)] = []
            func flushLinked() throws {
                if !linked.isEmpty {
                    parts.append(try renderTextRuns(linked))
                    linked = []
                }
            }
            for run in coalesceRuns(runs) {
                let attachmentID = run["attachmentIdentifier"]
                let attachmentUti = pyStr(run["attachmentUti"])
                if truthy(attachmentID) || attachmentUti.hasPrefix(Self.inlineTokenPrefix) {
                    try flushLinked()
                    if attachmentUti.hasPrefix(Self.inlineTokenPrefix) {
                        let rendered = try renderInlineToken(run)
                        if !rendered.isEmpty { parts.append(rendered) }
                        continue
                    }
                    guard let box = attachmentByIdentifier[pyStr(attachmentID).lowercased()] else {
                        warn(
                            "attachment_not_found",
                            "Inline attachment \(pyStr(attachmentID)) was not present in note metadata",
                            attachmentIdentifier: pyStr(attachmentID)
                        )
                        continue
                    }
                    if placed.contains(box.key) { continue }
                    placed.insert(box.key)
                    let rendered = try renderAttachment(box)
                    if !rendered.isEmpty { parts.append(rendered) }
                    continue
                }

                let text = try replaceAttachmentMarkers(
                    pyStr(run["text"]),
                    decodedMarker: truthy(run["attachmentMarker"])
                )
                if text.isEmpty { continue }
                if let last = linked.last, linkGroupKey(last.run) != linkGroupKey(run) {
                    try flushLinked()
                }
                linked.append((run, text))
            }
            try flushLinked()
            return parts.joined()
        }

        private func coalesceRuns(_ runs: [Any]) -> [[String: Any]] {
            var out: [[String: Any]] = []
            var signatures: [String] = []
            for raw in runs {
                guard var run = raw as? [String: Any] else { continue }
                let text = pyStr(run["text"])
                run["text"] = text
                let signature = signature(of: run)
                if !out.isEmpty, signatures.last == signature, !truthy(run["attachmentIdentifier"]) {
                    out[out.count - 1]["text"] = pyStr(out[out.count - 1]["text"]) + text
                    continue
                }
                out.append(run)
                signatures.append(signature)
            }
            return out
        }

        private func signature(of run: [String: Any]) -> String {
            let rest = run.filter { $0.key != "text" }
            if let data = try? JSONSerialization.data(withJSONObject: rest, options: [.sortedKeys]),
                let text = String(data: data, encoding: .utf8)
            {
                return text
            }
            return rest.keys.sorted().map { "\($0)=\(pyStr(rest[$0]))" }.joined(separator: "|")
        }

        private func linkGroupKey(_ run: [String: Any]) -> String? {
            let order = inlineOrder
            guard truthy(run["link"]), let linkIndex = order.firstIndex(of: "link") else { return nil }
            let outer = order[linkIndex...]
            let ruleIDs = outer.compactMap { inlineRuleID($0, run: run) }
            let colorPart = outer.contains("color") ? contextColor(run["color"]) : ""
            return [pyStr(run["link"]), ruleIDs.joined(separator: ","), colorPart]
                .joined(separator: "\u{1F}")
        }

        private func renderTextRuns(_ runs: [(run: [String: Any], text: String)]) throws -> String {
            let order = inlineOrder
            guard runs.count >= 2, linkGroupKey(runs[0].run) != nil,
                let split = order.firstIndex(of: "link")
            else {
                return try runs.map { try formatInline($0.run, text: $0.text, formatters: order) }.joined()
            }
            let inner = try runs.map { try formatInline($0.run, text: $0.text, formatters: Array(order[..<split])) }
                .joined()
            return try formatInline(runs[0].run, text: inner, formatters: Array(order[split...]))
        }

        private func formatInline(
            _ run: [String: Any],
            text: String,
            formatters: [String]
        ) throws -> String {
            let ruleIDs = formatters.compactMap { inlineRuleID($0, run: run) }
            if ruleIDs.contains(where: { configString(rule($0)["mode"]) == "omit" }) {
                return ""
            }
            let (lead, core, trail) = splitEdgeWhitespace(text)
            if core.isEmpty { return text }
            var context = context(run, content: core)
            var result = core
            for ruleID in ruleIDs {
                context["content"] = result
                result = try applyRule(ruleID, result, context)
            }
            return lead + result + trail
        }

        private func inlineRuleID(_ formatter: String, run: [String: Any]) -> String? {
            switch formatter {
            case "superscript":
                return numericEquals(run["superscript"], 1) ? "inline.superscript" : nil
            case "subscript":
                return numericEquals(run["superscript"], -1) ? "inline.subscript" : nil
            case "highlight":
                let highlight = pyStr(run["highlight"]).lowercased()
                return ["purple", "pink", "orange", "mint", "blue"].contains(highlight)
                    ? "inline.highlight.\(highlight)" : nil
            case "strikethrough":
                return truthy(run["strikethrough"]) || truthy(run["strike"]) ? "inline.strikethrough" : nil
            case "underline":
                return truthy(run["underlined"]) || truthy(run["underline"]) ? "inline.underline" : nil
            case "italic", "bold":
                return truthy(run[formatter]) ? "inline.\(formatter)" : nil
            case "color":
                return truthy(run["color"]) ? "inline.color" : nil
            case "link":
                return truthy(run["link"]) ? "inline.link" : nil
            default:
                return nil
            }
        }

        private func renderInlineToken(_ run: [String: Any]) throws -> String {
            let identifier = pyStr(run["attachmentIdentifier"])
            let metadata = tokenByIdentifier[identifier.lowercased()] ?? [:]
            let uti = pyStr(firstTruthy(metadata["uti"], run["attachmentUti"]))
            var altText = firstTruthy(metadata["displayText"], metadata["altText"])
            let tokenContent = pyStr(metadata["tokenContentIdentifier"])
            if altText == nil, !truthy(run["attachmentMarker"]) {
                let rawText = pyStr(run["text"])
                if rawText != "[attachment]", rawText != "\u{FFFC}" {
                    altText = rawText
                }
            }
            var display = pyStr(altText)
            if uti.hasSuffix(".hashtag"), display.isEmpty, !tokenContent.isEmpty {
                display = "#" + String(tokenContent.drop(while: { $0 == "#" }))
            } else if display.isEmpty, !tokenContent.isEmpty, !uti.hasSuffix(".link") {
                display = tokenContent
            }
            if uti.hasSuffix(".link") {
                if tokenContent.isEmpty {
                    warn(
                        "inline_token_metadata_missing",
                        "Notes link token has no target URL",
                        attachmentIdentifier: identifier
                    )
                    return display
                }
                let content = display.isEmpty ? tokenContent : display
                return try applyRule(
                    "inline.link",
                    content,
                    context(metadata, content: content, extra: ["url": Self.markdownURL(tokenContent)])
                )
            }
            if !display.isEmpty { return display }
            warn(
                "inline_token_metadata_missing",
                "Inline Notes token has no display text",
                attachmentIdentifier: identifier
            )
            return ""
        }

        private func replaceAttachmentMarkers(_ text: String, decodedMarker: Bool = false) throws -> String {
            func replacement() throws -> String {
                for box in roots where !placed.contains(box.key) && !isTokenAttachment(box.value) {
                    placed.insert(box.key)
                    return try renderAttachment(box)
                }
                return ""
            }
            let decoded = decodedMarker && (text == "[attachment]" || text == "\u{FFFC}")
            var result = ""
            var index = text.startIndex
            while index < text.endIndex {
                if decoded, text[index...].hasPrefix("[attachment]") {
                    result += try replacement()
                    index = text.index(index, offsetBy: "[attachment]".count)
                    continue
                }
                if text[index] == "\u{FFFC}" {
                    result += try replacement()
                } else {
                    result.append(text[index])
                }
                index = text.index(after: index)
            }
            return result
        }

        // MARK: Attachments

        private static let inlineTokenPrefix = "com.apple.notes.inlinetextattachment."
        private static let galleryUTI = "com.apple.notes.gallery"

        private final class AttachmentBox {
            let value: [String: Any]
            let key: String

            init(value: [String: Any], key: String) {
                self.value = value
                self.key = key
            }
        }

        private func attachmentBox(_ value: [String: Any]) -> AttachmentBox {
            if truthy(value["identifier"]) {
                return AttachmentBox(
                    value: value,
                    key: "uuid:" + pyStr(value["identifier"]).lowercased()
                )
            }
            if let id = value["id"], !(id is NSNull) {
                return AttachmentBox(value: value, key: "id:" + pyStr(id))
            }
            objectCounter += 1
            return AttachmentBox(value: value, key: "object:\(objectCounter)")
        }

        private func flatten(_ box: AttachmentBox) -> [AttachmentBox] {
            var out = [box]
            for child in dictList(box.value["children"]) {
                out.append(contentsOf: flatten(attachmentBox(child)))
            }
            return out
        }

        private func creationOrder(_ attachments: [[String: Any]]) -> [[String: Any]] {
            attachments.enumerated().sorted { lhs, rhs in
                let left = creationKey(lhs.offset, lhs.element)
                let right = creationKey(rhs.offset, rhs.element)
                return left == right ? lhs.offset < rhs.offset : left < right
            }.map(\.element)
        }

        private func creationKey(_ index: Int, _ attachment: [String: Any]) -> (Int, Int) {
            if let id = intStrict(attachment["id"]) { return (0, id) }
            return (1, index)
        }

        private func isTokenAttachment(_ attachment: [String: Any]) -> Bool {
            pyStr(firstTruthy(attachment["uti"], attachment["attachmentUti"]))
                .hasPrefix(Self.inlineTokenPrefix)
        }

        private func isGalleryAttachment(_ attachment: [String: Any]) -> Bool {
            pyStr(attachment["uti"]).lowercased() == Self.galleryUTI
        }

        private func renderAttachment(_ box: AttachmentBox, forcedRuleID: String? = nil) throws -> String {
            let attachment = box.value
            if isTokenAttachment(attachment) { return "" }
            if forcedRuleID == nil, isGalleryAttachment(attachment) {
                return try renderGalleryAttachment(box)
            }
            let ruleID = forcedRuleID ?? attachmentRuleID(attachment)
            if configString(rule(ruleID)["mode"]) == "omit" { return "" }
            let kind = pyStr(firstTruthy(attachment["kind"])) == "" ? "other" : pyStr(attachment["kind"])
            var content = ""
            var path = ""

            if sampleMode {
                content = pyStr(attachment["__sampleContent"])
                path = Self.markdownPath(pyStr(attachment["__samplePath"]))
            } else if ruleID == "attachment.table" {
                if let table = tableContent(attachment) {
                    content = table
                } else {
                    warn("table_decode_failed", "Could not decode table attachment", attachment: attachment)
                    return ""
                }
            } else if ruleID.hasPrefix("attachment.drawing.") {
                if configString(assetsConfig["mode"]) == "omit" { return "" }
                let svg = pyStr(firstTruthy(attachment["svg"], attachment["svgContent"]))
                if svg.isEmpty {
                    warn(
                        "drawing_decode_failed",
                        "Could not decode drawing attachment: drawing data is not available to the native renderer",
                        attachment: attachment
                    )
                    return ""
                }
                guard let target = try writeGeneratedAsset(box, content: svg, suffix: ".svg") else {
                    return ""
                }
                path = try markdownPathForAsset(target)
            } else if ruleID == "attachment.url" || ruleID == "attachment.url.image" || ruleID == "attachment.map" {
                // Remote references need no asset file.
            } else {
                if configString(assetsConfig["mode"]) == "omit" { return "" }
                guard let source = firstExistingPath(attachment["paths"]) else {
                    warn("missing_asset", "Attachment has no readable asset file", attachment: attachment)
                    return ""
                }
                guard let target = try materializeSourceAsset(box, source: source) else { return "" }
                path = try markdownPathForAsset(target)
            }

            let fallbackBase = pyStr(
                firstTruthy(
                    attachment["filename"],
                    attachment["title"],
                    attachment["identifier"]
                )
            )
            let fallbackAlt = Self.markdownAlt(fallbackBase.isEmpty ? Self.pythonTitle(kind) : fallbackBase)
            let caption = Self.markdownAlt(richLinkImageCaptions[box.key] ?? "")
            let alt = caption.isEmpty ? fallbackAlt : caption
            return try applyRule(
                ruleID,
                content,
                context(
                    attachment,
                    content: content,
                    extra: [
                        "path": path,
                        "alt": alt,
                        "caption": caption,
                        "filename": pyStr(attachment["filename"]),
                        "kind": kind,
                        "uti": pyStr(attachment["uti"]),
                        "url": Self.markdownURL(pyStr(attachment["url"])),
                    ]
                )
            )
        }

        private func renderGalleryAttachment(_ box: AttachmentBox) throws -> String {
            if configString(assetsConfig["mode"]) == "omit" { return "" }
            if configString(rule("attachment.image")["mode"]) == "omit" { return "" }
            let children = dictList(box.value["children"])
            guard !children.isEmpty else {
                warn(
                    "gallery_children_missing",
                    "Gallery attachment has no available image children",
                    attachment: box.value
                )
                return ""
            }
            let sorted = children.sorted { lhs, rhs in
                if let left = intStrict(lhs["id"]), let right = intStrict(rhs["id"]) {
                    return left < right
                }
                if intStrict(lhs["id"]) != nil { return true }
                if intStrict(rhs["id"]) != nil { return false }
                return galleryTiebreak(lhs) < galleryTiebreak(rhs)
            }
            var rendered: [String] = []
            for child in sorted {
                let childBox = attachmentBox(child)
                if placed.contains(childBox.key) { continue }
                placed.insert(childBox.key)
                let output = try renderAttachment(childBox, forcedRuleID: "attachment.image")
                if !output.isEmpty { rendered.append(output) }
            }
            let join = configString(rule("attachment.image")["join"]) == "line" ? "\n" : "\n\n"
            return rendered.joined(separator: join)
        }

        private func galleryTiebreak(_ child: [String: Any]) -> String {
            if let id = intStrict(child["id"]) { return String(id) }
            return pyStr(firstTruthy(child["identifier"], child["id"]))
        }

        private func attachmentRuleID(_ attachment: [String: Any]) -> String {
            let uti = pyStr(attachment["uti"]).lowercased()
            let kind = pyStr(firstTruthy(attachment["kind"], "other")).lowercased()
            if uti == "com.apple.paper" { return "attachment.drawing.paper" }
            if kind == "drawing" || uti.contains("drawing") || uti.contains("pencilkit") {
                return "attachment.drawing.classic"
            }
            let mapping: [String: String] = [
                "image": "attachment.image",
                "table": "attachment.table",
                "audio": "attachment.audio",
                "video": "attachment.video",
                "pdf": "attachment.pdf",
                "scan": "attachment.scan",
                "map": "attachment.map",
                "url": "attachment.url",
            ]
            let ruleID = mapping[kind] ?? "attachment.other"
            if ruleID == "attachment.url", isRichLinkImageAttachment(attachment) {
                return "attachment.url.image"
            }
            return ruleID
        }

        private func isRichLinkImageAttachment(_ attachment: [String: Any]) -> Bool {
            guard truthyOption("richLinkImages", default: false) else { return false }
            guard pyStr(firstTruthy(attachment["kind"], "other")).lowercased() == "url" else { return false }
            return Self.isRemoteImageURL(pyStr(attachment["url"]))
        }

        private static let richLinkImageSuffixes = [
            ".apng", ".avif", ".bmp", ".gif", ".heic", ".heif", ".ico", ".jfif", ".jpeg", ".jpg",
            ".jxl", ".png", ".svg", ".svgz", ".tif", ".tiff", ".webp",
        ]

        private static func isRemoteImageURL(_ value: String) -> Bool {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let schemeEnd = trimmed.range(of: "://") else { return false }
            let scheme = trimmed[..<schemeEnd.lowerBound].lowercased()
            guard scheme == "http" || scheme == "https" else { return false }
            let rest = trimmed[schemeEnd.upperBound...]
            let authorityEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
            var authority = String(rest[..<authorityEnd])
            if let at = authority.lastIndex(of: "@") {
                authority = String(authority[authority.index(after: at)...])
            }
            guard !authority.isEmpty else { return false }
            let hostPort: String
            if authority.hasPrefix("[") {
                guard let close = authority.firstIndex(of: "]") else { return false }
                let host = authority[authority.index(after: authority.startIndex) ..< close]
                if host.isEmpty { return false }
                hostPort = String(authority[authority.index(after: close)...])
                guard hostPort.isEmpty || hostPort.hasPrefix(":") else { return false }
            } else {
                guard !authority.contains(":") || authority.components(separatedBy: ":").count == 2 else {
                    return false
                }
                hostPort = authority
                let host = hostPort.components(separatedBy: ":").first ?? ""
                if host.isEmpty { return false }
            }
            if hostPort.hasPrefix(":") || hostPort.contains(":") {
                let portText = String(hostPort.split(separator: ":", omittingEmptySubsequences: false).last ?? "")
                guard !portText.isEmpty, portText.allSatisfy({ $0.isNumber }),
                    let port = Int(portText), (0 ... 65535).contains(port)
                else { return false }
            }
            let pathPart = rest[..<rest.endIndex]
            let pathEnd = pathPart.firstIndex(of: "?") ?? pathPart.endIndex
            let pathOnlyEnd = pathPart[..<pathEnd].firstIndex(of: "#") ?? pathEnd
            let rawPath = String(pathPart[..<pathOnlyEnd])
            let pathOnly: String
            if let slash = rawPath.firstIndex(of: "/") {
                pathOnly = String(rawPath[slash...])
            } else {
                pathOnly = ""
            }
            guard let decoded = strictPercentDecode(pathOnly) else { return false }
            return richLinkImageSuffixes.contains { decoded.lowercased().hasSuffix($0) }
        }

        private static func strictPercentDecode(_ value: String) -> String? {
            var bytes: [UInt8] = []
            var index = value.startIndex
            while index < value.endIndex {
                if value[index] == "%" {
                    let hexStart = value.index(after: index)
                    guard let hexEnd = value.index(hexStart, offsetBy: 2, limitedBy: value.endIndex),
                        let byte = UInt8(value[hexStart ..< hexEnd], radix: 16)
                    else { return nil }
                    bytes.append(byte)
                    index = hexEnd
                } else {
                    bytes.append(contentsOf: String(value[index]).utf8)
                    index = value.index(after: index)
                }
            }
            return String(bytes: bytes, encoding: .utf8)
        }

        /// The Markdown for a table attachment whose record carries decoded
        /// rows or pre-rendered content, or nil when it carries neither (the
        /// engine's blob decode, which the native substrate has no blob for).
        private func tableContent(_ attachment: [String: Any]) -> String? {
            if let content = attachment["content"] as? String, !content.isEmpty {
                return content
            }
            guard let rawRows = attachment["rows"] as? [Any] else { return nil }
            var rows: [[String]] = []
            for rawRow in rawRows {
                guard let row = rawRow as? [Any] else { return nil }
                rows.append(row.map { Self.markdownTableCell(pyStr($0)) })
            }
            return Self.tableMarkdown(rows)
        }

        private static func markdownTableCell(_ text: String) -> String {
            text.replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\n", with: " ")
        }

        private static func tableMarkdown(_ rows: [[String]]) -> String {
            let columns = rows.map(\.count).max() ?? 0
            guard columns > 0,
                (0 < rows.count && rows.count <= 1000),
                columns <= 1000, rows.count * columns <= 10_000
            else { return "" }
            func padded(_ row: [String]) -> [String] { row + Array(repeating: "", count: columns - row.count) }
            var lines = ["| " + padded(rows[0]).joined(separator: " | ") + " |"]
            lines.append("|" + String(repeating: " --- |", count: columns))
            for row in rows.dropFirst() {
                lines.append("| " + padded(row).joined(separator: " | ") + " |")
            }
            return lines.joined(separator: "\n")
        }

        // MARK: Assets

        private func materializeSourceAsset(_ box: AttachmentBox, source: String) throws -> String? {
            let mode = pyStr(firstTruthy(assetsConfig["mode"], "copy"))
            let root = try assetsRoot()
            if mode == "reference" || (mode == "copy" && root == nil) {
                let resolved = Self.resolvedPath(source)
                recordAsset(resolved)
                return resolved
            }
            guard let root else { return nil }
            let target = destinationPath(for: box, root: root, rawName: Self.fileNameComponent(source))
            do {
                try atomicWriteAsset(target: target, source: source)
            } catch {
                warn(
                    "asset_copy_failed",
                    "Could not copy attachment asset: \(error.localizedDescription)",
                    attachment: box.value
                )
                return nil
            }
            recordAsset(target)
            return target
        }

        private func writeGeneratedAsset(_ box: AttachmentBox, content: String, suffix: String) throws -> String? {
            guard let root = try assetsRoot() else {
                warn(
                    "assets_dir_required",
                    "Generated drawing assets require --assets-dir or an output path",
                    attachment: box.value
                )
                return nil
            }
            let rawName = pyStr(firstTruthy(box.value["filename"], box.value["identifier"], "drawing"))
            let stem = NotesExportFilename.split(Self.fileNameComponent(rawName)).stem
            let name = (stem.isEmpty ? "drawing" : stem) + suffix
            let target = destinationPath(for: box, root: root, rawName: name)
            do {
                try atomicWriteAsset(target: target, content: content)
            } catch {
                warn(
                    "asset_write_failed",
                    "Could not write generated drawing: \(error.localizedDescription)",
                    attachment: box.value
                )
                return nil
            }
            recordAsset(target)
            return target
        }

        /// The assets root for the current note: an explicit directory, else
        /// the template's directory (with placeholders substituted against the
        /// current note) inside the output folder, else nil. A directory that
        /// is absolute after substitution or escapes the output folder throws,
        /// as the engine refuses it.
        private func assetsRoot() throws -> String? {
            if let explicitAssetsDirectory {
                return explicitAssetsDirectory.path
            }
            guard let outputParent else { return nil }
            let directory = pyStr(firstTruthy(assetsConfig["directory"], "{{exportStem}}.assets"))
            let substituted = substitute(directory, in: context(note, extra: ["exportStem": exportStem]))
            let expanded = (substituted as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") {
                throw NotesWriteError.invalid("template assets.directory must be relative to the Markdown output")
            }
            let parent = outputParent.standardizedFileURL.path
            let destination = URL(fileURLWithPath: (parent as NSString).appendingPathComponent(expanded))
                .standardizedFileURL.path
            let resolvedParent = Self.resolvedPath(parent)
            let resolvedDestination = Self.resolvedPath(destination)
            guard
                resolvedDestination == resolvedParent
                    || resolvedDestination.hasPrefix(resolvedParent + "/")
            else {
                throw NotesWriteError.invalid(
                    "template assets.directory must stay within the Markdown output directory"
                )
            }
            return destination
        }

        private func assertSafeAssetsRoot(_ root: String) throws {
            if Self.isSymlink(root) {
                throw assetFailure("refusing to write through symlink assets directory: \(root)")
            }
            var isDirectory = ObjCBool(false)
            if FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory), !isDirectory.boolValue {
                throw assetFailure("assets path is not a directory: \(root)")
            }
            guard explicitAssetsDirectory == nil, let outputParent else { return }
            let parent = Self.resolvedPath(outputParent.path)
            let resolved = Self.resolvedPath(root)
            guard resolved == parent || resolved.hasPrefix(parent + "/") else {
                throw assetFailure("assets directory escaped the Markdown output directory")
            }
            // No symlink among the components the template named below the
            // output folder.
            let parentURL = URL(fileURLWithPath: outputParent.standardizedFileURL.path)
            guard root == parentURL.path || root.hasPrefix(parentURL.path + "/") else { return }
            let relative = String(root.dropFirst(parentURL.path.count))
                .split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            var current = parentURL
            for component in relative {
                current = current.appendingPathComponent(component)
                if Self.isSymlink(current.path) {
                    throw assetFailure("refusing to write through symlink assets path: \(current.path)")
                }
                var componentIsDirectory = ObjCBool(false)
                if FileManager.default.fileExists(atPath: current.path, isDirectory: &componentIsDirectory),
                    !componentIsDirectory.boolValue
                {
                    throw assetFailure("assets path component is not a directory: \(current.path)")
                }
            }
        }

        private func prepareAssetsRoot(_ root: String) throws {
            try assertSafeAssetsRoot(root)
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            try assertSafeAssetsRoot(root)
        }

        private func atomicWriteAsset(target: String, source: String? = nil, content: String? = nil) throws {
            guard (source == nil) != (content == nil) else {
                throw NotesWriteError.invalid("asset write requires exactly one source or content value")
            }
            let root = (target as NSString).deletingLastPathComponent
            try prepareAssetsRoot(root)
            if Self.isSymlink(target) {
                throw assetFailure("refusing to replace symlink asset destination: \(target)")
            }
            if FileManager.default.fileExists(atPath: target) {
                let type = try FileManager.default.attributesOfItem(atPath: target)[.type] as? FileAttributeType
                guard type == .typeRegular else {
                    throw assetFailure("asset destination is not a regular file: \(target)")
                }
            }
            let temporary = (root as NSString).appendingPathComponent(".notesctl-asset-\(UUID().uuidString).tmp")
            do {
                guard
                    FileManager.default.createFile(
                        atPath: temporary,
                        contents: nil,
                        attributes: [.posixPermissions: 0o600]
                    )
                else {
                    throw assetFailure("could not create temporary asset file in \(root)")
                }
                let output = try FileHandle(forWritingTo: URL(fileURLWithPath: temporary))
                defer { try? output.close() }
                // Streamed, capped copy: an asset is a note attachment, and a
                // whole-file read would load it (and its base64 twin elsewhere)
                // into memory before any limit could refuse it.
                if let source {
                    let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: source))
                    defer { try? input.close() }
                    var written = 0
                    while let chunk = try input.read(upToCount: 65_536), !chunk.isEmpty {
                        written += chunk.count
                        guard written <= NotesExportLimits.maximumBytes else {
                            throw assetFailure("asset \(source) exceeds the export size limit")
                        }
                        try output.write(contentsOf: chunk)
                    }
                } else {
                    let data = Data((content ?? "").utf8)
                    guard data.count <= NotesExportLimits.maximumBytes else {
                        throw assetFailure("asset content exceeds the export size limit")
                    }
                    try output.write(contentsOf: data)
                }
                try output.close()
                guard rename(temporary, target) == 0 else {
                    throw assetFailure("could not replace asset destination: \(target)")
                }
            } catch {
                try? FileManager.default.removeItem(atPath: temporary)
                throw error
            }
        }

        private func assetFailure(_ message: String) -> NSError {
            NSError(domain: "NotesTemplateExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }

        private func destinationPath(for box: AttachmentBox, root: String, rawName: String) -> String {
            let filename = Self.safeFilename(rawName)
            let identity = [
                pyStr(firstTruthy(note["identifier"])),
                pyStr(firstTruthy(box.value["identifier"])),
                pyStr(firstTruthy(box.value["id"])),
                rawName,
            ].joined(separator: "|")
            let digest = SHA256.hash(data: Data(identity.utf8))
                .map { String(format: "%02x", $0) }.joined().prefix(8)
            var (stem, suffix) = NotesExportFilename.split(filename)
            if suffix.utf8.count > 32 {
                stem = filename
                suffix = ""
            }
            var candidateName = Self.fitName(stem: stem, tail: "-\(digest)\(suffix)")
            var candidate = (root as NSString).appendingPathComponent(candidateName)
            var counter = 2
            while reservedDestinations.contains(candidate) {
                candidateName = Self.fitName(stem: stem, tail: "-\(digest)-\(counter)\(suffix)")
                candidate = (root as NSString).appendingPathComponent(candidateName)
                counter += 1
            }
            reservedDestinations.insert(candidate)
            return candidate
        }

        private static func fitName(stem: String, tail: String) -> String {
            var stem = stem
            let budget = 255 - tail.utf8.count
            while !stem.isEmpty, stem.utf8.count > budget {
                stem.removeLast()
            }
            return stem + tail
        }

        private static func safeFilename(_ rawName: String) -> String {
            var name = fileNameComponent(rawName.replacingOccurrences(of: "\\", with: "/"))
            name = name.replacingOccurrences(of: "\0", with: "")
            name = String(
                name.filter { scalar in
                    scalar.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
                }
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            return ["", ".", ".."].contains(name) ? "attachment" : name
        }

        private static func fileNameComponent(_ path: String) -> String {
            path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        }

        private func firstExistingPath(_ paths: Any?) -> String? {
            guard let list = paths as? [Any] else { return nil }
            for value in list {
                let path = (pyStr(value) as NSString).expandingTildeInPath
                var isDirectory = ObjCBool(false)
                if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue {
                    return path
                }
            }
            return nil
        }

        private func markdownPathForAsset(_ path: String) throws -> String {
            let style = pyStr(firstTruthy(assetsConfig["pathStyle"], "relative"))
            let absolute = Self.resolvedPath(path)
            let raw: String
            if style == "absolute" {
                raw = absolute
            } else {
                let base =
                    outputParent.map { Self.resolvedPath($0.path) }
                    ?? Self.resolvedPath(FileManager.default.currentDirectoryPath)
                raw = Self.relativePath(from: base, to: absolute)
            }
            return Self.markdownPath(raw)
        }

        private func recordAsset(_ path: String) {
            let value = Self.resolvedPath(path)
            if !assetSet.contains(value) {
                assetSet.insert(value)
                assets.append(value)
            }
        }

        private static func isSymlink(_ path: String) -> Bool {
            (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
        }

        private static func resolvedPath(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }

        private static func relativePath(from base: String, to target: String) -> String {
            let baseParts = base.split(separator: "/").map(String.init)
            let targetParts = target.split(separator: "/").map(String.init)
            var common = 0
            while common < min(baseParts.count, targetParts.count), baseParts[common] == targetParts[common] {
                common += 1
            }
            let ups = Array(repeating: "..", count: baseParts.count - common)
            let downs = Array(targetParts[common...])
            let parts = ups + downs
            return parts.isEmpty ? "." : parts.joined(separator: "/")
        }

        // MARK: Context, rules, and substitutions

        private var inlineOrder: [String] {
            (template["inlineOrder"] as? [Any] ?? []).map { pyStr($0) }
        }

        private var assetsConfig: [String: Any] {
            template["assets"] as? [String: Any] ?? [:]
        }

        private func rule(_ ruleID: String) -> [String: Any] {
            rules[ruleID] ?? [:]
        }

        private func optionValue(_ key: String) -> Any? {
            (template["options"] as? [String: Any])?[key]
        }

        private func truthyOption(_ key: String, default defaultValue: Bool) -> Bool {
            let value = optionValue(key)
            return value == nil || value is NSNull ? defaultValue : truthy(value)
        }

        private func context(
            _ value: [String: Any],
            content: String = "",
            index: Int? = nil,
            checked: Bool = false,
            extra: [String: String] = [:]
        ) -> [String: String] {
            let note = self.note.isEmpty ? value : self.note
            let tagsValue: String
            if let tags = note["tags"] as? [Any] {
                tagsValue = tags.map { pyStr($0) }.joined(separator: ", ")
            } else {
                tagsValue = pyStr(firstTruthy(note["tags"]))
            }
            var context: [String: String] = [
                "content": content,
                "title": pyStr(note["title"]),
                "id": pyStr(firstTruthy(note["id"])),
                "uuid": pyStr(firstTruthy(note["identifier"], note["uuid"])),
                "folder": pyStr(note["folder"]),
                "account": pyStr(firstTruthy(note["account"], note["accountName"])),
                "created": pyStr(note["created"]),
                "modified": pyStr(note["modified"]),
                "tags": tagsValue,
                "index": index.map(String.init) ?? "",
                "checked": checked ? "true" : "false",
                "url": Self.markdownURL(pyStr(firstTruthy(value["link"], value["url"]))),
                "path": "",
                "alt": "",
                "caption": "",
                "filename": pyStr(value["filename"]),
                "kind": pyStr(value["kind"]),
                "uti": pyStr(firstTruthy(value["uti"], value["attachmentUti"])),
                "color": contextColor(value["color"]),
                "highlight": pyStr(value["highlight"]),
                "exportStem": exportStem,
            ]
            for (key, value) in extra {
                context[key] = value
            }
            return context
        }

        private func contextColor(_ color: Any?) -> String {
            if let dict = color as? [String: Any],
                let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
                let text = String(data: data, encoding: .utf8)
            {
                return text
            }
            return pyStr(firstTruthy(color))
        }

        private func applyRule(_ ruleID: String, _ content: String, _ context: [String: String]) throws -> String {
            let rule = rule(ruleID)
            switch configString(rule["mode"]) {
            case "omit":
                return ""
            case "plain":
                return content
            case "wrap":
                var wrapContext = context
                wrapContext["content"] = content
                var before = substitute(configString(rule["before"]), in: wrapContext)
                var after = substitute(configString(rule["after"]), in: wrapContext)
                if ruleID == "block.code" {
                    (before, after) = Self.widenCodeFence(before: before, after: after, content: content)
                }
                return before + content + after
            case "linePrefix":
                var lineContext = context
                lineContext["content"] = content
                let prefix = substitute(configString(rule["value"]), in: lineContext)
                return content.components(separatedBy: "\n").map { prefix + $0 }.joined(separator: "\n")
            case "pattern":
                var patternContext = context
                patternContext["content"] = content
                return substitute(configString(rule["value"]), in: patternContext)
            default:
                throw NotesWriteError.invalid(
                    "Unsupported template rule mode: \(configString(rule["mode"]))"
                )
            }
        }

        private func substitute(_ pattern: String, in context: [String: String]) -> String {
            let range = NSRange(pattern.startIndex ..< pattern.endIndex, in: pattern)
            var result = ""
            var last = pattern.startIndex
            for match in Self.tokenRegex.matches(in: pattern, range: range) {
                guard let whole = Range(match.range, in: pattern),
                    let nameRange = Range(match.range(at: 1), in: pattern)
                else { continue }
                result += pattern[last ..< whole.lowerBound]
                let name = String(pattern[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                result += context[name] ?? ""
                last = whole.upperBound
            }
            result += pattern[last ..< pattern.endIndex]
            return result
        }

        private static let tokenRegex = try! NSRegularExpression(
            pattern: "\\{\\{\\s*([A-Za-z][A-Za-z0-9]*)\\s*\\}\\}"
        )

        private static func widenCodeFence(before: String, after: String, content: String) -> (String, String) {
            guard let opening = before.range(of: "^`{3,}", options: .regularExpression),
                let closing = after.range(of: "`{3,}$", options: .regularExpression)
            else { return (before, after) }
            let fence = codeFence(content)
            let openingRun = before.distance(from: opening.lowerBound, to: opening.upperBound)
            let closingRun = after.distance(from: closing.lowerBound, to: closing.upperBound)
            guard fence.count > min(openingRun, closingRun) else { return (before, after) }
            return (
                fence + before[opening.upperBound...],
                after[..<closing.lowerBound] + fence
            )
        }

        private static func codeFence(_ code: String) -> String {
            var longest = 0
            var run = 0
            for character in code {
                if character == "`" {
                    run += 1
                    longest = max(longest, run)
                } else {
                    run = 0
                }
            }
            return String(repeating: "`", count: max(3, longest + 1))
        }

        private func splitEdgeWhitespace(_ text: String) -> (lead: String, core: String, trail: String) {
            let core = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !core.isEmpty else { return (text, "", "") }
            var start = text.startIndex
            while start < text.endIndex, text[start].isWhitespace { text.formIndex(after: &start) }
            let lead = String(text[..<start])
            let trailStart =
                text.index(start, offsetBy: core.count, limitedBy: text.endIndex)
                ?? text.endIndex
            return (lead, core, String(text[trailStart ..< text.endIndex]))
        }

        private func warn(
            _ code: String,
            _ message: String,
            attachment: [String: Any]? = nil,
            attachmentIdentifier: String? = nil
        ) {
            let noteIDValue = firstTruthy(note["id"], note["identifier"])
            let identifier =
                attachmentIdentifier
                ?? attachment.flatMap {
                    truthy($0["identifier"]) ? pyStr($0["identifier"]) : nil
                }
            warnings.append(
                NotesTemplateWarning(
                    code: code,
                    message: message,
                    noteId: noteIDValue == nil ? nil : pyStr(noteIDValue),
                    attachmentIdentifier: identifier
                )
            )
        }

        private static func joinSections(_ parts: [String], separator: String) -> String {
            parts.filter { !$0.isEmpty }.joined(separator: separator)
        }

        private func listMarkerWidth(of output: String) -> Int? {
            guard
                let match = Self.listMarkerRegex.firstMatch(
                    in: output,
                    range: NSRange(output.startIndex ..< output.endIndex, in: output)
                ), let range = Range(match.range, in: output)
            else { return nil }
            return output[range].count
        }

        private static let listMarkerRegex = try! NSRegularExpression(
            pattern: "^(?:[-+*]|\\d{1,9}[.)]) {1,4}"
        )

        // MARK: Markdown quoting

        private static func percentEncode(_ value: String, safe: String) -> String {
            let safeBytes = Set(safe.utf8)
            let hex = Array("0123456789ABCDEF")
            var result = ""
            for byte in value.utf8 {
                let unreserved =
                    (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
                    || (byte >= 48 && byte <= 57) || byte == 95 || byte == 46 || byte == 45 || byte == 126
                if unreserved || safeBytes.contains(byte) {
                    result.append(Character(UnicodeScalar(byte)))
                } else {
                    result.append("%")
                    result.append(hex[Int(byte >> 4)])
                    result.append(hex[Int(byte & 0xF)])
                }
            }
            return result
        }

        private static func markdownPath(_ value: String) -> String {
            percentEncode(value, safe: "/._~-:")
        }

        private static func markdownURL(_ value: String) -> String {
            percentEncode(
                value.trimmingCharacters(in: .whitespacesAndNewlines),
                safe: "/:?&=#%@+;,._~!$'*-[]"
            )
        }

        private static func markdownAlt(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
                .replacingOccurrences(of: "\n", with: " ")
        }

        /// Python's `str.title()` for the attachment kinds that fall back to
        /// a generated alt text: a letter after a non-letter uppercases, a
        /// letter after a letter lowercases.
        private static func pythonTitle(_ value: String) -> String {
            var result = ""
            var previousIsLetter = false
            for character in value {
                if character.isLetter {
                    result += previousIsLetter ? character.lowercased() : character.uppercased()
                    previousIsLetter = true
                } else {
                    result.append(character)
                    previousIsLetter = false
                }
            }
            return result
        }

        // MARK: Value helpers (the engine's Python truthiness and typing)

        private func configString(_ value: Any?) -> String {
            pyStr(value)
        }

        private func dictList(_ value: Any?) -> [[String: Any]] {
            guard let list = value as? [Any] else { return [] }
            return list.compactMap { $0 as? [String: Any] }
        }

        private func firstTruthy(_ values: Any?...) -> Any? {
            for value in values where truthy(value) {
                return value
            }
            return nil
        }

        private func truthy(_ value: Any?) -> Bool {
            guard let value, !(value is NSNull) else { return false }
            if let flag = boolStrict(value) { return flag }
            if let number = value as? NSNumber { return number.doubleValue != 0 }
            if let text = value as? String { return !text.isEmpty }
            if let list = value as? [Any] { return !list.isEmpty }
            if let dict = value as? [String: Any] { return !dict.isEmpty }
            return true
        }

        private func boolStrict(_ value: Any) -> Bool? {
            if NotesTemplates.isBoolean(value), let number = value as? NSNumber {
                return number.boolValue
            }
            if let flag = value as? Bool, !(value is NSNumber) {
                return flag
            }
            return nil
        }

        private func intStrict(_ value: Any?) -> Int? {
            guard let value, !(value is NSNull), !NotesTemplates.isBoolean(value),
                let number = value as? NSNumber
            else { return nil }
            let type = String(cString: number.objCType)
            guard ["c", "i", "s", "l", "q", "C", "I", "S", "L", "Q"].contains(type) else { return nil }
            return number.intValue
        }

        private func numericEquals(_ value: Any?, _ target: Double) -> Bool {
            guard let value, !(value is NSNull) else { return false }
            if let flag = boolStrict(value) { return (flag ? 1 : 0) == target }
            if let number = value as? NSNumber { return number.doubleValue == target }
            return false
        }

        private func boundedIndent(_ value: Any?) -> Int {
            guard let indent = intStrict(value) else { return 0 }
            return min(64, max(0, indent))
        }

        private func removingFirst(_ text: String, needle: String) -> String {
            guard let range = text.range(of: needle) else { return text }
            return text.replacingCharacters(in: range, with: "")
        }

        private func pyStr(_ value: Any?) -> String {
            guard let value, !(value is NSNull) else { return "" }
            if let flag = boolStrict(value) { return flag ? "True" : "False" }
            if let text = value as? String { return text }
            if let number = value as? NSNumber {
                let type = String(cString: number.objCType)
                if type == "d" || type == "f" {
                    let double = number.doubleValue
                    if double == double.rounded(), abs(double) < 1e16 {
                        return String(number.intValue)
                    }
                    return "\(double)"
                }
                return "\(number.intValue)"
            }
            if let flag = value as? Bool { return flag ? "True" : "False" }
            return "\(value)"
        }
    }
}

// MARK: - Export files

/// The limits of an export written to a file, as the Notes engine's workspace export sets them.
enum NotesExportLimits {
    /// The most notes one written export holds.
    static let maximumNotes = 500
    /// The largest written export, in bytes.
    static let maximumBytes = 96 * 1024 * 1024
}

/// File names for written exports: one safe name, from the title the export is named by.
///
/// This port follows the engine plugin's `_sanitize_filename` (MIT, Federico Viticci;
/// see App/THIRD-PARTY-NOTICES.md): no separators, control characters, or leading dots,
/// and a name no longer than 180 characters before its suffix.
enum NotesExportFilename {
    static func suffix(for format: NotesExportFormat) -> String {
        switch format {
        case .markdown: ".md"
        case .html: ".html"
        case .json: ".json"
        }
    }

    static func fileName(baseTitle: String, format: NotesExportFormat) -> String {
        sanitize(baseTitle, fallback: "Notes Export") + suffix(for: format)
    }

    /// One safe file name: no path separators, control characters, or leading dots or spaces.
    static func sanitize(_ value: String, fallback: String) -> String {
        let flattened = value.replacingOccurrences(of: "\0", with: "")
        var name = String(flattened.split(separator: "/", omittingEmptySubsequences: false).last ?? "")
        let allowedMarks: Set<Character> = [" ", ".", ",", "(", ")", "+", "&", "'", "@", "#", "-"]
        name = String(
            name.map { character in
                character.isLetter || character.isNumber || character == "_" || allowedMarks.contains(character)
                    ? character : "_"
            }
        )
        while name.first == " " || name.first == "." { name.removeFirst() }
        while name.last == " " || name.last == "." { name.removeLast() }
        if name.isEmpty { name = fallback }
        let (stem, suffix) = split(name)
        let keptSuffix = String(suffix.prefix(20))
        return String(stem.prefix(180 - keptSuffix.count)) + keptSuffix
    }

    /// Splits a file name into stem and suffix at its last dot, as Python's `splitext` does:
    /// a leading dot is part of the stem, not a suffix.
    static func split(_ name: String) -> (stem: String, suffix: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }
}

/// Writes export files into one folder, creating a new file each time and never replacing one.
///
/// Used for the Downloads folder: the first file takes the export's name, and a name that is
/// already taken gets " 2", " 3", and so on, as the Notes engine's workspace export does. Files
/// are created with mode 0600 and removed again when a write fails part way through.
struct NotesDownloadsWriter: Sendable {
    let directory: URL

    /// The URL the next write of `filename` in the directory would take: the name itself, or
    /// the next numbered name that is free, as `write` counts.
    func availableURL(named filename: String) -> URL {
        let (stem, suffix) = NotesExportFilename.split(filename)
        for index in 1 ..< 1000 {
            let name = index == 1 ? filename : "\(stem) \(index)\(suffix)"
            let url = directory.appendingPathComponent(name)
            var st = stat()
            if lstat(url.path, &st) != 0 { return url }
        }
        return directory.appendingPathComponent(filename)
    }

    /// Writes `data` as a new file named `filename` in the directory, or the next free
    /// numbered name when that name is taken. Returns the file written.
    func write(_ data: Data, named filename: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let (stem, suffix) = NotesExportFilename.split(filename)
        for index in 1 ..< 1000 {
            let name = index == 1 ? filename : "\(stem) \(index)\(suffix)"
            let path = directory.appendingPathComponent(name).path
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            if descriptor < 0 {
                if errno == EEXIST { continue }
                throw Self.failure("could not create \(name) in \(directory.path): \(String(cString: strerror(errno)))")
            }
            var fdOpen = true
            do {
                try data.withUnsafeBytes { buffer in
                    var written = 0
                    while written < buffer.count {
                        let count = Darwin.write(
                            descriptor,
                            buffer.baseAddress!.advanced(by: written),
                            buffer.count - written
                        )
                        guard count > 0 else {
                            throw Self.failure(
                                "could not write \(name) in \(directory.path): \(String(cString: strerror(errno)))"
                            )
                        }
                        written += count
                    }
                }
                fdOpen = false
                let closed = close(descriptor)
                guard closed == 0 else { throw Self.failure("could not finish \(name) in \(directory.path)") }
            } catch {
                if fdOpen { close(descriptor) }
                try? FileManager.default.removeItem(atPath: path)
                throw error
            }
            return directory.appendingPathComponent(name)
        }
        throw NotesWriteError.invalid("Downloads already has too many files named \(filename)")
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "NotesDownloadsWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// The person's grant of their real Downloads folder, kept as a read-write security-scoped
/// bookmark, as the Notes and Mail folder grants are kept.
///
/// The sandboxed app's own Downloads folder is inside its container, so FileManager's
/// downloads directory is not the folder a person looks in. A bookmark the person grants in
/// Settings is the route to the real one: it is resolved for each write, its scope is open
/// only while the write runs, a stale bookmark is made again from the folder it resolves to,
/// and a bookmark that resolves anywhere but the real Downloads folder grants nothing.
/// Without a grant a write is refused; it never falls back to the container folder.
///
/// `expectedFolder` is the deliverable the tools name in their descriptions and the only
/// folder a stored bookmark may resolve to. Production leaves it nil for the account's real
/// Downloads folder; tests inject a temporary one with its own defaults.
final class NotesDownloadsGrant: @unchecked Sendable {
    static let defaultsKey = "me.mattt.iMCP.notesDownloadsBookmark"

    /// The account's real Downloads folder. The sandbox gives this process a container home,
    /// so the folder is found through the account record, as `FilesRootStore.risk` finds home.
    static var realDownloadsURL: URL {
        let home = getpwuid(getuid()).flatMap { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
            .standardizedFileURL
    }

    /// Why a Downloads write did not run, worded for the client and for Settings.
    enum Failure: LocalizedError, CustomStringConvertible, Equatable {
        var description: String { errorDescription ?? "Downloads access was refused" }
        case notGranted
        case unusable
        case wrongFolder

        var errorDescription: String? {
            switch self {
            case .notGranted:
                return
                    "iMCP+ has no access to your real Downloads folder yet, so nothing was written there. Open iMCP+ Settings, choose Notes, and use \"Grant Downloads Access\" to grant your Downloads folder, then try again."
            case .unusable:
                return
                    "The saved access to your Downloads folder no longer works, so nothing was written there. Open iMCP+ Settings, choose Notes, and grant the Downloads folder again."
            case .wrongFolder:
                return "Choose your Downloads folder (~/Downloads)."
            }
        }
    }

    let expectedFolder: URL
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, expectedFolder: URL? = nil) {
        self.defaults = defaults
        self.expectedFolder = (expectedFolder ?? Self.realDownloadsURL).standardizedFileURL
    }

    var hasGrant: Bool {
        defaults.data(forKey: Self.defaultsKey) != nil
    }

    /// Stores a read-write bookmark for the folder the person chose in the panel.
    /// Throws `wrongFolder` unless it is the expected Downloads folder, links resolved.
    func storeGrant(for url: URL) throws {
        guard Self.canonical(url) == Self.canonical(expectedFolder) else { throw Failure.wrongFolder }
        let bookmark = try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(bookmark, forKey: Self.defaultsKey)
    }

    func removeGrant() {
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    /// Runs `operation` on the real Downloads folder inside the grant's scope, or throws
    /// `notGranted` while there is none and `unusable` while the stored bookmark resolves
    /// to no folder or to the wrong one.
    func withAccess<T>(_ operation: (URL) throws -> T) throws -> T {
        let (url, isStale) = try resolvedFolder()
        guard url.startAccessingSecurityScopedResource() else { throw Failure.unusable }
        defer { url.stopAccessingSecurityScopedResource() }
        renewIfStale(url, isStale: isStale)
        return try operation(url.standardizedFileURL)
    }

    /// The async form of `withAccess`, for a write whose saving step suspends.
    func withAccess<T>(_ operation: (URL) async throws -> T) async throws -> T {
        let (url, isStale) = try resolvedFolder()
        guard url.startAccessingSecurityScopedResource() else { throw Failure.unusable }
        defer { url.stopAccessingSecurityScopedResource() }
        renewIfStale(url, isStale: isStale)
        return try await operation(url.standardizedFileURL)
    }

    private func resolvedFolder() throws -> (url: URL, isStale: Bool) {
        guard let bookmarkData = defaults.data(forKey: Self.defaultsKey) else { throw Failure.notGranted }
        var isStale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw Failure.unusable
        }
        guard Self.canonical(url) == Self.canonical(expectedFolder) else { throw Failure.unusable }
        return (url, isStale)
    }

    /// A stale bookmark still resolves. Make it again while the folder is open; if that
    /// fails, this resolution still works, so keep the old one and try next time.
    private func renewIfStale(_ url: URL, isStale: Bool) {
        guard isStale,
            let renewed = try? url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        else { return }
        defaults.set(renewed, forKey: Self.defaultsKey)
    }

    private static func canonical(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
