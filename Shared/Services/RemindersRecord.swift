import Foundation

// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec:
// where a reminder is shown (its display date) and the order of the flagged and urgent views.
// See THIRD-PARTY-NOTICES.md.

/// The pure parts of the complete reminder record: what ReminderKit adds to an EventKit reminder,
/// where a view places a reminder, and the order and totals of the new views. It touches no store.
enum RemindersRecord {
    struct Section: Equatable {
        var id: String?
        var name: String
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
    }

    static let privateOffNote =
        "Tags, links, flag, urgent state, section, and subtasks are left out because Private Reminders features are off in iMCP+ Settings."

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
