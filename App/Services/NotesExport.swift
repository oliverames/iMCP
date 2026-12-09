import Foundation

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
            if !FileManager.default.fileExists(atPath: url.path) { return url }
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
                let closed = close(descriptor)
                guard closed == 0 else { throw Self.failure("could not finish \(name) in \(directory.path)") }
            } catch {
                close(descriptor)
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
