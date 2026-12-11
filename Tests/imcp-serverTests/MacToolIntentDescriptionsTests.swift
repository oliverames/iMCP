import XCTest

/// App Store Connect rejects iOS builds whose App Intent descriptions name
/// iPhone, iPad, Mac, Apple, or Siri (ITMS-90626, rejected under build 41).
/// Intents on the phone act on the user's computer, so their descriptions say
/// "this device" and "the user's computer" instead. This scans the intent
/// sources so a rewording cannot reintroduce a forbidden word.
final class MacToolIntentDescriptionsTests: XCTestCase {
    // Pinned at prep HEAD and re-verified at apply time: every IntentDescription
    // and every @Parameter description: in iOS/Intents is extracted below. A new
    // intent or parameter must update these counts deliberately.
    private static let expectedIntentDescriptionCount = 23
    private static let expectedParameterDescriptionCount = 22

    func testIntentAndParameterDescriptionsAvoidForbiddenWords() throws {
        let directory = Self.repositoryRoot().appendingPathComponent("iOS/Intents")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: directory.path),
            "Missing iOS/Intents directory at \(directory.path)"
        )
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "swift" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(files.isEmpty, "No Swift sources found in iOS/Intents at \(directory.path)")

        var intentDescriptions: [String] = []
        var parameterDescriptions: [String] = []
        var violations: [String] = []
        for file in files {
            let source = String(decoding: try Data(contentsOf: file), as: UTF8.self)
            let intents = Self.intentDescriptions(in: source)
            let parameters = Self.parameterDescriptions(in: source)
            intentDescriptions.append(contentsOf: intents)
            parameterDescriptions.append(contentsOf: parameters)
            for description in intents + parameters where Self.containsForbiddenWord(description) {
                violations.append("\(file.lastPathComponent): \(description)")
            }
        }

        XCTAssertEqual(intentDescriptions.count, Self.expectedIntentDescriptionCount)
        XCTAssertEqual(parameterDescriptions.count, Self.expectedParameterDescriptionCount)
        XCTAssertTrue(
            violations.isEmpty,
            "Forbidden words in intent descriptions:\n" + violations.joined(separator: "\n")
        )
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

    static func parameterDescriptions(in source: String) -> [String] {
        let characters = Array(source)
        return occurrences(of: "@Parameter(", in: characters).compactMap { start in
            let open = start + "@Parameter(".count - 1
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

    private static func occurrences(of needle: String, in characters: [Character]) -> [Int] {
        let needle = Array(needle)
        guard !needle.isEmpty, characters.count >= needle.count else { return [] }
        var found: [Int] = []
        var start = 0
        while start <= characters.count - needle.count {
            if Array(characters[start ..< (start + needle.count)]) == needle {
                found.append(start)
                start += needle.count
            } else {
                start += 1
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
