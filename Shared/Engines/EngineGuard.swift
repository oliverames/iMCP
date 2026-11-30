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

    /// The arguments to run, with each input file replaced by the path that was checked.
    func check(_ arguments: [String], standardInput: String? = nil) throws -> [String] {
        if arguments.contains(where: { $0.contains("\0") }) {
            throw EngineError("Arguments can't contain a null character.")
        }
        var start = 0
        while start < arguments.count, leadingFlags.contains(arguments[start]) { start += 1 }
        guard let (rule, length) = match(Array(arguments[start...])) else {
            let allowed = rules.flatMap(\.names).sorted().joined(separator: ", ")
            throw EngineError("args must start with one of these commands: \(allowed).")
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
        if let standardInput, !standardInput.isEmpty {
            guard takesInput else { throw EngineError("This command doesn't take standard input in iMCP.") }
            try refuse(rule.refusedKeys, in: standardInput, from: "Standard input")
        }
        return checked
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
        if let keys = rule.itemKeys?[option] {
            try Self.checkObject(.string(value), allowedKeys: keys, from: option)
        }
        if rule.jsonOptions?.contains(option) == true {
            try refuse(rule.refusedKeys, in: value, from: option)
        }
        if rule.inputFiles?.contains(option) == true {
            if value == "-", rule.standardInput == true { return value }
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

    /// Throws if JSON in `text` has an object with a refused key, or isn't JSON that can be checked.
    private func refuse(_ keys: [String]?, in text: String, from source: String) throws {
        guard let keys, !keys.isEmpty else { return }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
        else { throw EngineError("\(source) must be valid JSON.") }
        var pending: [Any] = [parsed]
        while let value = pending.popLast() {
            if let object = value as? [String: Any] {
                if let key = keys.first(where: { object[$0] != nil }) {
                    throw EngineError("\(source) can't use \"\(key)\" in iMCP, which would read a file.")
                }
                pending += object.values
            } else if let array = value as? [Any] {
                pending += array
            }
        }
    }

    /// Throws if a value is a JSON object, or text that holds one, with a key outside `allowedKeys`.
    /// Text that doesn't start with `{` is plain text.
    static func checkObject(_ value: Value, allowedKeys: [String], from source: String) throws {
        let keys: [String]
        switch value {
        case .object(let object):
            keys = Array(object.keys)
        case .string(let text):
            // The parsers that read these skip any whitespace before looking for the brace.
            let trimmed = text.unicodeScalars.drop {
                $0.properties.isWhitespace || (0x1C ... 0x1F).contains($0.value)
            }
            guard trimmed.first == "{" else { return }
            guard
                let object = try? JSONSerialization.jsonObject(with: Data(String(trimmed).utf8))
                    as? [String: Any]
            else { throw EngineError("\(source) must be plain text or a valid JSON object.") }
            keys = Array(object.keys)
        case .array(let items):
            for item in items { try checkObject(item, allowedKeys: allowedKeys, from: source) }
            return
        default:
            return
        }
        if let key = keys.sorted().first(where: { !allowedKeys.contains($0) }) {
            throw EngineError(
                "\(source) can't use \"\(key)\" in iMCP. Allowed: \(allowedKeys.joined(separator: ", "))."
            )
        }
    }
}

extension EngineToolGuard {
    /// The arguments to send the engine, after checking them.
    func check(_ values: [String: Value], readRoots: [String], home: String) throws -> [String: Value] {
        var checked = values
        for (name, keys) in itemKeys ?? [:] {
            if let value = values[name] {
                try EngineArgumentCheck.checkObject(value, allowedKeys: keys, from: name)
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
            home: home
        )
        checked[arguments] = .array(try check.check(words, standardInput: input).map { .string($0) })
        return checked
    }
}
