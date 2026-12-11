import Foundation
import MCP

// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec.
// See THIRD-PARTY-NOTICES.md. They are the names of Reminders' list icons (the OFFICIAL_LIST_SYMBOLS table in
// remctl) and the Groceries locale rule (normalize_grocery_locale). The artwork behind the icons is not used.

/// The pure half of the list metadata that ReminderKit adds to the public list tools: the icon catalogue,
/// the option checks that go with it, merging ReminderKit's details into EventKit's rows, and group totals.
/// It makes no ReminderKit call.
enum RemindersLists {
    // MARK: - Icon catalogue

    /// The list icons that Reminders offers, by the name its own picker writes, as listed by RemCTL 2.7.1.
    /// Names only: the artwork belongs to Apple.
    static let iconNames: [String] = [
        "default", "bookmarks1", "bookmarks2", "celebration1", "celebration2", "education1", "education2",
        "education3", "education4", "education5", "finance1", "finance2", "finance3", "fitness", "sport1",
        "sport2", "food", "wine", "health1", "health2", "lifestyle1", "location1", "location2", "location3",
        "vacation", "media1", "media2", "media3", "media4", "media5", "nature1", "nature2", "people1",
        "people2", "people3", "pet1", "pet2", "pet3", "shopping1", "shopping2", "shopping3", "shopping4",
        "sport3", "sport4", "sport5", "sport6", "lifestyle2", "transport1", "transport2", "transport3",
        "transport4", "weather1", "weather2", "weather3", "weather4", "weather5", "concept1", "work1", "work2",
        "work3", "concept2", "symbol1", "concept3", "symbol2", "symbol3", "symbol4", "symbol5", "symbol6",
        "symbol7", "work4", "work5",
    ]

    static let iconNameSet = Set(iconNames)

    /// The family an icon name belongs to: its name without the trailing number, so `education3` is `education`.
    static func iconFamily(_ name: String) -> String {
        String(name.reversed().drop { $0.isNumber }.reversed())
    }

    /// The catalogue as the icon read tool returns it.
    static func catalogue() -> [String: Any] {
        [
            "count": iconNames.count,
            "icons": iconNames.map { ["name": $0, "family": iconFamily($0)] },
            "note":
                "These are the names Reminders' own list picker writes. Pass one as symbol on reminders_lists_create or reminders_lists_update, or as icon on reminders_list_appearance, with Private Reminders features on. Other names, including SF Symbol names, are refused. An emoji badge is separate: pass emoji.",
        ]
    }

    // MARK: - Groceries

    static let defaultGroceryLocale = "en_US"

    /// A Groceries language as Reminders writes it, such as `en_US`, or nil when it isn't one.
    static func normalizedGroceryLocale(_ text: String) -> String? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "-", with: "_")
        let parts = raw.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let language = parts.first, (2 ... 3).contains(language.count),
            language.allSatisfy({ $0.isASCII && $0.isLetter })
        else { return nil }
        if parts.count == 1 { return language.lowercased() }
        let region = parts[1]
        guard (2 ... 8).contains(region.count), region.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        return "\(language.lowercased())_\(region.uppercased())"
    }

    // MARK: - Merging ReminderKit's details into EventKit's rows

    /// The note that a row carries when the details came from EventKit alone.
    static let basicNote =
        "Private Reminders features is off or ReminderKit could not answer, so the icon, group, pin, sharing, and Groceries details are not included."

    /// One list as the tools return it: EventKit's row, plus what ReminderKit knows about the same list.
    ///
    /// A row that ReminderKit couldn't match carries `details: "basic"` and says why.
    static func merge(_ base: [String: Value], details: [String: Any]?, note: String? = nil) -> Value {
        var row = base
        guard let details else {
            row["details"] = "basic"
            row["detailsNote"] = .string(note ?? basicNote)
            return .object(row)
        }
        row["details"] = "full"
        row["listType"] = value(details["listType"])
        if let badge = details["badge"] as? [String: Any] {
            row["symbol"] = value(badge["icon"])
            row["emoji"] = value(badge["emoji"])
        }
        let groupID = details["groupId"] as? String
        row["group"] =
            groupID.map { Value.object(["id": .string($0), "name": value(details["groupName"])]) } ?? .null
        row["isGroceries"] = .bool((details["listType"] as? String) == "groceries")
        row["grocery"] = value(details["grocery"])
        row["pinned"] = value(details["pinned"])
        row["sharing"] = value(details["sharing"])
        if let counts = details["counts"] { row["counts"] = value(counts) }
        return .object(row)
    }

    /// A plain JSON value as an MCP value.
    static func value(_ any: Any?) -> Value {
        guard let any, !(any is NSNull) else { return .null }
        switch any {
        case let string as String:
            return .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite else { return .null }
            let objCType = String(cString: number.objCType)
            if objCType == "f" || objCType == "d" {
                return .double(doubleValue)
            }
            return .int(number.intValue)
        case let array as [Any]:
            return .array(array.map { value($0) })
        case let dict as [String: Any]:
            var out: [String: Value] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = value(v)
            }
            return .object(out)
        default:
            return .null
        }
    }

    /// ReminderKit's details by list identifier, lowercased, from a `lists.info` reply.
    static func detailsByID(_ reply: [String: Any]) -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for row in (reply["lists"] as? [[String: Any]]) ?? [] {
            if let id = row["id"] as? String { out[id.lowercased()] = row }
        }
        return out
    }

    // MARK: - Group totals

    /// The reply with a total of its children's counts on each group that has them.
    ///
    /// The totals are made here, after the lists that aren't shared were left out,
    /// so a total never counts reminders in a list the person chose not to share.
    static func addingGroupTotals(_ result: [String: Any]) -> [String: Any] {
        func total(_ group: [String: Any]) -> [String: Any] {
            var group = group
            guard let members = group["lists"] as? [[String: Any]] else { return group }
            group["listCount"] = members.count
            let counted = members.compactMap { $0["counts"] as? [String: Any] }
            if !members.isEmpty, counted.count == members.count {
                func sum(_ key: String) -> Int { counted.reduce(0) { $0 + (($1[key] as? Int) ?? 0) } }
                group["counts"] = ["active": sum("active"), "completed": sum("completed"), "total": sum("total")]
            }
            return group
        }
        var out = result
        if let groups = out["groups"] as? [[String: Any]] { out["groups"] = groups.map(total) }
        if let group = out["group"] as? [String: Any] { out["group"] = total(group) }
        return out
    }
}
