import Foundation

// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec:
// where a reminder is shown (its display date) and the order of the flagged and urgent views.
// The early-reminder spec parser and unit names are ported from RemCTL (remctl:8108-8155, commit 7361bbec).
// See THIRD-PARTY-NOTICES.md.

/// The pure parts of the complete reminder record: what ReminderKit adds to an EventKit reminder,
/// where a view places a reminder, and the order and totals of the new views. It touches no store.
enum RemindersRecord {
    private static let earlyDurationRegex = try! NSRegularExpression(pattern: "^(\\d+)\\s*([a-z]+)$")

    struct Section: Equatable {
        var id: String?
        var name: String
    }

    struct Person: Equatable {
        var id: String
        var name: String
        var address: String?
    }

    struct Assignment: Equatable {
        var assignee: Person
        var originator: Person
        var status: Int?
    }

    /// A reminder offset from its due time: `count` is signed, with negative meaning before the due time.
    struct Early: Equatable {
        var unitCode: Int
        var count: Int

        var unitName: String { RemindersRecord.earlyUnitName(unitCode: unitCode, count: count) }
        var label: String { RemindersRecord.earlyLabel(unitCode: unitCode, count: count) }
        var direction: String { count < 0 ? "before" : count > 0 ? "after" : "at" }
        var value: Int { abs(count) }
    }

    struct Messaging: Equatable {
        var phones: [String]
        var emails: [String]
    }

    struct Attachment: Equatable {
        var filename: String
        var type: String
        var width: Int?
        var height: Int?
    }

    /// What ReminderKit knows about a reminder that EventKit doesn't.
    struct Details: Equatable {
        var tags: [String] = []
        var links: [String] = []
        var flagged = false
        var urgent = false
        var parentId: String?
        var section: Section?
        /// Present only when the subtasks were asked for.
        var subtaskIds: [String]?
        /// Present only when the assignment was asked for and both people were found.
        var assignment: Assignment?
        /// Present only when the early reminders were asked for.
        var earlyReminders: [Early]?
        /// Present only when the messaging contact was asked for and is not empty.
        var messagingContact: Messaging?
        /// Present only when the attachments were asked for.
        var attachments: [Attachment]?
    }

    static let privateOffNote =
        "Tags, links, flag, urgent state, section, subtasks, assignment, early reminder, messaging contact, and attachments are left out because Private Reminders features are off in iMCP+ Settings."

    static func details(from row: [String: Any]) -> Details? {
        guard (row["found"] as? Bool) ?? true else { return nil }
        var details = Details()
        details.tags = (row["tags"] as? [String]) ?? []
        details.links = (row["links"] as? [String]) ?? []
        details.flagged = (row["flagged"] as? Bool) ?? false
        details.urgent = (row["urgent"] as? Bool) ?? false
        details.parentId = row["parentId"] as? String
        if let section = row["section"] as? [String: Any], let name = section["name"] as? String {
            details.section = Section(id: section["id"] as? String, name: name)
        }
        details.subtaskIds = row["subtaskIds"] as? [String]
        func person(_ raw: Any?) -> Person? {
            guard let dict = raw as? [String: Any],
                let id = dict["id"] as? String,
                let name = dict["name"] as? String
            else { return nil }
            return Person(id: id, name: name, address: dict["address"] as? String)
        }
        if let assignment = row["assignment"] as? [String: Any],
            let assignee = person(assignment["assignee"]),
            let originator = person(assignment["originator"])
        {
            details.assignment = Assignment(
                assignee: assignee,
                originator: originator,
                status: assignment["status"] as? Int
            )
        }
        if let entries = row["early"] as? [Any] {
            details.earlyReminders = entries.compactMap { raw in
                guard let entry = raw as? [String: Any],
                    let unitCode = entry["unitCode"] as? Int,
                    let count = entry["count"] as? Int
                else { return nil }
                return Early(unitCode: unitCode, count: count)
            }
        }
        if let messaging = row["messaging"] as? [String: Any] {
            let phones = messaging["phones"] as? [String] ?? []
            let emails = messaging["emails"] as? [String] ?? []
            if !phones.isEmpty || !emails.isEmpty {
                details.messagingContact = Messaging(phones: phones, emails: emails)
            }
        }
        if let entries = row["attachments"] as? [Any] {
            details.attachments = entries.compactMap { raw in
                guard let entry = raw as? [String: Any],
                    let filename = entry["filename"] as? String
                else { return nil }
                return Attachment(
                    filename: filename,
                    type: (entry["type"] as? String) ?? "file",
                    width: entry["width"] as? Int,
                    height: entry["height"] as? Int
                )
            }
        }
        return details
    }

    /// The details in a `reminders.records` reply, by lowercased reminder identifier.
    static func detailsByID(_ reply: [String: Any]) -> [String: Details] {
        var out: [String: Details] = [:]
        for row in (reply["records"] as? [[String: Any]]) ?? [] {
            guard let id = row["id"] as? String, let details = details(from: row) else { continue }
            out[id.lowercased()] = details
        }
        return out
    }

    // MARK: - Early reminders

    /// What an early-reminder spec asks for: no early reminder, or one offset from the due time.
    /// In `set`, `count` is negative, meaning before the due time.
    enum EarlySpec: Equatable {
        case clear
        case set(unitCode: Int, count: Int)
    }

    /// Parses an early-reminder spec such as "15m" or "2 hrs before", ported from RemCTL
    /// (`remctl:8108-8155`, commit 7361bbec). A bare amount with no unit is not a spec.
    static func parseEarly(_ raw: String) -> EarlySpec? {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let clears: Set<String> = ["clear", "none", "off", "never", "0", "0m", "0min"]
        if clears.contains(lowered) {
            return .clear
        }
        var text = lowered
        if text.hasSuffix(" before") {
            text = String(text.dropLast(" before".count))
        }
        let units: [String: Int] = [
            "m": 0, "min": 0, "mins": 0, "minute": 0, "minutes": 0,
            "h": 1, "hr": 1, "hrs": 1, "hour": 1, "hours": 1,
            "d": 2, "day": 2, "days": 2,
            "w": 3, "wk": 3, "wks": 3, "week": 3, "weeks": 3,
            "mo": 4, "mon": 4, "month": 4, "months": 4,
        ]
        guard
            let match = earlyDurationRegex.firstMatch(
                in: text,
                range: NSRange(text.startIndex ..< text.endIndex, in: text)
            ),
            let amountRange = Range(match.range(at: 1), in: text),
            let unitRange = Range(match.range(at: 2), in: text),
            let amount = Int(text[amountRange]),
            amount > 0,
            let unitCode = units[String(text[unitRange])]
        else { return nil }
        return .set(unitCode: unitCode, count: -amount)
    }

    /// The name of an early-reminder unit, singular when the count is one in either direction.
    /// Ported from RemCTL (`remctl:8108-8155`, commit 7361bbec).
    static func earlyUnitName(unitCode: Int, count: Int) -> String {
        let singular = abs(count) == 1
        switch unitCode {
        case 0: return singular ? "minute" : "minutes"
        case 1: return singular ? "hour" : "hours"
        case 2: return singular ? "day" : "days"
        case 3: return singular ? "week" : "weeks"
        case 4: return singular ? "month" : "months"
        default: return singular ? "unit" : "units"
        }
    }

    /// An early reminder in words: how much before or after the due time, or at the due time itself.
    /// Ported from RemCTL (`remctl:8108-8155`, commit 7361bbec).
    static func earlyLabel(unitCode: Int, count: Int) -> String {
        if count < 0 {
            return "\(abs(count)) \(earlyUnitName(unitCode: unitCode, count: count)) before"
        }
        if count > 0 {
            return "\(count) \(earlyUnitName(unitCode: unitCode, count: count)) after"
        }
        return "at the due time"
    }

    // MARK: - Where a reminder is shown

    /// Where Reminders shows a timed reminder when that isn't its due time: at its earliest absolute alarm,
    /// as long as no absolute alarm sits at the due time. All-day reminders and ones without
    /// an absolute alarm are shown at their due date, so this is `nil` for them.
    static func displayComponents(
        due: DateComponents?,
        absoluteAlarms: [Date],
        calendar: Calendar
    ) -> DateComponents? {
        guard let due, due.hour != nil, !absoluteAlarms.isEmpty,
            let dueDate = RemindersQuery.Views.dueDate(of: due, calendar: calendar)
        else { return nil }
        if absoluteAlarms.contains(where: { abs($0.timeIntervalSince(dueDate)) < 1 }) { return nil }
        guard let first = absoluteAlarms.min() else { return nil }
        var effective = calendar
        if let stored = due.calendar {
            effective = stored
        } else if let timeZone = due.timeZone {
            effective.timeZone = timeZone
        }
        var shown = effective.dateComponents([.year, .month, .day, .hour, .minute], from: first)
        shown.calendar = effective
        shown.timeZone = effective.timeZone
        return shown
    }

    /// The components a view places the reminder at: its display date when it has one, else its due date.
    static func shown(
        due: DateComponents?,
        absoluteAlarms: [Date],
        calendar: Calendar
    ) -> DateComponents? {
        displayComponents(due: due, absoluteAlarms: absoluteAlarms, calendar: calendar) ?? due
    }

    /// The order of today, upcoming, and overdue: by where each is shown, then by identifier.
    static func viewOrder(
        _ lhs: (shown: DateComponents?, id: String),
        _ rhs: (shown: DateComponents?, id: String),
        calendar: Calendar
    ) -> Bool {
        let left = lhs.shown.flatMap { RemindersQuery.Views.dueDate(of: $0, calendar: calendar) } ?? .distantFuture
        let right = rhs.shown.flatMap { RemindersQuery.Views.dueDate(of: $0, calendar: calendar) } ?? .distantFuture
        return (left, lhs.id) < (right, rhs.id)
    }

    /// The order of flagged and urgent: by due date with the undated last, then by identifier.
    static func flaggedOrder(
        _ lhs: (due: DateComponents?, id: String),
        _ rhs: (due: DateComponents?, id: String),
        calendar: Calendar
    ) -> Bool {
        viewOrder((lhs.due, lhs.id), (rhs.due, rhs.id), calendar: calendar)
    }

    /// Orders smart-list items by their persisted `REMManualOrdering` first, falling back to
    /// `viewOrder` for any items without a persisted manual position.
    static func smartListOrder<T>(
        _ items: [T],
        manualOrder: [String],
        id: (T) -> String,
        due: (T) -> DateComponents?,
        calendar: Calendar
    ) -> [T] {
        var rank: [String: Int] = [:]
        rank.reserveCapacity(manualOrder.count)
        for (index, raw) in manualOrder.enumerated() {
            let key = raw.lowercased()
            if rank[key] == nil { rank[key] = index }
        }
        return items.sorted { lhs, rhs in
            let leftRank = rank[id(lhs).lowercased()]
            let rightRank = rank[id(rhs).lowercased()]
            switch (leftRank, rightRank) {
            case let (l?, r?):
                if l != r { return l < r }
                return viewOrder((due(lhs), id(lhs)), (due(rhs), id(rhs)), calendar: calendar)
            case (.some, nil):
                return true
            case (nil, .some):
                return false
            case (nil, nil):
                return viewOrder((due(lhs), id(lhs)), (due(rhs), id(rhs)), calendar: calendar)
            }
        }
    }

    // MARK: - Tags and links

    /// The tags in use across the lists in a `tags.all` reply, with how many reminders carry each and in how many lists.
    /// Tags that differ only in case count as one, under the spelling met first.
    static func accountTags(_ reply: [String: Any]) -> [String: Any] {
        var order: [String] = []
        var spelling: [String: String] = [:]
        var reminders: [String: Int] = [:]
        var lists: [String: Int] = [:]
        for list in (reply["lists"] as? [[String: Any]]) ?? [] {
            for row in (list["tags"] as? [[String: Any]]) ?? [] {
                guard let tag = row["tag"] as? String else { continue }
                let key = tag.lowercased()
                if spelling[key] == nil {
                    spelling[key] = tag
                    order.append(key)
                }
                reminders[key, default: 0] += (row["reminders"] as? Int) ?? 0
                lists[key, default: 0] += 1
            }
        }
        let rows: [[String: Any]] = order.sorted {
            (spelling[$0] ?? $0).localizedCaseInsensitiveCompare(spelling[$1] ?? $1) == .orderedAscending
        }.map {
            ["tag": spelling[$0] ?? $0, "reminders": reminders[$0] ?? 0, "lists": lists[$0] ?? 0]
        }
        return ["scope": "account", "tags": rows, "count": rows.count]
    }

    /// The reminders in a `reminders.links` reply that have a link matching the query, by lowercased identifier.
    static func linkMatches(query: String, reply: [String: Any]) -> Set<String> {
        var found = Set<String>()
        let index = (reply["links"] as? [String: [String]]) ?? [:]
        for (id, urls) in index where RemindersQuery.matches(query: query, fields: urls) {
            found.insert(id.lowercased())
        }
        return found
    }
}
