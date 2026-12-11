import Foundation
import MCP

/// The Mac's tool list in a form Siri can read in one turn: every tool's name grouped by area,
/// or one area's tools with a description and the arguments for each.
enum MacToolCatalog {
    /// The whole list as counts. Siri reads every name out when it has them and runs out of time,
    /// so it gets the total, each area's count, and a few names to mention.
    private struct Catalog: Encodable {
        let count: Int
        let areas: [String: Int]
        let examples: [String]
    }

    /// An area's tools by name. Siri reads a long area out tool by tool and runs out of time,
    /// so a whole area lists names only.
    private struct Area: Encodable {
        let area: String
        let count: Int
        let tools: [String]
    }

    /// A few tools with what Run Tool needs to call them.
    private struct Details: Encodable {
        let area: String
        let count: Int
        let tools: [Detail]
    }

    private struct Detail: Encodable {
        let name: String
        let description: String
        let arguments: [String: String]
    }

    private struct Nothing: Encodable {
        let count = 0
        let areas: [String]
        let note: String
    }

    /// The most tools a request can match and still get each one's description and arguments.
    static let detailLimit = 5

    /// The area a tool belongs to, which its name starts with: `safari_tabs_list` is in `safari`.
    static func area(of tool: String) -> String {
        tool.prefix(while: { $0 != "_" }).lowercased()
    }

    /// Whether a tool name that the server doesn't have asks for the tool list itself, such as
    /// `list_my_mac_s_tools` or `mac_tools`.
    static func isCatalogRequest(_ name: String) -> Bool {
        let words = Set(name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        guard words.contains("tools") || words.contains("tool") else { return false }
        return !words.isDisjoint(with: ["list", "mac", "my", "available", "all", "get", "show"])
    }

    static func json(_ tools: [MCP.Tool], area filter: String) -> String {
        let wanted = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value: Encodable
        if wanted.isEmpty {
            var groups: [String: Int] = [:]
            for tool in tools { groups[area(of: tool.name), default: 0] += 1 }
            let preferred = ["safari_tabs_list", "notes_fetch", "mail_messages_search", "events_fetch"]
            let names = Set(tools.map(\.name))
            let examples =
                preferred.filter(names.contains) + tools.map(\.name).sorted().filter { !preferred.contains($0) }
            value = Catalog(count: tools.count, areas: groups, examples: Array(examples.prefix(3)))
        } else {
            // An area names its tools, and so does the start of a tool's name, such as `events_fetch`.
            let matched = tools.filter { area(of: $0.name) == wanted || $0.name.lowercased().hasPrefix(wanted) }
            if matched.isEmpty {
                value = Nothing(
                    areas: Set(tools.map { area(of: $0.name) }).sorted(),
                    note: "No tool is in \"\(filter)\"."
                )
            } else if matched.count <= detailLimit {
                value = Details(area: wanted, count: matched.count, tools: matched.map(detail))
            } else {
                value = Area(area: wanted, count: matched.count, tools: matched.map(\.name).sorted())
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(value)) ?? Data("{}".utf8), as: UTF8.self)
    }

    private static func detail(_ tool: MCP.Tool) -> Detail {
        Detail(
            name: tool.name,
            description: summary(tool.description ?? ""),
            arguments: arguments(of: tool.inputSchema)
        )
    }

    /// The first sentence of a tool's description, cut short so one area's list stays readable.
    private static func summary(_ description: String) -> String {
        let sentence = description.split(separator: ".", maxSplits: 1).first.map(String.init) ?? description
        return sentence.count > 200 ? sentence.prefix(197) + "…" : sentence
    }

    /// Each argument of a tool with its type, and `optional` for one that may be left out.
    private static func arguments(of schema: Value) -> [String: String] {
        guard let root = schema.objectValue, let properties = root["properties"]?.objectValue else {
            return [:]
        }
        let required = Set(root["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        var arguments: [String: String] = [:]
        for (name, property) in properties {
            guard let fields = property.objectValue else { continue }
            let type =
                property.stringValue
                ?? fields["type"]?.stringValue
                ?? fields["type"]?.arrayValue?.compactMap(\.stringValue).joined(separator: "|")
                ?? "any"
            arguments[name] = required.contains(name) ? type : "\(type), optional"
        }
        return arguments
    }
}

/// The arguments of a Run Tool call, as the confirmation shows them.
enum MacToolArguments {
    static func summary(_ arguments: [String: Value]) -> String {
        if arguments.isEmpty { return "no arguments" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = (try? encoder.encode(arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return text.count > 300 ? text.prefix(297) + "…" : text
    }
}

/// Which Contacts search field a spoken query belongs in.
enum ContactQuery {
    static func field(for query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@") { return "email" }
        let digits = trimmed.filter(\.isNumber).count
        let phoneCharacters = CharacterSet(charactersIn: "0123456789+-(). ")
        if digits >= 3, trimmed.unicodeScalars.allSatisfy(phoneCharacters.contains) { return "phone" }
        return "name"
    }
}

/// Merges Mail search pages into one list: each message once, newest first.
enum MacMailResults {
    static func merged(_ pages: [Value]) -> String {
        var seen: Set<String> = []
        var messages: [Value] = []
        for page in pages {
            for message in page.objectValue?["itemListElement"]?.arrayValue ?? [] {
                guard let id = message.objectValue?["@id"]?.stringValue, seen.insert(id).inserted else { continue }
                messages.append(message)
            }
        }
        // Mail writes dateReceived as ISO 8601 in UTC, so the strings sort as dates.
        messages.sort {
            ($0.objectValue?["dateReceived"]?.stringValue ?? "") > ($1.objectValue?["dateReceived"]?.stringValue ?? "")
        }
        var list: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "itemListElement": .array(messages),
        ]
        if let index = pages.first?.objectValue?["localIndex"] { list["localIndex"] = index }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(Value.object(list))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
