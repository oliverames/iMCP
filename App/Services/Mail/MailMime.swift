import AppKit
import Envelope
import Foundation
import JSONSchema
import UniformTypeIdentifiers

/// One MIME leaf part of a message file, with its transfer-decoded bytes.
///
/// Part identifiers follow the engine's walk (`iter_body_parts` in
/// engine/emlx.py): multipart children are numbered from 1 and nested
/// parts join the numbers with dots (`2`, `1.2`); a lone leaf is `1`.
/// A part's bytes, still transfer-encoded until read. Most walks never need
/// an attachment's bytes, so decoding is deferred to `decoded` instead of
/// materialising every part's payload for every read tool.
enum MailMimePayload: Sendable, Equatable {
    case inline(Data)
    case base64(Data)
    case quotedPrintable(Data)

    var decoded: Data {
        switch self {
        case .inline(let data):
            data
        case .base64(let data):
            Data(base64Encoded: data, options: [.ignoreUnknownCharacters]) ?? Data()
        case .quotedPrintable(let data):
            MailMimeParts.decodeQuotedPrintable(data)
        }
    }

    /// The decoded length without decoding: base64 counts alphabet sextets,
    /// quoted-printable counts escapes exactly as the decoder consumes them.
    var decodedCount: Int {
        switch self {
        case .inline(let data):
            data.count
        case .base64(let data):
            Self.base64DecodedCount(data)
        case .quotedPrintable(let data):
            Self.quotedPrintableDecodedCount(data)
        }
    }

    private static func base64DecodedCount(_ data: Data) -> Int {
        var valid = 0
        var padding = 0
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                switch byte {
                case 65 ... 90, 97 ... 122, 48 ... 57, 43, 47:
                    valid += 1
                case 61:
                    padding += 1
                default:
                    break
                }
            }
        }
        guard valid > 0 else { return 0 }
        var count = (valid / 4) * 3
        switch valid % 4 {
        case 2: count += 1
        case 3: count += 2
        case 0: count -= min(padding, 2)
        default: break
        }
        return max(count, 0)
    }

    private static func quotedPrintableDecodedCount(_ data: Data) -> Int {
        func isHex(_ byte: UInt8) -> Bool {
            (0x30 ... 0x39).contains(byte) || (0x41 ... 0x46).contains(byte) || (0x61 ... 0x66).contains(byte)
        }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var count = 0
            var index = 0
            while index < bytes.count {
                if bytes[index] == 0x3D {
                    if index + 2 < bytes.count, bytes[index + 1] == 0x0D, bytes[index + 2] == 0x0A {
                        index += 3
                        continue
                    }
                    if index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                        index += 2
                        continue
                    }
                    if index + 2 < bytes.count, isHex(bytes[index + 1]), isHex(bytes[index + 2]) {
                        count += 1
                        index += 3
                        continue
                    }
                }
                count += 1
                index += 1
            }
            return count
        }
    }
}

struct MailMimePart: Sendable, Equatable {
    let partID: String
    let contentType: String
    let filename: String?
    /// Decoded byte count, or the X-Apple-Content-Length for a stub part.
    let size: Int?
    /// Whether the bytes are in the message file (not a stub, not empty).
    let downloaded: Bool
    /// Whether Mail kept the bytes outside the file and left only a stub.
    let isStub: Bool
    /// The part's bytes as encoded in the message; `payload` decodes on read.
    let encodedPayload: MailMimePayload
    /// The decoded bytes. Decoding is paid only by readers that need them.
    var payload: Data { encodedPayload.decoded }
    /// The decoded byte count, computed without decoding.
    var payloadCount: Int { encodedPayload.decodedCount }
    let isAttachment: Bool
    /// The Content-Type charset parameter, when the part named one.
    let charset: String?
}

/// A minimal MIME walker over raw .emlx bytes.
///
/// Ported from MailCTL's `parse_emlx_bytes`, `iter_body_parts`, and
/// `describe_parts` (engine/emlx.py, Federico Viticci, MIT licensed):
/// the .emlx byte-count framing, multipart boundary splitting, base64 and
/// quoted-printable transfer decoding, and the X-Apple-Content-Length
/// stub rule. Envelope's Content parser exposes no part payloads, so the
/// attachment bytes the engine reads come from this walk over the same
/// file bytes the store already hands out.
enum MailMimeParts {
    /// Every leaf part of the message in the .emlx file, in walk order.
    static func parts(in emlxData: Data) -> [MailMimePart] {
        guard let payload = rfc822Payload(in: emlxData) else { return [] }
        var parts: [MailMimePart] = []
        collect(data: payload, partID: "", depth: 0, into: &parts)
        return parts
    }

    /// The RFC 822 bytes inside .emlx framing: a decimal byte count line,
    /// that many bytes, then Mail's trailer plist.
    static func rfc822Payload(in data: Data) -> Data? {
        guard let newline = data.firstIndex(of: 0x0A) else { return nil }
        let countText = String(decoding: data[..<newline], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(countText), count >= 0 else { return nil }
        let start = data.index(after: newline)
        let end = data.index(start, offsetBy: count, limitedBy: data.endIndex)
        guard let end else { return nil }
        return data[start ..< end]
    }

    /// The message's top-level headers (unfolded, in order) from its RFC 822
    /// payload, or nil when the file has no readable framing.
    static func topLevelHeaders(in emlxData: Data) -> [(name: String, value: String)]? {
        guard let payload = rfc822Payload(in: emlxData) else { return nil }
        return splitHeadBody(payload).headers
    }

    /// The raw header block of the RFC 822 payload, exactly as received:
    /// everything before the blank line, folding intact (engine/emlx.py
    /// `raw_headers`).
    static func rawHeaderBlock(in emlxData: Data) -> String? {
        guard let payload = rfc822Payload(in: emlxData) else { return nil }
        return payload.withUnsafeBytes { buffer -> String? in
            guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = buffer.count
            var firstLFLF: Int?
            var index = 0
            while index < count {
                if index + 3 < count,
                    base[index] == 0x0D, base[index + 1] == 0x0A,
                    base[index + 2] == 0x0D, base[index + 3] == 0x0A
                {
                    return String(decoding: UnsafeBufferPointer(start: base, count: index), as: UTF8.self)
                }
                if firstLFLF == nil, index + 1 < count,
                    base[index] == 0x0A, base[index + 1] == 0x0A
                {
                    firstLFLF = index
                }
                index += 1
            }
            if let end = firstLFLF {
                return String(decoding: UnsafeBufferPointer(start: base, count: end), as: UTF8.self)
            }
            return nil
        }
    }

    /// The trailer plist after the RFC 822 payload in .emlx framing, when
    /// Mail left a readable one.
    static func trailer(in emlxData: Data) -> Any? {
        guard let newline = emlxData.firstIndex(of: 0x0A) else { return nil }
        let countText = String(decoding: emlxData[..<newline], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(countText), count >= 0 else { return nil }
        let start = emlxData.index(after: newline)
        let end = emlxData.index(start, offsetBy: count, limitedBy: emlxData.endIndex)
        guard let end, end < emlxData.endIndex else { return nil }
        let trailerData = Data(emlxData[end...])
        guard !trailerData.isEmpty,
            let plist = try? PropertyListSerialization.propertyList(from: trailerData, format: nil),
            plist is [String: Any]
        else { return nil }
        return plist
    }

    /// Maps a MIME charset name to a Foundation `String.Encoding`, falling back
    /// to UTF-8 for unknown names.
    static func stringEncoding(for charset: String?) -> String.Encoding {
        let name = (charset ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch name {
        case "iso-8859-1", "latin1", "iso8859-1", "iso_8859-1":
            return .isoLatin1
        case "windows-1252", "cp1252":
            return .windowsCP1252
        case "iso-8859-2":
            return .isoLatin2
        case "shift_jis", "sjis":
            return .shiftJIS
        case "euc-jp":
            return .japaneseEUC
        case "iso-2022-jp":
            return .iso2022JP
        case "utf-16", "utf16":
            return .utf16
        case "utf-32", "utf32":
            return .utf32
        case "us-ascii", "ascii":
            return .ascii
        default:
            return .utf8
        }
    }

    private static func decodeBytes(_ bytes: [UInt8], charset: String?) -> String {
        let encoding = stringEncoding(for: charset)
        if encoding == .utf8 {
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(bytes: bytes, encoding: encoding) ?? String(decoding: bytes, as: UTF8.self)
    }

    /// One part's payload as text, decoded in its declared charset with a
    /// UTF-8 fallback (engine/emlx.py `_decode_text`): unknown charsets and
    /// undecodable bytes become replacement characters, never a refusal.
    static func decodeText(_ part: MailMimePart) -> String {
        let encoding = stringEncoding(for: part.charset)
        if encoding == .utf8 {
            return String(decoding: part.payload, as: UTF8.self)
        }
        return String(bytes: Array(part.payload), encoding: encoding)
            ?? String(decoding: part.payload, as: UTF8.self)
    }

    /// Decodes RFC 2047 encoded-words (`=?charset?B?...?=` and `=?charset?Q?...?=`)
    /// inside a header or parameter value, collapsing whitespace between adjacent
    /// encoded-words per RFC 2047 §6.2.
    static func decodeRFC2047(_ input: String) -> String {
        guard input.contains("=?") else { return input }
        let chars = Array(input)
        let count = chars.count
        var output = ""
        var index = 0
        var lastWasEncodedWord = false
        var pendingWhitespace = ""

        func hexNibble(_ c: Character) -> UInt8? {
            guard let ascii = c.asciiValue else { return nil }
            switch ascii {
            case 0x30 ... 0x39: return ascii - 0x30
            case 0x41 ... 0x46: return ascii - 0x41 + 10
            case 0x61 ... 0x66: return ascii - 0x61 + 10
            default: return nil
            }
        }

        while index < count {
            if chars[index] == "=", index + 1 < count, chars[index + 1] == "?" {
                // Find the 3 remaining '?' delimiters of =?charset?enc?text?=
                var q1: Int?
                var q2: Int?
                var q3: Int?
                var scan = index + 2
                while scan < count {
                    if chars[scan] == "?" {
                        if q1 == nil {
                            q1 = scan
                        } else if q2 == nil {
                            q2 = scan
                        } else if scan + 1 < count, chars[scan + 1] == "=" {
                            q3 = scan
                            break
                        }
                    } else if chars[scan].isWhitespace {
                        break
                    }
                    scan += 1
                }
                if let q1, let q2, let q3, q2 == q1 + 2 {
                    let rawCharset = String(chars[(index + 2) ..< q1])
                    let charset = rawCharset.split(separator: "*", maxSplits: 1).first.map(String.init) ?? rawCharset
                    let encodingChar = chars[q1 + 1].lowercased()
                    let payloadSlice = chars[(q2 + 1) ..< q3]
                    var decodedWord: String?
                    if encodingChar == "b" {
                        let b64 = String(payloadSlice)
                        if let data = Data(base64Encoded: b64) {
                            decodedWord = decodeBytes(Array(data), charset: charset)
                        }
                    } else if encodingChar == "q" {
                        var bytes: [UInt8] = []
                        var p = 0
                        let slice = Array(payloadSlice)
                        while p < slice.count {
                            if slice[p] == "_" {
                                bytes.append(0x20)
                                p += 1
                            } else if slice[p] == "=", p + 2 < slice.count,
                                let hi = hexNibble(slice[p + 1]),
                                let lo = hexNibble(slice[p + 2])
                            {
                                bytes.append((hi << 4) | lo)
                                p += 3
                            } else {
                                bytes.append(contentsOf: String(slice[p]).utf8)
                                p += 1
                            }
                        }
                        decodedWord = decodeBytes(bytes, charset: charset)
                    }
                    if let decodedWord {
                        if !lastWasEncodedWord {
                            output += pendingWhitespace
                        }
                        pendingWhitespace = ""
                        output += decodedWord
                        lastWasEncodedWord = true
                        index = q3 + 2
                        continue
                    }
                }
            }
            if lastWasEncodedWord, chars[index] == " " || chars[index] == "\t" {
                pendingWhitespace.append(chars[index])
                index += 1
                continue
            }
            if !pendingWhitespace.isEmpty {
                output += pendingWhitespace
                pendingWhitespace = ""
            }
            lastWasEncodedWord = false
            output.append(chars[index])
            index += 1
        }
        if !pendingWhitespace.isEmpty {
            output += pendingWhitespace
        }
        return output
    }

    /// Decodes an RFC 2231 extended parameter value (`charset'lang'percent-encoded`).
    static func decodeRFC2231(_ raw: String) -> String {
        let parts = raw.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            return decodeRFC2047(raw)
        }
        let charset = String(parts[0])
        let encoded = Array(String(parts[2]).utf8)
        func hexVal(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30 ... 0x39: byte - 0x30
            case 0x41 ... 0x46: byte - 0x41 + 10
            case 0x61 ... 0x66: byte - 0x61 + 10
            default: nil
            }
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(encoded.count)
        var i = 0
        while i < encoded.count {
            if encoded[i] == 0x25, i + 2 < encoded.count,
                let hi = hexVal(encoded[i + 1]),
                let lo = hexVal(encoded[i + 2])
            {
                bytes.append((hi << 4) | lo)
                i += 3
            } else {
                bytes.append(encoded[i])
                i += 1
            }
        }
        return decodeBytes(bytes, charset: charset)
    }

    /// Resolves an attachment filename from `Content-Disposition` and `Content-Type`
    /// parameters, supporting RFC 2231 (`filename*=`, `filename*0*=...`) and
    /// RFC 2047 (`=?charset?B/Q?...?=`).
    static func decodeFilename(
        dispositionParams: [String: String],
        contentTypeParams: [String: String]
    ) -> String? {
        func extract(base: String, from params: [String: String]) -> String? {
            if let extended = params["\(base)*"] {
                return decodeRFC2231(extended)
            }
            // RFC 2231 continuations: base*0*, base*1*, ... or base*0, base*1, ...
            var segments: [(index: Int, value: String, encoded: Bool)] = []
            let prefix = "\(base)*"
            for (key, value) in params where key.hasPrefix(prefix) {
                let suffix = String(key.dropFirst(prefix.count))
                let isEncoded = suffix.hasSuffix("*")
                let numPart = isEncoded ? String(suffix.dropLast()) : suffix
                if let idx = Int(numPart), idx >= 0 {
                    segments.append((idx, value, isEncoded))
                }
            }
            if !segments.isEmpty {
                segments.sort { $0.index < $1.index }
                let joined = segments.map(\.value).joined()
                if segments.contains(where: \.encoded) {
                    return decodeRFC2231(joined)
                }
                return decodeRFC2047(joined)
            }
            if let plain = params[base] {
                return decodeRFC2047(plain)
            }
            return nil
        }
        return extract(base: "filename", from: dispositionParams)
            ?? extract(base: "name", from: contentTypeParams)
    }

    /// The first non-attachment text part of one subtype, as the engine's
    /// `first_text_part` finds it.
    static func firstTextPart(parts: [MailMimePart], subtype: String) -> MailMimePart? {
        parts.first {
            $0.contentType == "text/\(subtype)" && !$0.isAttachment
        }
    }

    /// Body text and format over walked parts, following the engine's
    /// `body_text` (engine/emlx.py): plain preferred, a blank plain part
    /// beside HTML falls back to the HTML converted to text, and `html`
    /// asks for the HTML source itself. Falls back to Envelope's decoded
    /// body when the walk found no parts.
    static func bodyText(
        parts: [MailMimePart],
        html: Bool,
        fallback content: Envelope.Content?
    ) -> (text: String, format: String) {
        if parts.isEmpty, let content {
            return (content.body, content.mediaType == "text/html" ? "html" : "text")
        }
        let plain = firstTextPart(parts: parts, subtype: "plain")
        let htmlPart = firstTextPart(parts: parts, subtype: "html")
        if html {
            if let htmlPart {
                return (decodeText(htmlPart), "html")
            }
            if let plain {
                return (decodeText(plain), "text")
            }
            return ("", "text")
        }
        if let plain {
            let text = decodeText(plain)
            if htmlPart == nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (text, "text")
            }
        }
        if let htmlPart {
            return (MailHTMLText.text(in: decodeText(htmlPart)), "text")
        }
        if let content {
            return (content.body, content.mediaType == "text/html" ? "html" : "text")
        }
        return ("", "text")
    }

    private static func collect(data: Data, partID: String, depth: Int, into parts: inout [MailMimePart]) {
        guard depth <= 32 else { return }
        let (headers, body) = splitHeadBody(data)
        func header(_ name: String) -> String? {
            headers.first { $0.name.lowercased() == name }?.value
        }
        let contentType = parameters(in: header("content-type") ?? "")
        if contentType.main.hasPrefix("multipart/"),
            let boundary = contentType.params["boundary"], !boundary.isEmpty
        {
            let segments = splitMultipart(body: body, boundary: boundary)
            for (index, segment) in segments.enumerated() {
                let childID = partID.isEmpty ? "\(index + 1)" : "\(partID).\(index + 1)"
                collect(data: segment, partID: childID, depth: depth + 1, into: &parts)
            }
            return
        }

        let disposition = parameters(in: header("content-disposition") ?? "")
        let filename = decodeFilename(dispositionParams: disposition.params, contentTypeParams: contentType.params)
        let encoding = (header("content-transfer-encoding") ?? "").lowercased()
        // Retained as encoded; decoding is deferred until a reader asks for
        // this part's bytes (see MailMimePayload).
        let encodedPayload: MailMimePayload
        switch encoding {
        case "base64":
            encodedPayload = .base64(body)
        case "quoted-printable":
            encodedPayload = .quotedPrintable(body)
        default:
            encodedPayload = .inline(body)
        }
        let decodedCount = encodedPayload.decodedCount
        let appleLength = header("x-apple-content-length").flatMap {
            Int($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let isStub = appleLength != nil && decodedCount == 0
        let size = decodedCount == 0 ? appleLength : decodedCount
        parts.append(
            MailMimePart(
                partID: partID.isEmpty ? "1" : partID,
                contentType: contentType.main.isEmpty ? "text/plain" : contentType.main,
                filename: filename,
                size: size,
                downloaded: !isStub && decodedCount > 0,
                isStub: isStub,
                encodedPayload: encodedPayload,
                isAttachment: disposition.main == "attachment" || filename != nil,
                charset: contentType.params["charset"]
            )
        )
    }

    /// Splits a part into its headers (unfolded, in order) and its body slice without copying the body.
    private static func splitHeadBody(_ data: Data) -> (headers: [(name: String, value: String)], body: Data) {
        var headers: [(String, String)] = []
        let bodyStart: Int? = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0
            var index = 0
            while index < bytes.count {
                if bytes[index] == 0x0A {
                    let lineEnd = (index > start && bytes[index - 1] == 0x0D) ? index - 1 : index
                    if lineEnd == start {
                        return index + 1
                    }
                    let line = String(
                        decoding: UnsafeBufferPointer(
                            start: bytes.baseAddress?.advanced(by: start),
                            count: lineEnd - start
                        ),
                        as: UTF8.self
                    )
                    if (line.hasPrefix(" ") || line.hasPrefix("\t")), !headers.isEmpty {
                        let folded = line.trimmingCharacters(in: .whitespaces)
                        headers[headers.count - 1].1 += " " + folded
                    } else if let colon = line.firstIndex(of: ":") {
                        let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                        let value = String(line[line.index(after: colon)...])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        headers.append((name, value))
                    }
                    start = index + 1
                }
                index += 1
            }
            return nil
        }
        guard let bodyStart, bodyStart < data.count else {
            return (headers, Data())
        }
        let sliceStart = data.index(data.startIndex, offsetBy: bodyStart)
        return (headers, data[sliceStart ..< data.endIndex])
    }

    /// The parameter list of a header value: its main value and its `; key=value` parameters.
    private static func parameters(in headerValue: String) -> (main: String, params: [String: String]) {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        for character in headerValue {
            if character == "\"" {
                inQuotes.toggle()
                current.append(character)
            } else if character == ";", !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current)
        let main = (parts.first ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        var params: [String: String] = [:]
        for part in parts.dropFirst() {
            guard let equal = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<equal]).trimmingCharacters(in: .whitespaces).lowercased()
            var value = String(part[part.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            params[key] = value
        }
        return (main, params)
    }

    /// The body segments between boundary delimiter lines as zero-copy `Data` slices,
    /// preamble and epilogue dropped.
    private static func splitMultipart(body: Data, boundary: String) -> [Data] {
        let delimiterBytes = Array(("--" + boundary).utf8)
        let closingBytes = Array(("--" + boundary + "--").utf8)
        var ranges: [Range<Int>] = []
        body.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var currentStart: Int?
            var lineStart = 0

            func isSpaceOrTab(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A }

            func matches(_ target: [UInt8], in start: Int, end: Int) -> Bool {
                var lo = start
                var hi = end
                while lo < hi && isSpaceOrTab(bytes[lo]) { lo += 1 }
                while hi > lo && isSpaceOrTab(bytes[hi - 1]) { hi -= 1 }
                guard hi - lo == target.count else { return false }
                for i in 0 ..< target.count where bytes[lo + i] != target[i] { return false }
                return true
            }

            func appendSegment(start: Int, end: Int) {
                var segEnd = end
                if segEnd - start >= 2, bytes[segEnd - 2] == 0x0D, bytes[segEnd - 1] == 0x0A {
                    segEnd -= 2
                } else if segEnd > start, bytes[segEnd - 1] == 0x0A {
                    segEnd -= 1
                }
                ranges.append(start ..< segEnd)
            }

            while lineStart < count {
                var lineEnd = lineStart
                while lineEnd < count && bytes[lineEnd] != 0x0A { lineEnd += 1 }
                let nextLineStart = lineEnd < count ? lineEnd + 1 : count
                let contentEnd = (lineEnd > lineStart && bytes[lineEnd - 1] == 0x0D) ? lineEnd - 1 : lineEnd

                if matches(delimiterBytes, in: lineStart, end: contentEnd) {
                    if let segStart = currentStart {
                        appendSegment(start: segStart, end: lineStart)
                    }
                    currentStart = nextLineStart
                } else if matches(closingBytes, in: lineStart, end: contentEnd) {
                    if let segStart = currentStart {
                        appendSegment(start: segStart, end: lineStart)
                    }
                    currentStart = nil
                    break
                }
                lineStart = nextLineStart
            }
            if let segStart = currentStart {
                appendSegment(start: segStart, end: count)
            }
        }
        let base = body.startIndex
        return ranges.map { range in
            body[body.index(base, offsetBy: range.lowerBound) ..< body.index(base, offsetBy: range.upperBound)]
        }
    }

    static func decodeQuotedPrintable(_ data: Data) -> Data {
        func hexValue(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30 ... 0x39: byte - 0x30
            case 0x41 ... 0x46: byte - 0x41 + 10
            case 0x61 ... 0x66: byte - 0x61 + 10
            default: nil
            }
        }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var output: [UInt8] = []
            output.reserveCapacity(bytes.count)
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x3D {
                    if index + 2 < bytes.count, bytes[index + 1] == 0x0D, bytes[index + 2] == 0x0A {
                        index += 3
                        continue
                    }
                    if index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                        index += 2
                        continue
                    }
                    if index + 2 < bytes.count,
                        let high = hexValue(bytes[index + 1]),
                        let low = hexValue(bytes[index + 2])
                    {
                        output.append(high << 4 | low)
                        index += 3
                        continue
                    }
                }
                output.append(byte)
                index += 1
            }
            return Data(output)
        }
    }

    static func decodeQuotedPrintable(_ bytes: [UInt8]) -> Data {
        decodeQuotedPrintable(Data(bytes))
    }
}

/// Calendar payloads inside a message: the iCalendar text parts Mail
/// attached, and the VEVENTs each one declares.
///
/// Ported from `calendar_payloads` and `parse_vevents` in MailCTL's
/// engine/emlx.py (Federico Viticci, MIT licensed): parts whose content
/// type is text/calendar or application/ics, or whose filename ends in
/// .ics, contribute their decoded text; VEVENT fields are read line by
/// line with space-folded continuations joined and property parameters
/// (`DTSTART;TZID=...:`) dropped from the field name. Field values pass
/// through as stored; nothing is date-parsed.
enum MailCalendarEvents {
    /// The iCalendar texts among a message's MIME leaf parts.
    static func payloads(in parts: [MailMimePart]) -> [String] {
        parts.compactMap { part in
            let isCalendar =
                part.contentType == "text/calendar" || part.contentType == "application/ics"
                || (part.filename?.lowercased().hasSuffix(".ics") ?? false)
            return isCalendar ? MailMimeParts.decodeText(part) : nil
        }
    }

    /// One VEVENT as a tool object: source, uid, summary, location,
    /// start, end, and description, null when the event omits a field.
    static func parseVEvents(_ icsText: String) -> [Value] {
        var events: [Value] = []
        var current: [String: String] = [:]
        var key = ""
        for rawLine in icsText.replacingOccurrences(of: "\r\n", with: "\n").split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(rawLine)
            if line.hasPrefix(" "), !key.isEmpty {
                current[key] = (current[key] ?? "") + String(line.dropFirst())
                continue
            }
            let uppercased = line.uppercased()
            if uppercased == "BEGIN:VEVENT" {
                current = [:]
                key = ""
                continue
            }
            if uppercased == "END:VEVENT" {
                if !current.isEmpty {
                    events.append(veventValue(current))
                }
                current = [:]
                key = ""
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon]
            key = String(name.split(separator: ";", maxSplits: 1).first ?? "").uppercased()
            current[key] = String(line[line.index(after: colon)...])
        }
        return events
    }

    private static func veventValue(_ fields: [String: String]) -> Value {
        func field(_ name: String) -> Value {
            fields[name].map(Value.string) ?? .null
        }
        return .object([
            "source": .string("text/calendar"),
            "uid": field("UID"),
            "summary": field("SUMMARY"),
            "location": field("LOCATION"),
            "start": field("DTSTART"),
            "end": field("DTEND"),
            "description": field("DESCRIPTION"),
        ])
    }
}

/// Mailbox URL to on-disk `.mbox` tree to separately stored attachment files.
///
/// Ported from MailCTL's locator (engine/locator.py, Federico Viticci, MIT
/// licensed). Resolved paths must stay inside the resolved attachments
/// folder, so a hostile attachment_id or filename cannot escape the store.
enum MailLocator {
    /// The reversed decimal digits of rowid/1000, as Mail nests its Data folders.
    static func digitDirs(rowID: Int64) -> [String] {
        let reduced = rowID / 1000
        guard reduced > 0 else { return [] }
        return String(reduced).reversed().map(String.init)
    }

    static func isContained(path: String, in folderPath: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let folder = URL(fileURLWithPath: folderPath).resolvingSymlinksInPath().path
        return resolved == folder || resolved.hasPrefix(folder + "/")
    }

    /// The `.mbox` folder a mailbox URL names under the store directory.
    ///
    /// A file URL that already ends in `.mbox` inside this store names the
    /// folder itself (On My Mac mailboxes); other URLs follow the engine's
    /// account-plus-segments construction.
    static func mboxPath(versionURL: URL, mailboxURL: String) -> URL {
        if let url = URL(string: mailboxURL), url.isFileURL,
            (url.path as NSString).lastPathComponent.hasSuffix(".mbox"),
            isContained(path: url.path, in: versionURL.path)
        {
            return URL(fileURLWithPath: url.path)
        }
        guard let components = URLComponents(string: mailboxURL) else { return versionURL }
        let account = components.host ?? components.user ?? ""
        var url = versionURL.appendingPathComponent(account)
        // Segments are percent-decoded, as the engine's locator unquotes
        // them: Mail folders are named for the decoded segment
        // ("[Gmail].mbox", "Sent Messages.mbox"), not its URL spelling.
        for segment in components.percentEncodedPath.split(separator: "/") {
            let decoded = String(segment).removingPercentEncoding ?? String(segment)
            // A decoded segment carrying a separator (or a dot segment) would
            // let `appendingPathComponent` walk out of the store: the mailbox
            // URL comes from the index an IMAP server can name folders into,
            // so refuse the construction instead of probing outside
            // `versionURL`, as the direct-.mbox branch above already requires.
            guard !decoded.isEmpty, decoded != ".", decoded != "..",
                !decoded.contains("/"), !decoded.contains("\\")
            else { return versionURL }
            url = url.appendingPathComponent("\(decoded).mbox")
        }
        guard isContained(path: url.path, in: versionURL.path) else { return versionURL }
        return url
    }

    /// One message file the locator names under its mailbox folder, when
    /// Mail left one: `<rowid>.emlx`, then `.partial.emlx`, then `.emlxpart`
    /// (engine/locator.py `locate_emlx`).
    struct EmlxLocation: Sendable, Equatable {
        let path: URL
        let kind: String
    }

    static func locateEmlx(
        versionURL: URL,
        mailboxURL: String,
        storeUUID: String?,
        rowID: Int64
    ) -> EmlxLocation? {
        guard let storeUUID, !storeUUID.isEmpty else { return nil }
        var dir = mboxPath(versionURL: versionURL, mailboxURL: mailboxURL)
            .appendingPathComponent(storeUUID)
            .appendingPathComponent("Data")
        for digit in digitDirs(rowID: rowID) {
            dir = dir.appendingPathComponent(digit)
        }
        let messages = dir.appendingPathComponent("Messages")
        let candidates = [
            ("\(rowID).emlx", "emlx"),
            ("\(rowID).partial.emlx", "partial.emlx"),
            ("\(rowID).emlxpart", "emlxpart"),
        ]
        for (name, kind) in candidates {
            let url = messages.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                return EmlxLocation(path: url, kind: kind)
            }
        }
        return nil
    }

    /// The file Mail saved for one separately stored part, when it has one.
    static func locateAttachment(
        versionURL: URL,
        mailboxURL: String,
        storeUUID: String?,
        rowID: Int64,
        attachmentID: String,
        filename: String?
    ) -> URL? {
        guard let storeUUID, !storeUUID.isEmpty else { return nil }
        var dir = mboxPath(versionURL: versionURL, mailboxURL: mailboxURL)
            .appendingPathComponent(storeUUID)
            .appendingPathComponent("Data")
        for digit in digitDirs(rowID: rowID) {
            dir = dir.appendingPathComponent(digit)
        }
        let root = dir.appendingPathComponent("Attachments").appendingPathComponent(String(rowID))
        let rootResolved = root.resolvingSymlinksInPath()
        let folder = root.appendingPathComponent(attachmentID).resolvingSymlinksInPath()
        guard folder.path.hasPrefix(rootResolved.path + "/") else { return nil }
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }

        func containedFile(_ url: URL) -> URL? {
            let resolved = url.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(folder.path + "/"),
                FileManager.default.fileExists(atPath: resolved.path)
            else { return nil }
            return resolved
        }
        if let filename, !filename.isEmpty {
            if let target = containedFile(folder.appendingPathComponent(filename)) {
                return target
            }
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            return nil
        }
        let files =
            names
            .filter { !$0.hasPrefix(".") }
            .map { folder.appendingPathComponent($0) }
            .compactMap(containedFile)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if files.count == 1 {
            return files[0]
        }
        if let filename {
            let lowered = filename.lowercased()
            if let match = files.first(where: { $0.lastPathComponent.lowercased() == lowered }) {
                return match
            }
        }
        return files.first
    }
}

/// One merged attachment row: MIME part, index row, and on-disk file joined.
struct MailAttachmentEntry: Sendable {
    let partID: String
    let name: String?
    let contentType: String?
    let size: Int?
    let downloaded: Bool
    let stub: Bool
    let path: URL?
    let part: MailMimePart?

    /// Whether Mail keeps this part's bytes outside the message file.
    var isStoredSeparately: Bool {
        stub || path != nil
    }
}

/// The engine's attachment merge (`_attachment_rows`, engine/commands_reads.py,
/// Federico Viticci, MIT licensed): MIME parts first in walk order, then
/// index-only rows; a located file supplies size and download state.
enum MailAttachments {
    static func fileSize(_ url: URL) -> Int? {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else {
            return nil
        }
        return size.intValue
    }

    /// The file's bytes when they fit, or the size that refused them. The read
    /// itself is bounded: a size that could not be read, or a file that grows
    /// between the size check and the read, never loads past `maxBytes`.
    static func boundedData(_ url: URL, maxBytes: Int) -> (data: Data?, tooLargeSize: Int?) {
        if let fileSize = fileSize(url), fileSize > maxBytes {
            return (nil, fileSize)
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return (nil, nil) }
        defer { try? handle.close() }
        var data = Data()
        data.reserveCapacity(min(maxBytes, 1 << 20))
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: 1 << 16) ?? Data()
            } catch {
                return (nil, nil)
            }
            if chunk.isEmpty { return (data, nil) }
            data.append(chunk)
            if data.count > maxBytes {
                return (nil, fileSize(url) ?? data.count)
            }
        }
    }

    static func merged(
        parts: [MailMimePart],
        dbRows: [(partID: String, name: String?)],
        locate: (String, String?) -> URL?
    ) -> [MailAttachmentEntry] {
        let dbNames = Dictionary(
            dbRows.map { ($0.partID, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        var results: [MailAttachmentEntry] = []
        var seen = Set<String>()
        for part in parts {
            if !(part.isAttachment || part.isStub || part.filename != nil),
                part.contentType.hasPrefix("text/")
            {
                continue
            }
            let disk = locate(part.partID, part.filename)
            results.append(
                MailAttachmentEntry(
                    partID: part.partID,
                    name: part.filename ?? (dbNames[part.partID] ?? nil),
                    contentType: part.contentType,
                    size: disk.flatMap(fileSize) ?? part.size,
                    downloaded: disk != nil || (part.downloaded && !part.isStub),
                    stub: part.isStub,
                    path: disk,
                    part: part
                )
            )
            seen.insert(part.partID)
        }
        for row in dbRows where !seen.contains(row.partID) {
            let disk = locate(row.partID, row.name)
            results.append(
                MailAttachmentEntry(
                    partID: row.partID,
                    name: row.name,
                    contentType: nil,
                    size: disk.flatMap(fileSize),
                    downloaded: disk != nil,
                    stub: disk == nil,
                    path: disk,
                    part: nil
                )
            )
        }
        return results
    }

    /// The media type for a filename's extension, as the engine's guess.
    static func guessedMimeType(name: String?) -> String? {
        guard let name, !name.isEmpty else { return nil }
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        return UTType(filenameExtension: ext)?.preferredMIMEType
    }
}

/// Conversation grouping and thread shaping.
///
/// Ported from MailCTL's `thread_row` (engine/rows.py, Federico Viticci, MIT
/// licensed), with participants read from sender addresses only: the native
/// list reads do not load recipients.
enum MailThreads {
    static func threadValues(conversations: [Int64?], rows: [MailIndexMessageRow]) -> [Value] {
        conversations.map { conversationID in
            threadValue(conversationID: conversationID, rows: rows.filter { $0.conversationID == conversationID })
        }
    }

    static func threadValue(conversationID: Int64?, rows: [MailIndexMessageRow]) -> Value {
        .object(
            threadObject(
                conversationID: conversationID,
                messages: rows.map { $0.value(forFields: .full) },
                rows: rows
            )
        )
    }

    static func threadObject(
        conversationID: Int64?,
        messages: [Value],
        rows: [MailIndexMessageRow]
    ) -> [String: Value] {
        var participants: [Value] = []
        var seen = Set<String>()
        for row in rows {
            if let sender = row.senderAddress, seen.insert(sender).inserted {
                participants.append(["email": .string(sender)])
            }
        }
        return [
            "conversationId": conversationID.map { Value.int(Int($0)) } ?? .null,
            "threadRef": conversationID.map { Value.string("conv:\($0)") } ?? .null,
            "count": .int(messages.count),
            "unreadCount": .int(rows.filter { $0.isRead == false }.count),
            "flaggedCount": .int(rows.filter { $0.flaggedValue == true }.count),
            "participants": .array(participants),
            "latest": messages.first ?? .null,
            "messages": .array(messages),
        ]
    }
}

extension EngineCatalog {
    /// The engine whose tools iMCP offers under the Mail service.
    static let mailEngine = "mail"
}

enum MailError: LocalizedError, CustomStringConvertible, Equatable {
    case invalidArgument(String)
    case accessExpired
    case folderNotReadable
    case composeFailed
    case messageContentUnavailable

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let message):
            return "Invalid argument: \(message)"
        case .accessExpired:
            return "Mail folder access has expired. Switch Mail off and on to select the folder again."
        case .folderNotReadable:
            return
                "Mail folder access is unavailable. Switch Mail off and on to select ~/Library/Mail. Composition remains available."
        case .composeFailed:
            return "The default email app could not open the compose URL."
        case .messageContentUnavailable:
            return
                "The message content is not available locally, so it cannot be forwarded. Open the message in Mail to download it, then try again."
        }
    }
}

struct MailToolError: LocalizedError, CustomStringConvertible {
    let underlying: any Swift.Error

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch underlying {
        case Envelope.MailError.mailboxNotFound:
            return
                "Invalid argument: mailbox does not exist in the local index. Use a current @id string from mail_mailboxes_list, for example \"V10:12\"; do not use the url field."
        case Envelope.Message.FetchRequest.ValidationError.limitOutOfRange:
            return "Invalid argument: limit must be 1 through 100"
        case Envelope.Message.FetchRequest.ValidationError.invalidDateRange:
            return "Invalid argument: start must be before end"
        case Envelope.MailError.indexNotFound:
            return
                "Mail access is unavailable: no local Envelope Index was found. Switch Mail off and on to select ~/Library/Mail."
        case Envelope.MailError.indexNotReadable:
            return
                "Mail access is unavailable. The index and its live WAL files must be readable. Switch Mail off and on to retry folder access."
        case Envelope.MailError.unsupportedJournalMode:
            return
                "Mail reading is unavailable because the index is not in WAL mode. iMCP+ will not change Mail's database settings."
        case Envelope.MailError.databaseBusy:
            return "Mail reading is busy. Try again later; iMCP+ does not wait for database locks."
        case Envelope.MailError.unsupportedMailbox:
            return "Unsupported mailbox storage mapping. Metadata search and composition remain available."
        default:
            return underlying.localizedDescription
        }
    }
}

extension Envelope.Account {
    var value: Value {
        [
            "@id": .string(id),
            "email": email.map(Value.string) ?? .null,
        ]
    }
}

extension Envelope.Mailbox {
    /// The mailbox's guessed special role, if its name or URL names one.
    var role: MailMailboxRole? {
        MailMailboxRole.heuristic(name: name, url: url)
    }

    /// The mailbox as a JSON object for tool output.
    var value: Value {
        [
            "@id": .string(id.description),
            "name": name.map(Value.string) ?? .null,
            "url": url.map(Value.string) ?? .null,
            "role": role.map { Value.string($0.rawValue) } ?? .null,
            "account": account?.value ?? .null,
        ]
    }
}

extension Envelope.Message {
    /// The record as a JSON object for tool output.
    var value: Value {
        [
            "@id": .string(id.description),
            // The string form of the home mailbox's `Mailbox.ID`, `store:rowID`.
            "mailbox": .string("\(id.store):\(id.mailboxID)"),
            "subject": subject.map(Value.string) ?? .null,
            "sender": [
                "email": sender.map(Value.string) ?? .null
            ],
            "dateReceived": .string(date.formatted(.iso8601)),
            "isRead": .bool(isRead),
        ]
    }

    /// The record at one row width.
    ///
    /// Minimal drops the mailbox (the engine's minimal rows carry id, date,
    /// sender, subject and read state; its flagged, conversationId and
    /// threadRef have no Envelope counterpart and are omitted at every
    /// width). Full adds the index `message_id` text and the home mailbox
    /// URL when Envelope records them.
    func value(forFields fields: MailSearchFields) -> Value {
        switch fields {
        case .minimal:
            return [
                "@id": .string(id.description),
                "subject": subject.map(Value.string) ?? .null,
                "sender": [
                    "email": sender.map(Value.string) ?? .null
                ],
                "dateReceived": .string(date.formatted(.iso8601)),
                "isRead": .bool(isRead),
            ]
        case .standard:
            return value
        case .full:
            var object = value.objectValue ?? [:]
            object["messageID"] = messageID.map(Value.string) ?? .null
            object["mailboxURL"] = mailboxURL.map(Value.string) ?? .null
            return .object(object)
        }
    }
}

extension Envelope.Content {
    /// The content as a JSON object for tool output.
    /// - Parameter maxChars: When given, the text is cut after it and `truncated` says whether it was.
    func value(for identifier: Envelope.Message.Identifier, maxChars: Int? = nil) -> Value {
        let cut = MailTextTruncation.truncated(body, maxChars: maxChars)
        var object: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "EmailMessage",
            "@id": .string(identifier.description),
            "headers": .array(headers.map { ["name": .string($0.name), "value": .string($0.value)] }),
            "text": .string(cut.text),
            "encodingFormat": .string(mediaType),
            "attachment": .array(attachments.map(\.value)),
        ]
        if maxChars != nil {
            object["truncated"] = .bool(cut.truncated)
        }
        return .object(object)
    }
}

extension Envelope.Content.Attachment {
    /// The attachment as a JSON object for tool output.
    var value: Value {
        [
            "name": filename.map(Value.string) ?? .null,
            "encodingFormat": .string(mediaType),
            "isStoredSeparately": .bool(isStoredSeparately),
        ]
    }
}

extension Envelope.Store.SearchResult {
    var value: Value {
        Self.pageValue(records: records, nextCursor: nextCursor, indexedMessageCount: indexedMessageCount)
    }

    /// Returns the value of one page of search results.
    ///
    /// When `indexedMessageCount` is `nil`,
    /// the scope count is unavailable because it passed the time limit.
    static func pageValue(
        records: [Envelope.Message],
        nextCursor: Envelope.Message.FetchRequest.Cursor?,
        indexedMessageCount: Int?,
        fields: MailSearchFields = .standard
    ) -> Value {
        let description: String
        switch indexedMessageCount {
        case 0:
            description =
                "No messages are indexed locally in the selected scope. The mailbox may be empty or Mail may not have indexed it yet. Open Mail to check account sync."
        case nil:
            description =
                "The number of indexed messages in the selected scope could not be counted within the time limit, so the count is unavailable. Sync status and server message counts are unavailable."
        default:
            description =
                "The count covers locally indexed messages in the selected scope before search filters and pagination. Sync status and server message counts are unavailable."
        }
        return [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "itemListElement": .array(records.map { $0.value(forFields: fields) }),
            "nextCursor": nextCursor.map { .string($0.description) } ?? .null,
            "localIndex": [
                "indexedMessageCount": indexedMessageCount.map { Value.int($0) } ?? .null,
                "syncStatus": "unknown",
                "description": .string(description),
            ],
        ]
    }
}

/// A draft that the default email app opens from a `mailto` URL.
struct MailComposition {
    /// Comma-separated recipient addresses.
    var to: String?
    var cc: String?
    var bcc: String?
    var subject: String?
    /// Plain-text body. Line breaks of any kind become CRLF in the URL.
    var body: String?

    var url: URL {
        get throws {
            let forbidden = CharacterSet.controlCharacters.union(.newlines)
            for field in [to, cc, bcc, subject].compactMap({ $0 }) {
                guard !field.unicodeScalars.contains(where: forbidden.contains) else {
                    throw MailError.invalidArgument(
                        "recipients and subject must not contain line breaks or control characters"
                    )
                }
            }

            let body = body?
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "\r\n")
            let fields = [("cc", cc), ("bcc", bcc), ("subject", subject), ("body", body)]
                .compactMap { name, value in value.map { name + "=" + Self.encode($0) } }
            let recipients = (to ?? "")
                .split(separator: ",", omittingEmptySubsequences: false)
                .map { Self.encode(String($0)) }
                .joined(separator: ",")

            let query = fields.isEmpty ? "" : "?" + fields.joined(separator: "&")
            guard let url = URL(string: "mailto:" + recipients + query) else {
                throw MailError.composeFailed
            }
            return url
        }
    }

    /// Opens the draft. The opener returns whether an app accepted the URL.
    func open(using opener: (URL) -> Bool) throws {
        guard opener(try url) else {
            throw MailError.composeFailed
        }
    }

    /// Encodes everything but RFC 3986 unreserved characters,
    /// so no part of a field can act as a `mailto` delimiter.
    private static func encode(_ text: String) -> String {
        let unreserved = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
        )
        return text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}
