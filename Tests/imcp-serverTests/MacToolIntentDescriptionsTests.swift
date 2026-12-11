import MCP
import XCTest

/// App Store Connect rejects builds whose App Intent descriptions name
/// iPhone, iPad, Mac, Apple, or Siri (ITMS-90626, rejected under build 41).
/// Intents act on the user's computer, so their descriptions say
/// "this device" and "the user's computer" / "this computer" instead.
/// This scans both iOS and macOS intent sources so a rewording cannot reintroduce a forbidden word.
final class MacToolIntentDescriptionsTests: XCTestCase {
    // Pinned at prep HEAD and re-verified at apply time: every IntentDescription
    // and every @Parameter/@Property description in iOS/ and App/Intents/ is extracted below.
    // A new intent or parameter must update these counts deliberately.
    private static let expectedIntentDescriptionCount = 23
    private static let expectedParameterDescriptionCount = 22
    private static let expectedPropertyDescriptionCount = 7
    private static let expectedMacIntentDescriptionCount = 23
    private static let expectedMacParameterDescriptionCount = 22
    private static let expectedMacPropertyDescriptionCount = 7

    func testIntentAndParameterDescriptionsAvoidForbiddenWords() throws {
        let directory = Self.repositoryRoot().appendingPathComponent("iOS")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: directory.path),
            "Missing iOS directory at \(directory.path)"
        )
        let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: nil
        )
        var files: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension == "swift" { files.append(url) }
        }
        files.sort { $0.path < $1.path }
        XCTAssertFalse(files.isEmpty, "No Swift sources found in iOS at \(directory.path)")

        var intentDescriptions: [String] = []
        var searchKeywords: [String] = []
        var parameterDescriptions: [String] = []
        var propertyDescriptions: [String] = []
        var violations: [String] = []
        for file in files {
            let source = String(decoding: try Data(contentsOf: file), as: UTF8.self)
            let intents = Self.intentDescriptions(in: source)
            let keywords = Self.intentSearchKeywords(in: source)
            let parameters = Self.attributeDescriptions(named: "@Parameter(", in: source)
            let properties = Self.attributeDescriptions(named: "@Property(", in: source)
            intentDescriptions.append(contentsOf: intents)
            searchKeywords.append(contentsOf: keywords)
            parameterDescriptions.append(contentsOf: parameters)
            propertyDescriptions.append(contentsOf: properties)
            for description in intents + keywords + parameters + properties
            where Self.containsForbiddenWord(description) {
                violations.append("\(file.lastPathComponent): \(description)")
            }
        }

        XCTAssertEqual(intentDescriptions.count, Self.expectedIntentDescriptionCount)
        XCTAssertEqual(parameterDescriptions.count, Self.expectedParameterDescriptionCount)
        XCTAssertEqual(propertyDescriptions.count, Self.expectedPropertyDescriptionCount)
        XCTAssertFalse(searchKeywords.isEmpty)
        XCTAssertTrue(
            violations.isEmpty,
            "Forbidden words in intent descriptions:\n" + violations.joined(separator: "\n")
        )
    }

    func testMacIntentAndParameterDescriptionsAvoidForbiddenWords() throws {
        let directory = Self.repositoryRoot().appendingPathComponent("App/Intents")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: directory.path),
            "Missing App/Intents directory at \(directory.path)"
        )
        let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: nil
        )
        var files: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension == "swift" { files.append(url) }
        }
        files.sort { $0.path < $1.path }
        XCTAssertFalse(files.isEmpty, "No Swift sources found in App/Intents at \(directory.path)")

        var intentDescriptions: [String] = []
        var searchKeywords: [String] = []
        var parameterDescriptions: [String] = []
        var propertyDescriptions: [String] = []
        var violations: [String] = []
        for file in files {
            let source = String(decoding: try Data(contentsOf: file), as: UTF8.self)
            let intents = Self.intentDescriptions(in: source)
            let keywords = Self.intentSearchKeywords(in: source)
            let parameters = Self.attributeDescriptions(named: "@Parameter(", in: source)
            let properties = Self.attributeDescriptions(named: "@Property(", in: source)
            intentDescriptions.append(contentsOf: intents)
            searchKeywords.append(contentsOf: keywords)
            parameterDescriptions.append(contentsOf: parameters)
            propertyDescriptions.append(contentsOf: properties)
            for description in intents + keywords + parameters + properties
            where Self.containsForbiddenWord(description) {
                violations.append("\(file.lastPathComponent): \(description)")
            }
        }

        XCTAssertEqual(intentDescriptions.count, Self.expectedMacIntentDescriptionCount)
        XCTAssertEqual(parameterDescriptions.count, Self.expectedMacParameterDescriptionCount)
        XCTAssertEqual(propertyDescriptions.count, Self.expectedMacPropertyDescriptionCount)
        XCTAssertFalse(searchKeywords.isEmpty)
        XCTAssertTrue(
            violations.isEmpty,
            "Forbidden words in macOS intent descriptions:\n" + violations.joined(separator: "\n")
        )
    }

    func testSharedSiriCatalogAndHelpers() throws {
        let tools: [MCP.Tool] = [
            MCP.Tool(
                name: "safari_tabs_list",
                description: "List open Safari tabs. Extra detail.",
                inputSchema: .object([:])
            ),
            MCP.Tool(
                name: "notes_read",
                description: "Read a note.",
                inputSchema: .object([
                    "type": "object",
                    "properties": .object([
                        "id": .object(["type": "string"]),
                        "format": .object(["type": "string"]),
                    ]),
                    "required": .array([.string("id")]),
                ])
            ),
        ]
        XCTAssertEqual(MacToolCatalog.area(of: "safari_tabs_list"), "safari")
        XCTAssertTrue(MacToolCatalog.isCatalogRequest("list_my_mac_s_tools"))
        XCTAssertFalse(MacToolCatalog.isCatalogRequest("safari_tabs_list"))

        let summaryJSON = MacToolCatalog.json(tools, area: "")
        XCTAssertTrue(summaryJSON.contains("\"count\":2"))
        XCTAssertTrue(summaryJSON.contains("safari_tabs_list"))

        let detailJSON = MacToolCatalog.json(tools, area: "notes_read")
        XCTAssertTrue(detailJSON.contains("\"id\":\"string\""))
        XCTAssertTrue(detailJSON.contains("\"format\":\"string, optional\""))

        XCTAssertEqual(MacToolArguments.summary([:]), "no arguments")
        XCTAssertEqual(ContactQuery.field(for: "oliver@example.com"), "email")
        XCTAssertEqual(ContactQuery.field(for: "+1 802-555-0100"), "phone")
        XCTAssertEqual(ContactQuery.field(for: "Oliver Ames"), "name")

        let merged = MacMailResults.merged([
            .object([
                "itemListElement": .array([
                    .object(["@id": "1", "dateReceived": "2026-12-10T10:00:00Z"]),
                    .object(["@id": "2", "dateReceived": "2026-12-11T10:00:00Z"]),
                ])
            ]),
            .object([
                "itemListElement": .array([
                    .object(["@id": "2", "dateReceived": "2026-12-11T10:00:00Z"])
                ])
            ]),
        ])
        let data = try XCTUnwrap(merged.data(using: .utf8))
        let decoded = try JSONDecoder().decode(Value.self, from: data)
        let ids = decoded.objectValue?["itemListElement"]?.arrayValue?.compactMap {
            $0.objectValue?["@id"]?.stringValue
        }
        XCTAssertEqual(ids, ["2", "1"])
    }

    func testTheForbiddenWordPatternFlagsForbiddenWords() {
        // The first sample is the d880182 pre-image App Store Connect rejected.
        let flagged = [
            "Gets the user's current location on the iPhone or iPad.",
            "On this Mac, ask Siri.",
            "Macs and Apples",
            "Siri's answer",
            "mac_tools",
            "my_mac",
            "IPHONE",
        ]
        for sample in flagged {
            XCTAssertTrue(Self.containsForbiddenWord(sample), sample)
        }
    }

    func testTheForbiddenWordPatternSparesEmbeddedSubstrings() {
        let spared = [
            "machine",
            "pineapple",
            "Gets the user's current location on this device.",
            "Runs a tool on the user's computer.",
        ]
        for sample in spared {
            XCTAssertFalse(Self.containsForbiddenWord(sample), sample)
        }
    }

    func testExtractionReadsEscapedQuotesInsideParameterDescriptions() {
        let source = """
            @Parameter(
                title: "Arguments JSON",
                description: "The tool's arguments as a JSON object, such as {\\"query\\":\\"budget\\"}. Use {} for a tool that takes no arguments.",
                default: "{}"
            )
            """
        XCTAssertEqual(
            Self.parameterDescriptions(in: source),
            [
                "The tool's arguments as a JSON object, such as {\"query\":\"budget\"}. Use {} for a tool that takes no arguments."
            ]
        )
    }

    func testExtractionReadsTheFirstLiteralOfEachIntentDescription() {
        let source = """
            static let description = IntentDescription(
                "Gets the user's current location on the iPhone or iPad.",
                searchKeywords: ["location"]
            )
            """
        XCTAssertEqual(
            Self.intentDescriptions(in: source),
            ["Gets the user's current location on the iPhone or iPad."]
        )
    }

    // MARK: - Scanning

    private static let forbiddenPattern = "(?i)(?<![A-Za-z0-9])(iphone|ipad|mac|apple|siri)s?(?![A-Za-z0-9])"

    private static let forbiddenRegex = try! NSRegularExpression(pattern: forbiddenPattern)

    static func containsForbiddenWord(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return forbiddenRegex.firstMatch(in: text, range: range) != nil
    }

    static func intentDescriptions(in source: String) -> [String] {
        let characters = Array(source)
        return occurrences(of: "IntentDescription(", in: characters).compactMap { start in
            stringLiteral(in: characters, from: start + "IntentDescription(".count)
        }
    }

    static func intentSearchKeywords(in source: String) -> [String] {
        let characters = Array(source)
        var keywords: [String] = []
        for start in occurrences(of: "IntentDescription(", in: characters) {
            let open = start + "IntentDescription(".count - 1
            guard let close = matchingParen(in: characters, open: open) else { continue }
            let segment = Array(characters[open ... close])
            guard let kwStart = occurrences(of: "searchKeywords:", in: segment).first else { continue }
            var index = kwStart + "searchKeywords:".count
            while index < segment.count, segment[index] != "[", segment[index] != ")" { index += 1 }
            guard index < segment.count, segment[index] == "[" else { continue }
            index += 1
            while index < segment.count, segment[index] != "]" {
                if segment[index] == "\"" {
                    if let literal = stringLiteral(in: segment, from: index) {
                        keywords.append(literal)
                    }
                    index =
                        isTripleQuote(in: segment, at: index)
                        ? skippingTripleQuoted(in: segment, from: index)
                        : skippingQuoted(in: segment, from: index)
                } else {
                    index += 1
                }
            }
        }
        return keywords
    }

    static func parameterDescriptions(in source: String) -> [String] {
        attributeDescriptions(named: "@Parameter(", in: source)
    }

    static func attributeDescriptions(named attribute: String, in source: String) -> [String] {
        let characters = Array(source)
        return occurrences(of: attribute, in: characters).compactMap { start in
            let open = start + attribute.count - 1
            guard let close = matchingParen(in: characters, open: open) else { return nil }
            let segment = Array(characters[open ... close])
            guard let descriptionStart = occurrences(of: "description:", in: segment).first else { return nil }
            return stringLiteral(in: segment, from: descriptionStart + "description:".count)
        }
    }

    static func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// Finds occurrences of `needle` outside Swift comments and string literals.
    private static func occurrences(of needle: String, in characters: [Character]) -> [Int] {
        let needle = Array(needle)
        guard !needle.isEmpty, characters.count >= needle.count else { return [] }
        var found: [Int] = []
        var index = 0
        while index < characters.count {
            if characters[index] == "/", index + 1 < characters.count, characters[index + 1] == "/" {
                index = skippingLineComment(in: characters, from: index)
                continue
            }
            if characters[index] == "/", index + 1 < characters.count, characters[index + 1] == "*" {
                index = skippingBlockComment(in: characters, from: index)
                continue
            }
            if isTripleQuote(in: characters, at: index) {
                index = skippingTripleQuoted(in: characters, from: index)
                continue
            }
            if characters[index] == "\"" {
                index = skippingQuoted(in: characters, from: index)
                continue
            }
            if index <= characters.count - needle.count,
                Array(characters[index ..< (index + needle.count)]) == needle
            {
                found.append(index)
                index += needle.count
            } else {
                index += 1
            }
        }
        return found
    }

    /// Returns the index of the `)` matching the `(` at `open`, skipping over
    /// string literals and comments so parentheses inside them do not count.
    private static func matchingParen(in characters: [Character], open: Int) -> Int? {
        var depth = 0
        var index = open
        while index < characters.count {
            if characters[index] == "/", index + 1 < characters.count, characters[index + 1] == "/" {
                index = skippingLineComment(in: characters, from: index)
                continue
            }
            if characters[index] == "/", index + 1 < characters.count, characters[index + 1] == "*" {
                index = skippingBlockComment(in: characters, from: index)
                continue
            }
            if isTripleQuote(in: characters, at: index) {
                index = skippingTripleQuoted(in: characters, from: index)
                continue
            }
            if characters[index] == "\"" {
                index = skippingQuoted(in: characters, from: index)
                continue
            }
            if characters[index] == "(" {
                depth += 1
            } else if characters[index] == ")" {
                depth -= 1
                if depth == 0 { return index }
            }
            index += 1
        }
        return nil
    }

    /// Returns the first string literal at or after `start`, or nil if a `)`
    /// closes the call before any literal appears.
    private static func stringLiteral(in characters: [Character], from start: Int) -> String? {
        var index = start
        while index < characters.count {
            if characters[index] == "/", index + 1 < characters.count, characters[index + 1] == "/" {
                index = skippingLineComment(in: characters, from: index)
                continue
            }
            if characters[index] == "/", index + 1 < characters.count, characters[index + 1] == "*" {
                index = skippingBlockComment(in: characters, from: index)
                continue
            }
            if characters[index] == ")" { return nil }
            if characters[index] == "\"" {
                if isTripleQuote(in: characters, at: index) {
                    let contentStart = index + 3
                    let end = skippingTripleQuoted(in: characters, from: index)
                    return String(characters[contentStart ..< max(contentStart, end - 3)])
                }
                var result = ""
                index += 1
                while index < characters.count {
                    let character = characters[index]
                    if character == "\\", index + 1 < characters.count {
                        result.append(characters[index + 1])
                        index += 2
                        continue
                    }
                    if character == "\"" || character == "\n" { break }
                    result.append(character)
                    index += 1
                }
                return result
            }
            index += 1
        }
        return nil
    }

    private static func skippingLineComment(in characters: [Character], from start: Int) -> Int {
        var index = start
        while index < characters.count, characters[index] != "\n" { index += 1 }
        return index
    }

    private static func skippingBlockComment(in characters: [Character], from start: Int) -> Int {
        var index = start + 2
        while index + 1 < characters.count {
            if characters[index] == "*", characters[index + 1] == "/" { return index + 2 }
            index += 1
        }
        return characters.count
    }

    private static func isTripleQuote(in characters: [Character], at index: Int) -> Bool {
        index + 2 < characters.count
            && characters[index] == "\""
            && characters[index + 1] == "\""
            && characters[index + 2] == "\""
    }

    private static func skippingTripleQuoted(in characters: [Character], from start: Int) -> Int {
        var index = start + 3
        while index + 2 < characters.count {
            if characters[index] == "\"", characters[index + 1] == "\"", characters[index + 2] == "\"" {
                return index + 3
            }
            index += 1
        }
        return characters.count
    }

    private static func skippingQuoted(in characters: [Character], from start: Int) -> Int {
        var index = start + 1
        while index < characters.count {
            let character = characters[index]
            if character == "\\" {
                index += 2
                continue
            }
            if character == "\"" { return index + 1 }
            if character == "\n" { return index }
            index += 1
        }
        return characters.count
    }
}
