import Foundation
import JSONSchema
import MCP

/// A command line that the person typed, with places for what the client fills in.
///
/// The syntax follows the usage lines that command-line tools print:
///
///     rg [--ignore-case] [--max-count {limit:integer}] {pattern} {folder}
///
/// - `{name}` is text that the client must give. `{name:integer}` and `{name:number}` are numbers.
/// - `{name...}` is a list, where each item is one argument.
/// - In a command that runs without asking, `{name}`, `{name:path}`, `{name...}` and `{name:path...}`
///   are paths, which must be inside a folder shared with Files. `{name:text}` and `{name:text...}`
///   are text that the program doesn't open as a file.
/// - `[ ... ]` is optional. A group without a placeholder is a switch, named after its first word.
/// - Quotes keep spaces in one argument. Nothing inside single quotes is read as a placeholder.
///
/// No shell reads the line or the values:
/// each word becomes one argument, whatever characters it holds.
struct TerminalCommand: Equatable, Sendable {
    struct Parameter: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case text
            case integer
            case number
            case list
            case flag
        }

        let name: String
        let kind: Kind
        let isRequired: Bool
        /// Whether the value is a path, which a read-only run must keep inside the shared folders.
        let isPath: Bool
    }

    enum Segment: Equatable, Sendable {
        case literal(String)
        case placeholder(String)
    }

    struct Word: Equatable, Sendable {
        var segments: [Segment]
    }

    enum Part: Equatable, Sendable {
        case word(Word)
        /// Words that are passed together or not at all.
        /// `flag` names the switch that adds them when they hold no placeholder.
        case optional([Word], flag: String?)
    }

    let program: String
    let parts: [Part]
    let parameters: [Parameter]
    /// Whether a client can pass options of its own, through a list that doesn't follow `--`.
    /// Such a tool can't be called read-only, since an option can change what the program does.
    let acceptsOptions: Bool

    init(_ line: String) throws {
        var words = try Self.split(line)
        guard !words.isEmpty else { throw TerminalError("Type a command.") }
        guard case .word(let first) = words.removeFirst(),
            first.segments.count == 1, case .literal(let program) = first.segments[0]
        else { throw TerminalError("The command must start with a program, without braces or brackets.") }
        if let refusal = TerminalProgramPolicy.refusal(forProgramAt: program) { throw TerminalError(refusal) }
        self.program = program

        var parameters: [Parameter] = []
        var parts: [Part] = []
        var acceptsOptions = false
        var optionsEnded = false

        func add(_ parameter: Parameter) throws {
            guard !parameters.contains(where: { $0.name == parameter.name }) else {
                throw TerminalError("\(parameter.name) is used twice. Give each placeholder its own name.")
            }
            parameters.append(parameter)
        }

        /// Records a word's placeholders, whose declarations are still in `name:type` form.
        func declare(_ word: Word, isRequired: Bool) throws -> Word {
            var segments: [Segment] = []
            for segment in word.segments {
                guard case .placeholder(let declaration) = segment else {
                    segments.append(segment)
                    continue
                }
                let (name, kind, isPath) = try Self.parse(declaration: declaration)
                if kind == .list {
                    guard word.segments.count == 1 else {
                        throw TerminalError("{\(declaration)} must be a word of its own.")
                    }
                    if !optionsEnded { acceptsOptions = true }
                }
                try add(Parameter(name: name, kind: kind, isRequired: isRequired, isPath: isPath))
                segments.append(.placeholder(name))
            }
            return Word(segments: segments)
        }

        for part in words {
            switch part {
            case .word(let word):
                parts.append(.word(try declare(word, isRequired: true)))
                if word.segments == [.literal("--")] { optionsEnded = true }
            case .optional(let group, _):
                let hasPlaceholder = group.contains { word in
                    word.segments.contains { if case .placeholder = $0 { true } else { false } }
                }
                if hasPlaceholder {
                    // A `--` in the group protects what follows it there, and nothing after the group,
                    // which may be left out.
                    let outside = optionsEnded
                    let declared = try group.map { word in
                        let declared = try declare(word, isRequired: false)
                        if word.segments == [.literal("--")] { optionsEnded = true }
                        return declared
                    }
                    optionsEnded = outside
                    parts.append(.optional(declared, flag: nil))
                } else {
                    let name = try Self.flagName(for: group)
                    try add(Parameter(name: name, kind: .flag, isRequired: false, isPath: false))
                    parts.append(.optional(group, flag: name))
                }
            }
        }
        self.parts = parts
        self.parameters = parameters
        self.acceptsOptions = acceptsOptions
    }

    /// A word that reads back as `text` exactly: as it is when it is plain, otherwise in single quotes,
    /// where nothing is read as a placeholder.
    static func quoted(_ text: String) -> String {
        let plain = text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._+-".contains($0)) }
        if plain, !text.isEmpty { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Reading the line

    /// Splits the line into words and optional groups, honoring quotes and backslashes.
    private static func split(_ line: String) throws -> [Part] {
        let characters = Array(line)
        var parts: [Part] = []
        var group: [Word]?
        var segments: [Segment] = []
        var literal = ""
        // Quotes can make a word that is empty, which still counts.
        var hasWord = false
        var quote: Character?
        var index = 0

        func endLiteral() {
            if !literal.isEmpty {
                segments.append(.literal(literal))
                literal = ""
            }
        }
        func endWord() {
            endLiteral()
            if hasWord {
                let word = Word(segments: segments.isEmpty ? [.literal("")] : segments)
                if group != nil { group?.append(word) } else { parts.append(.word(word)) }
            }
            segments = []
            hasWord = false
        }

        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil

            if quote == "'" {
                if character == "'" { quote = nil } else { literal.append(character) }
            } else if character == "\\", let next,
                quote == nil || next == "\"" || next == "\\" || next == "{"
            {
                literal.append(next)
                hasWord = true
                index += 1
            } else if character == "{", let end = characters[(index + 1)...].firstIndex(of: "}"),
                isPlaceholder(String(characters[(index + 1) ..< end]))
            {
                endLiteral()
                segments.append(.placeholder(String(characters[(index + 1) ..< end])))
                hasWord = true
                index = end
            } else if character == "\"" {
                quote = quote == nil ? "\"" : nil
                hasWord = true
            } else if quote != nil {
                literal.append(character)
            } else if character == "'" {
                quote = "'"
                hasWord = true
            } else if character.isWhitespace {
                endWord()
            } else if character == "[", !hasWord {
                guard group == nil else { throw TerminalError("Optional groups can't hold other groups.") }
                group = []
            } else if character == "]", group != nil, next?.isWhitespace ?? true {
                endWord()
                guard let words = group, !words.isEmpty else { throw TerminalError("An optional group is empty.") }
                parts.append(.optional(words, flag: nil))
                group = nil
            } else {
                literal.append(character)
                hasWord = true
            }
            index += 1
        }
        guard quote == nil else { throw TerminalError("A quote isn't closed.") }
        endWord()
        guard group == nil else {
            throw TerminalError("An optional group isn't closed with ]. Put a literal [ in quotes.")
        }
        return parts
    }

    /// Whether the text between braces declares a placeholder.
    /// Other braces, such as `{}` or a JSON filter, are ordinary characters.
    private static func isPlaceholder(_ text: String) -> Bool {
        text.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]{0,63}(:[a-z]+)?(\.\.\.)?/) != nil
    }

    /// A placeholder's name, kind, and whether it is a path. Without a type, a value is a path,
    /// so that a read-only command checks it unless its author said that it is only text.
    private static func parse(declaration: String) throws -> (String, Parameter.Kind, Bool) {
        let isList = declaration.hasSuffix("...")
        let typed = isList ? String(declaration.dropLast(3)) : declaration
        let pieces = typed.split(separator: ":", maxSplits: 1).map(String.init)
        let textKind: Parameter.Kind = isList ? .list : .text
        guard pieces.count == 2 else { return (typed, textKind, true) }
        switch (pieces[1], isList) {
        case ("path", _): return (pieces[0], textKind, true)
        case ("text", _), ("string", _): return (pieces[0], textKind, false)
        case ("integer", false): return (pieces[0], .integer, false)
        case ("number", false): return (pieces[0], .number, false)
        case (_, true):
            throw TerminalError("{\(declaration)} is a list, whose items are text or paths.")
        default:
            throw TerminalError("{\(declaration)} has an unknown type. Use text, path, integer, or number.")
        }
    }

    private static func flagName(for group: [Word]) throws -> String {
        let first = group[0].segments.reduce(into: "") { text, segment in
            if case .literal(let value) = segment { text += value }
        }
        let name = first.drop { $0 == "-" }
            .prefix { $0 != "=" }
            .map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "_" }
            .joined()
        guard !name.isEmpty, name.contains(where: { $0 != "_" }) else {
            throw TerminalError("iMCP+ can't name the switch [\(first)]. Start the group with an option.")
        }
        return String(name.prefix(64))
    }

    // MARK: - Filling in the line

    /// The program's arguments for what a client gave.
    ///
    /// A value that could be read as an option is refused,
    /// except after `--`, in a list, as a number, or attached to text that the person typed.
    func arguments(for values: [String: Value], home: String) throws -> [String] {
        let names = Set(parameters.map(\.name))
        if let unknown = values.keys.sorted().first(where: { !names.contains($0) }) {
            throw TerminalError("Unknown argument: \(unknown)")
        }
        let given = values.filter { $0.value != .null }
        for parameter in parameters where parameter.isRequired && given[parameter.name] == nil {
            throw TerminalError("Missing argument: \(parameter.name)")
        }
        var result: [String] = []
        var optionsEnded = false

        func append(_ word: Word) throws {
            if word.segments.count == 1, case .placeholder(let name) = word.segments[0],
                parameters.contains(where: { $0.name == name && $0.kind == .list })
            {
                guard case .array(let items) = given[name] else { throw TerminalError("\(name) must be a list.") }
                for item in items {
                    guard case .string(let text) = item, !text.contains("\0") else {
                        throw TerminalError("Every item of \(name) must be text.")
                    }
                    result.append(text)
                }
                return
            }
            var argument = ""
            for (position, segment) in word.segments.enumerated() {
                switch segment {
                case .literal(let text):
                    // The person's own `~/` means their home folder. A client's never does.
                    argument += position == 0 && text.hasPrefix("~/") ? home + text.dropFirst() : text
                case .placeholder(let name):
                    let kind = parameters.first { $0.name == name }?.kind ?? .text
                    let text = try Self.text(given[name], kind: kind, name: name)
                    if argument.isEmpty, kind == .text, !optionsEnded, text.utf8.first == UInt8(ascii: "-") {
                        throw TerminalError(
                            "\(name) can't start with \"-\", because the program would read it as an option."
                        )
                    }
                    argument += text
                }
            }
            result.append(argument)
        }

        for part in parts {
            switch part {
            case .word(let word):
                try append(word)
                if word.segments == [.literal("--")] { optionsEnded = true }
            case .optional(let words, let flag):
                if let flag {
                    switch given[flag] {
                    case nil, .bool(false): continue
                    case .bool(true): for word in words { try append(word) }
                    default: throw TerminalError("\(flag) must be true or false.")
                    }
                } else {
                    let needed = words.flatMap(\.segments).compactMap { segment -> String? in
                        if case .placeholder(let name) = segment { name } else { nil }
                    }
                    // An empty list adds nothing, so its option mustn't be passed either.
                    let present = needed.filter { given[$0] != nil && given[$0] != .array([]) }
                    if present.isEmpty { continue }
                    guard present.count == needed.count else {
                        throw TerminalError("Give \(needed.joined(separator: " and ")) together, or neither.")
                    }
                    let outside = optionsEnded
                    for word in words {
                        try append(word)
                        if word.segments == [.literal("--")] { optionsEnded = true }
                    }
                    optionsEnded = outside
                }
            }
        }
        return result
    }

    // MARK: - Recognizing a filled-in line

    /// Whether a client could have made exactly these arguments with this command.
    func produces(_ arguments: [String], home: String) -> Bool {
        values(producing: arguments, home: home) != nil
    }

    /// Values with which a client could have made exactly these arguments with this command, or nil.
    ///
    /// It looks for values that fit and then fills the line in with them, so a match passes
    /// every check that `arguments(for:home:)` makes. A word that mixes text and a placeholder never matches.
    func values(producing arguments: [String], home: String) -> [String: Value]? {
        guard arguments.count <= 256 else { return nil }
        let kinds = Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.kind) })
        var found: [String: Value]?

        func expected(_ word: Word) -> String? {
            var text = ""
            for (position, segment) in word.segments.enumerated() {
                guard case .literal(let value) = segment else { return nil }
                text += position == 0 && value.hasPrefix("~/") ? home + value.dropFirst() : value
            }
            return text
        }

        /// Every way that `words` can take arguments from `start`, with the values that they bind.
        func bind(_ words: ArraySlice<Word>, from start: Int, _ values: [String: Value]) -> [(Int, [String: Value])] {
            guard let word = words.first else { return [(start, values)] }
            let rest = words.dropFirst()
            if let literal = expected(word) {
                guard start < arguments.count, arguments[start] == literal else { return [] }
                return bind(rest, from: start + 1, values)
            }
            guard word.segments.count == 1, case .placeholder(let name) = word.segments[0], let kind = kinds[name]
            else { return [] }
            if kind == .list {
                return (start ... arguments.count).flatMap { end in
                    var bound = values
                    bound[name] = .array(arguments[start ..< end].map { .string($0) })
                    return bind(rest, from: end, bound)
                }
            }
            guard start < arguments.count else { return [] }
            let argument = arguments[start]
            var bound = values
            switch kind {
            case .integer:
                guard let number = Int(argument) else { return [] }
                bound[name] = .int(number)
            case .number:
                if let number = Int(argument) {
                    bound[name] = .int(number)
                } else if let number = Double(argument) {
                    bound[name] = .double(number)
                } else {
                    return []
                }
            default:
                bound[name] = .string(argument)
            }
            return bind(rest, from: start + 1, bound)
        }

        func visit(_ index: Int, _ position: Int, _ values: [String: Value]) {
            guard found == nil else { return }
            guard index < parts.count else {
                if position == arguments.count, (try? self.arguments(for: values, home: home)) == arguments {
                    found = values
                }
                return
            }
            switch parts[index] {
            case .word(let word):
                for (next, bound) in bind([word][...], from: position, values) { visit(index + 1, next, bound) }
            case .optional(let words, let flag):
                visit(index + 1, position, values)
                for (next, var bound) in bind(words[...], from: position, values) where next > position {
                    if let flag { bound[flag] = .bool(true) }
                    visit(index + 1, next, bound)
                }
            }
        }
        visit(0, 0, [:])
        return found
    }

    /// The values of the path placeholders, each item of a list on its own.
    func pathValues(in values: [String: Value]) -> [String] {
        parameters.filter(\.isPath).flatMap { parameter -> [String] in
            switch values[parameter.name] {
            case .string(let text)?: [text]
            case .array(let items)?: items.compactMap(\.stringValue)
            default: []
            }
        }
    }

    private static func text(_ value: Value?, kind: Parameter.Kind, name: String) throws -> String {
        switch (kind, value) {
        case (.text, .string(let text)) where !text.contains("\0"):
            return text
        case (.integer, .int(let number)):
            return String(number)
        case (.number, .int(let number)):
            return String(number)
        case (.number, .double(let number)) where number.isFinite:
            return String(number)
        case (.integer, _):
            throw TerminalError("\(name) must be a whole number.")
        case (.number, _):
            throw TerminalError("\(name) must be a number.")
        default:
            throw TerminalError("\(name) must be text.")
        }
    }

    // MARK: - Schema

    /// The tool's input schema, using `descriptions` for the parameters that have one.
    func inputSchema(descriptions: [String: String]) -> Value {
        var properties: [String: Value] = [:]
        for parameter in parameters {
            var property: [String: Value] = [:]
            switch parameter.kind {
            case .text: property["type"] = "string"
            case .integer: property["type"] = "integer"
            case .number: property["type"] = "number"
            case .flag: property["type"] = "boolean"
            case .list:
                property["type"] = "array"
                property["items"] = ["type": "string"]
            }
            let written = descriptions[parameter.name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var description = written
            if description.isEmpty {
                switch parameter.kind {
                case .flag: description = "Adds \(usage(ofFlag: parameter.name)) to the command."
                case .list: description = "Arguments, one per item."
                default: break
                }
            }
            if !description.isEmpty { property["description"] = .string(description) }
            properties[parameter.name] = .object(property)
        }
        return .object([
            "type": "object",
            "properties": .object(properties),
            "required": .array(parameters.filter(\.isRequired).map { .string($0.name) }),
            "additionalProperties": false,
        ])
    }

    private func usage(ofFlag name: String) -> String {
        for part in parts {
            if case .optional(let words, let flag) = part, flag == name {
                return words.map { word in
                    word.segments.reduce(into: "") { text, segment in
                        if case .literal(let value) = segment { text += value }
                    }
                }.joined(separator: " ")
            }
        }
        return name
    }
}
