import Foundation
import MCP

/// Checks a command's arguments against the only things that its rules allow.
///
/// A command line reaches the same data as the engine's tools,
/// but its options can also read and write any file and change the engine's own settings.
/// So nothing runs unless a rule lists the command and every option that it carries.
/// An option must be spelled in full, because a parser may accept a shortened one that no rule names.
struct EngineArgumentCheck {
    var rules: [EngineCommandRule]
    var leadingFlags: [String] = []
    /// The folders whose files a command may read.
    var readRoots: [String] = []
    var home: String = NSHomeDirectory()
    /// Whether the command comes from a client on another device, which can't name any file on this Mac.
    var isRemote = false

    /// What may run, with each input file replaced by the path that was checked.
    /// Checked JSON is written again from what was read, so that the engine reads exactly what was checked.
    struct Checked: Equatable {
        var arguments: [String]
        var standardInput: String?
    }

    func check(_ arguments: [String], standardInput: String? = nil) throws -> Checked {
        if arguments.contains(where: { $0.contains("\0") }) {
            throw EngineError("Arguments can't contain a null character.")
        }
        var start = 0
        while start < arguments.count, leadingFlags.contains(arguments[start]) { start += 1 }
        guard let (rule, length) = match(Array(arguments[start...])) else {
            let allowed = rules.flatMap(\.names).sorted().joined(separator: ", ")
            throw EngineError("args must start with one of these commands: \(allowed).")
        }
        let readsStructuredInput = rule.jsonOptions?.isEmpty == false || rule.refusedKeys?.isEmpty == false
        if isRemote, rule.localOnly == true || readsStructuredInput {
            let name = arguments[start ..< (start + length)].joined(separator: " ")
            throw EngineError("A client on another device can't run the command \(name).")
        }
        var checked = Array(arguments[..<(start + length)])
        let takesInput = rule.standardInput == true
        var index = start + length
        while index < arguments.count {
            let token = arguments[index]
            index += 1
            guard Self.isOption(token) else {
                if let positionals = rule.positionals, !positionals.contains(token) {
                    throw EngineError("This command doesn't take \(token) here.")
                }
                checked.append(token)
                continue
            }
            var name = token
            var attached: String?
            if token.hasPrefix("--"), let equals = token.firstIndex(of: "=") {
                name = String(token[..<equals])
                attached = String(token[token.index(after: equals)...])
            }
            if attached == nil, rule.flags?.contains(name) == true {
                checked.append(token)
                continue
            }
            guard rule.options?.contains(name) == true || rule.inputFiles?.contains(name) == true else {
                throw EngineError(
                    "\(name) isn't allowed with this command in iMCP. Spell each option in full."
                )
            }
            let value: String
            if let attached {
                value = attached
            } else {
                guard index < arguments.count, !Self.isOption(arguments[index]) else {
                    throw EngineError("\(name) needs a value.")
                }
                value = arguments[index]
                index += 1
            }
            let safe = try checkedValue(value, for: name, rule: rule)
            if attached == nil {
                checked.append(name)
                checked.append(safe)
            } else {
                checked.append("\(name)=\(safe)")
            }
        }
        var input = standardInput
        if let text = standardInput, !text.isEmpty {
            guard takesInput else { throw EngineError("This command doesn't take standard input in iMCP.") }
            input = try refusing(rule.refusedKeys, in: text, from: "Standard input")
        }
        return Checked(arguments: checked, standardInput: input)
    }

    /// The rule whose longest command name starts the arguments, and the number of words in that name.
    private func match(_ arguments: [String]) -> (EngineCommandRule, Int)? {
        var best: (EngineCommandRule, Int)?
        for rule in rules {
            for name in rule.names {
                let words = name.split(separator: " ").map(String.init)
                if !words.isEmpty, arguments.starts(with: words), words.count > (best?.1 ?? 0) {
                    best = (rule, words.count)
                }
            }
        }
        return best
    }

    /// Whether a parser reads the token as an option. A lone `-` and negative numbers are values.
    static func isOption(_ token: String) -> Bool {
        guard token.hasPrefix("-"), token != "-" else { return false }
        return token.range(of: #"^-([0-9]+|[0-9]*\.[0-9]+)$"#, options: .regularExpression) == nil
    }

    private func checkedValue(_ value: String, for option: String, rule: EngineCommandRule) throws -> String {
        if let prefix = rule.refusedPrefixes?[option], value.hasPrefix(prefix) {
            throw EngineError("A value of \(option) can't start with \(prefix) in iMCP.")
        }
        var value = value
        if let keys = rule.itemKeys?[option] {
            value = try Self.checkedItem(.string(value), allowedKeys: keys, from: option).stringValue ?? ""
        }
        if rule.jsonOptions?.contains(option) == true {
            value = try refusing(rule.refusedKeys, in: value, from: option)
        }
        if rule.inputFiles?.contains(option) == true {
            if value == "-", rule.standardInput == true { return value }
            if isRemote {
                throw EngineError("A client on another device can't name a file on this Mac with \(option).")
            }
            return try readablePath(value)
        }
        return value
    }

    /// The resolved path of a regular file inside a read root and outside its hidden files.
    func readablePath(_ value: String) throws -> String {
        let expanded = value.hasPrefix("~/") ? home + value.dropFirst() : value
        let refusal = EngineError(
            "iMCP reads only a regular file that isn't hidden or a link, inside: "
                + (readRoots.isEmpty ? "no folders" : readRoots.joined(separator: ", ")) + "."
        )
        var information = stat()
        guard expanded.hasPrefix("/"), lstat(expanded, &information) == 0,
            information.st_mode & S_IFMT == S_IFREG, let real = Self.resolved(expanded)
        else { throw refusal }
        for root in readRoots {
            guard let base = Self.resolved(root), base != "/", real.hasPrefix(base + "/") else { continue }
            let parts = real.dropFirst(base.count + 1).split(separator: "/")
            if !parts.contains(where: { $0.hasPrefix(".") }) { return real }
        }
        throw refusal
    }

    private static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    /// The text without what a parser may skip before the first character of a value:
    /// any whitespace, including the separators that Python counts as such, and byte order marks.
    private static func trimmedStart(_ text: String) -> String {
        String(
            String.UnicodeScalarView(
                text.unicodeScalars.drop {
                    $0.properties.isWhitespace || (0x1C ... 0x1F).contains($0.value) || $0.value == 0xFEFF
                }
            )
        )
    }

    private static func rewritten(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// Throws if the JSON in `text` has an object with a refused key at any depth,
    /// or isn't a JSON object or array that can be checked.
    /// Returns the JSON to pass on.
    private func refusing(_ keys: [String]?, in text: String, from source: String) throws -> String {
        guard let keys, !keys.isEmpty else { return text }
        guard
            let parsed = try? JSONSerialization.jsonObject(with: Data(Self.trimmedStart(text).utf8)),
            parsed is [String: Any] || parsed is [Any]
        else { throw EngineError("\(source) must be a valid JSON object or array.") }
        var pending: [Any] = [parsed]
        while let value = pending.popLast() {
            if let object = value as? [String: Any] {
                if let key = keys.first(where: { object[$0] != nil }) {
                    throw EngineError("\(source) can't use \"\(key)\" in iMCP, which would read a file.")
                }
                pending += Array(object.values)
            } else if let array = value as? [Any] {
                pending += array
            }
        }
        return try Self.rewritten(parsed)
    }

    /// Checks one value that is plain text or one JSON object whose keys, at every depth,
    /// are all in `allowedKeys`. Everything else is refused. Returns the value to pass on.
    ///
    /// Text is read as JSON when it holds an object or an array, whatever space or mark comes before it,
    /// and text that starts like an object but can't be read is refused.
    static func checkedItem(_ value: Value, allowedKeys: [String], from source: String) throws -> Value {
        let refusal = EngineError(
            "\(source) must be plain text or one JSON object with only these keys: "
                + allowedKeys.joined(separator: ", ") + "."
        )
        let parsed: Any
        let isText: Bool
        switch value {
        case .string(let text):
            let start = trimmedStart(text)
            let json = try? JSONSerialization.jsonObject(with: Data(start.utf8), options: .fragmentsAllowed)
            guard let json, json is [String: Any] || json is [Any] else {
                // A parser reads only what starts like an object, so refuse that when it can't be checked.
                if start.hasPrefix("{") { throw refusal }
                return value
            }
            parsed = json
            isText = true
        case .object:
            parsed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
            isText = false
        default:
            throw refusal
        }
        guard parsed is [String: Any] else { throw refusal }
        var pending: [Any] = [parsed]
        while let next = pending.popLast() {
            if let object = next as? [String: Any] {
                if object.keys.contains(where: { !allowedKeys.contains($0) }) { throw refusal }
                pending += Array(object.values)
            } else if let array = next as? [Any] {
                pending += array
            }
        }
        return isText ? .string(try rewritten(parsed)) : value
    }

    /// Checks an argument that holds one such value or a list of them.
    static func checkedItems(_ value: Value, allowedKeys: [String], from source: String) throws -> Value {
        switch value {
        case .null:
            return value
        case .array(let items):
            return .array(try items.map { try checkedItem($0, allowedKeys: allowedKeys, from: source) })
        default:
            return try checkedItem(value, allowedKeys: allowedKeys, from: source)
        }
    }
}

extension EngineToolGuard {
    /// The arguments to send the engine, after checking them.
    func check(_ values: [String: Value], readRoots: [String], home: String, isRemote: Bool = false) throws
        -> [String: Value]
    {
        var checked = values
        for (name, keys) in itemKeys ?? [:] {
            if let value = values[name] {
                checked[name] = try EngineArgumentCheck.checkedItems(value, allowedKeys: keys, from: name)
            }
        }
        guard let arguments else { return checked }
        let known = Set([arguments, standardInput].compactMap { $0 })
        if let extra = values.keys.sorted().first(where: { !known.contains($0) }) {
            throw EngineError("\(extra) isn't an argument that iMCP passes to this tool.")
        }
        guard let items = values[arguments]?.arrayValue else { throw EngineError("\(arguments) is required.") }
        let words = try items.map { item -> String in
            guard let text = item.stringValue else {
                throw EngineError("Every item of \(arguments) must be a string.")
            }
            return text
        }
        var input: String?
        if let standardInput, let value = values[standardInput] {
            guard let text = value.stringValue else { throw EngineError("\(standardInput) must be a string.") }
            input = text
        }
        let check = EngineArgumentCheck(
            rules: commands ?? [],
            leadingFlags: leadingFlags ?? [],
            readRoots: readRoots,
            home: home,
            isRemote: isRemote
        )
        let result = try check.check(words, standardInput: input)
        checked[arguments] = .array(result.arguments.map { .string($0) })
        if let standardInput, let text = result.standardInput { checked[standardInput] = .string(text) }
        return checked
    }
}

extension EngineRemoteRule {
    /// Throws unless the arguments have only the forms that the rule lists.
    func check(_ values: [String: Value]) throws {
        if let arguments, let other = values.keys.sorted().first(where: { !arguments.contains($0) }) {
            throw EngineError("A client on another device can't send \(other) to \(tool).")
        }
        for (name, keys) in objectArrays ?? [:] {
            guard let value = values[name], !value.isNull else { continue }
            let allowed = Set(keys)
            guard let items = value.arrayValue,
                items.allSatisfy({ item in item.objectValue.map { allowed.isSuperset(of: $0.keys) } ?? false })
            else {
                throw EngineError(
                    "A client on another device must send \(name) as a list of objects with only these keys: "
                        + keys.joined(separator: ", ") + "."
                )
            }
        }
    }
}

extension EngineSpec {
    /// Why a client on another device can't make this call, or `nil` if it can.
    ///
    /// Such a client mustn't make an engine read a file on this Mac by naming it,
    /// because it could have the file attached and read it back. Bytes that it sends are fine.
    /// A tool that runs commands is refused when iMCP has no rules to read the command with,
    /// and every tool is refused when the engine's description has no `remoteTools` list.
    /// - Parameters:
    ///   - arguments: What the client sent.
    ///   - tool: The tool's name as iMCP offers it.
    ///   - schema: The tool's input schema.
    func remoteRefusal(of arguments: [String: Value], tool: String, schema: Value) -> String? {
        do {
            try checkRemote(arguments, tool: tool, schema: schema)
            return nil
        } catch {
            return "\(error) A client on another device can't name files on this Mac. Nothing was changed."
        }
    }

    /// Whether an argument is an object with a `path` key, or a list holding one,
    /// whatever the schema says.
    static func sendsPathObjects(_ arguments: [String: Value]) -> Bool {
        func hasPath(_ value: Value) -> Bool {
            value.objectValue?.keys.contains { $0.lowercased() == "path" } ?? false
        }
        return arguments.values.contains { value in
            hasPath(value) || (value.arrayValue?.contains(where: hasPath) ?? false)
        }
    }

    /// The limits on the arguments of one of the engine's own tools, by the name that iMCP offers.
    func limits(on tool: String) -> EngineToolGuard? {
        if let variant = variants?.flatMap(\.tools).first(where: {
            ($0.publicName ?? EngineHost.publicName($0.name, prefix: prefix)) == tool
        }) {
            return variant.guardRules
        }
        return guards?.first { guarded in
            guarded.tool.map { EngineHost.publicName($0, prefix: prefix) } == tool
        }
    }

    /// Whether the schema has an argument that is a list of objects with a `path` key.
    static func listsPaths(_ schema: Value) -> Bool {
        let properties = schema.objectValue?["properties"]?.objectValue ?? [:]
        return properties.values.contains { property in
            let keys = property.objectValue?["items"]?.objectValue?["properties"]?.objectValue?.keys
            return keys?.contains { $0.lowercased() == "path" } ?? false
        }
    }

    private func checkRemote(_ arguments: [String: Value], tool: String, schema: Value) throws {
        guard let remoteTools else {
            throw EngineError("This engine's description doesn't say what \(tool) may read for another device.")
        }
        for rule in remoteTools where rule.tool == tool {
            try rule.check(arguments)
        }
        let unchecked = EngineError("iMCP can't check what \(tool) would read.")
        // A list of objects that each may name a path, such as attachments, needs a rule for its keys.
        if !remoteTools.contains(where: { $0.tool == tool }),
            Self.listsPaths(schema) || Self.sendsPathObjects(arguments)
        {
            throw unchecked
        }
        let rules: EngineToolGuard?
        if let line = [readOnlyCommandLine, commandLine].compactMap({ $0 }).first(where: { $0.name == tool }) {
            guard let commands = line.commands else { throw unchecked }
            rules = EngineToolGuard(arguments: "args", commands: commands)
        } else {
            rules = limits(on: tool)
        }
        if let rules, rules.arguments != nil {
            _ = try rules.check(arguments, readRoots: [], home: "", isRemote: true)
            return
        }
        let properties = schema.objectValue?["properties"]?.objectValue ?? [:]
        if ["args", "argv", "command"].contains(where: { properties[$0] != nil }) { throw unchecked }
    }
}
