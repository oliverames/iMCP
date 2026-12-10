import Foundation

// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec:
// the smart-list filter shapes and checks in remctl_smart_lists.py (summarize_smart_list_filter plus the
// normalize/build checks) and the evaluator in remctl_workspace.py (matches_smart).
// See THIRD-PARTY-NOTICES.md.

/// Validation and evaluation of Reminders custom smart-list filters, as pure logic over `Record`.
///
/// The stored format Reminders.app writes (and `RemindersPrivate.tagFilter` builds) is a flat object whose
/// keys are condition families, combined by an optional top-level `operation` (`"and"` by default, `"or"`
/// for any): `flagged`, `priorities`, `hashtags`, `date`, `time`, `lists`, and `location`. `validate` is the
/// creation gate, mirroring RemCTL's strict summary and its builders: unknown top-level conditions and wrong
/// value types are refused with `invalid_filter`. Inside a family RemCTL reads by key, so unrelated extra
/// keys are tolerated there exactly as its summarizer tolerates them. `evaluate` mirrors RemCTL's workspace
/// evaluator over a record: a family it cannot decode refuses the whole filter (`false`) rather than widening
/// it, and date and time families read the shown (display) date before the due date.
///
/// Four families are iMCP extensions with no Reminders.app counterpart, reading fields RemCTL's evaluator
/// never tests: `completed`, `urgent`, `sections`, `parent`, `subtasks`, and `text`. They are accepted here
/// for previews over `Record`; Reminders.app does not write them.

enum RemindersSmartFilter {
    /// One reminder as the filter sees it. Fields mirror what smart-list filters can test.
    struct Record: Equatable {
        var id: String
        var title: String
        var notes: String?
        var completed: Bool
        var flagged: Bool
        var urgent: Bool
        var priority: Int  // EventKit raw: 0 none, 1...4 high, 5 medium, 6...9 low
        var tags: [String]
        var links: [String]
        var listID: String?
        var sectionID: String?
        var parentID: String?
        var hasSubtasks: Bool
        var due: DateComponents?  // nil = no due date; hour nil = all-day
        var start: DateComponents?
        var url: String?
        var isAllDay: Bool  // due != nil && due.hour == nil

        // Added beyond the sketch, each for a check RemCTL's evaluator makes. All defaulted, so callers
        // that build a record from EventKit and ReminderKit fields alone keep working.
        /// The list's CloudKit identifier: RemCTL's lists check matches on it as well as on `listID`.
        var listUUID: String?
        /// The list's title: RemCTL's lists check also matches on it, and stored filters may name a list.
        var listName: String?
        /// Where the reminder is shown (its earliest absolute alarm), which the date and time checks read
        /// before the due date. Nil falls back to `due`, as RemCTL falls back from displayDate to dueDate.
        var display: DateComponents?
        /// The reminder's alarms: the specific-location check reads each alarm's place and proximity.
        var alarms: [LocationAlarm] = []
    }

    /// A location alarm as the specific-location check sees it.
    struct LocationAlarm: Equatable {
        var latitude: Double?
        var longitude: Double?
        var proximity: String?  // "arriving"/"leaving" as stored; "enter"/"leave" spellings also read
    }

    // MARK: - Validation

    /// Throws `RemindersInputError` (code "invalid_filter") naming the first problem found.
    ///
    /// An empty filter is refused here even though RemCTL summarizes `{}` as "all reminders": creating a
    /// smart list needs at least one condition, as RemCTL's builder and encoder both require.
    static func validate(_ filter: [String: Any]) throws {
        guard !filter.isEmpty else {
            throw fail(
                "The filter is empty. Pass at least one condition, such as flagged, priorities, hashtags, date, time, lists, or location."
            )
        }
        if let operation = filter["operation"] {
            guard let text = operation as? String, ["all", "any", "and", "or"].contains(text) else {
                throw fail(
                    "The filter operation must be \"all\", \"any\", \"and\", or \"or\"; got \(describe(operation))."
                )
            }
        }
        let conditions = filter.keys.filter { $0 != "operation" }.sorted()
        guard !conditions.isEmpty else {
            throw fail("The filter has an operation but no conditions. Pass at least one condition besides operation.")
        }
        for key in conditions {
            let value = filter[key]
            switch key {
            case "flagged":
                guard let flagged = boolValue(value) else {
                    throw fail("The flagged filter must be true; got \(describe(value)).")
                }
                guard flagged else {
                    throw fail("The flagged filter must be true. This format only carries \"is flagged\" filters.")
                }
            case "priorities":
                try validatePriorities(value)
            case "hashtags":
                try validateHashtags(value)
            case "date":
                try validateDate(value)
            case "time":
                try validateTime(value)
            case "lists":
                try validateIDList(name: "lists", value: value)
            case "location":
                try validateLocation(value)
            case "completed":
                guard boolValue(value) != nil else {
                    throw fail("The completed filter must be true or false; got \(describe(value)).")
                }
            case "urgent":
                guard boolValue(value) != nil else {
                    throw fail("The urgent filter must be true or false; got \(describe(value)).")
                }
            case "sections":
                try validateIDList(name: "sections", value: value)
            case "parent":
                try validateParent(value)
            case "subtasks":
                try validateAnyNone(name: "subtasks", value: value)
            case "text":
                try validateText(value)
            default:
                throw fail(
                    "Unknown filter condition \"\(key)\". Supported conditions are flagged, priorities, hashtags, date, time, lists, location, completed, urgent, sections, parent, subtasks, and text."
                )
            }
        }
    }

    private static func validatePriorities(_ value: Any?) throws {
        guard let priorities = stringList(value), !priorities.isEmpty else {
            throw fail("The priorities filter must be a non-empty list of priority names; got \(describe(value)).")
        }
        for priority in priorities {
            guard supportedPriorities.contains(priority.trimmingCharacters(in: .whitespaces).lowercased()) else {
                throw fail(
                    "Unsupported priority \"\(priority)\" in the priorities filter. Use high, medium, low, or none."
                )
            }
        }
    }

    private static func validateHashtags(_ value: Any?) throws {
        guard let dict = dictionary(value) else {
            throw fail("The hashtags filter must be an object; got \(describe(value)).")
        }
        if isMarker(dict, "any") || isMarker(dict, "untagged") { return }
        if dict["any"] != nil {
            throw fail("The hashtags any filter must be exactly {\"any\": \"\"}.")
        }
        if dict["untagged"] != nil {
            throw fail("The hashtags untagged filter must be exactly {\"untagged\": \"\"}.")
        }
        guard let innerRaw = dict["hashtags"] else {
            throw fail(
                "The hashtags filter must be {\"any\": \"\"}, {\"untagged\": \"\"}, or {\"hashtags\": {\"operation\": \"and\" or \"or\", \"include\": [...], \"exclude\": [...]}}."
            )
        }
        if stringList(innerRaw) != nil || innerRaw is [Any] || innerRaw is NSArray {
            throw fail(
                "The hashtags filter's selected-tags list is the legacy shape Reminders no longer writes. Use {\"hashtags\": {\"operation\": ..., \"include\": [...], \"exclude\": [...]}}."
            )
        }
        guard let inner = dictionary(innerRaw) else {
            throw fail(
                "The hashtags selected-tags filter must be an object with operation, include, and exclude; got \(describe(innerRaw))."
            )
        }
        guard let operation = inner["operation"] as? String, ["and", "or"].contains(operation) else {
            throw fail("The hashtags operation must be \"and\" or \"or\"; got \(describe(inner["operation"])).")
        }
        for key in ["include", "exclude"] {
            if let list = inner[key], stringList(list) == nil {
                throw fail("The hashtags \(key) list must be a list of tag strings; got \(describe(list)).")
            }
        }
    }

    private static func validateDate(_ value: Any?) throws {
        guard let dict = dictionary(value) else {
            throw fail("The date filter must be an object; got \(describe(value)).")
        }
        if isMarker(dict, "any") || isMarker(dict, "noDate") { return }
        if dict["any"] != nil {
            throw fail("The date any filter must be exactly {\"any\": \"\"}.")
        }
        if dict["noDate"] != nil {
            throw fail("The date noDate filter must be exactly {\"noDate\": \"\"}.")
        }
        // RemCTL reads "today" by presence, before any other date key, and tolerates neighbours.
        if let today = dict["today"] {
            guard boolValue(today) != nil else {
                throw fail("The date today filter must be true or false; got \(describe(today)).")
            }
            return
        }
        if dict.count == 1 {
            for key in ["onDate", "beforeDate", "afterDate"] {
                if let raw = dict[key] {
                    guard let text = raw as? String, parseDay(text) != nil else {
                        throw fail(
                            "The date \(key) filter must be a date string such as \"15-05-2026\" or \"2026-05-15\"; got \(describe(raw))."
                        )
                    }
                    return
                }
            }
            if let raw = dict["dateRange"] {
                guard let range = stringList(raw), range.count == 2, range.allSatisfy({ parseDay($0) != nil }) else {
                    throw fail("The date dateRange filter must be a list of two date strings; got \(describe(raw)).")
                }
                return
            }
        }
        if let raw = dict["relativeRange"] {
            try validateRelativeRange(raw)
            return
        }
        throw fail(
            "Unsupported date filter \(describe(value)). Use any, noDate, today, onDate, beforeDate, afterDate, dateRange, or relativeRange."
        )
    }

    private static func validateRelativeRange(_ raw: Any) throws {
        guard let dict = dictionary(raw) else {
            throw fail(
                "The relativeRange filter must be an object with direction, magnitude, and units; got \(describe(raw))."
            )
        }
        for key in ["direction", "magnitude", "units"] where dict[key] == nil {
            throw fail("The relativeRange filter is missing \"\(key)\". It needs a direction, a magnitude, and units.")
        }
        guard let direction = dict["direction"] as? String, relativeDirection(direction) != nil else {
            throw fail("The relative date direction must be inNext or inPast; got \(describe(dict["direction"])).")
        }
        guard let magnitude = integerValue(dict["magnitude"]), (1 ... 10_000).contains(magnitude) else {
            throw fail(
                "The relative date magnitude must be a positive integer up to 10000; got \(describe(dict["magnitude"]))."
            )
        }
        guard let units = dict["units"] as? String, relativeUnit(units) != nil else {
            throw fail(
                "The relative date unit must be minute, hour, day, week, month, or year; got \(describe(dict["units"]))."
            )
        }
        if let pastDue = dict["includePastDue"], boolValue(pastDue) == nil {
            throw fail("The relative date includePastDue filter must be true or false; got \(describe(pastDue)).")
        }
    }

    private static func validateTime(_ value: Any?) throws {
        guard let dict = dictionary(value), dict.count == 1, let (key, marker) = dict.first,
            ["morning", "afternoon", "evening", "night", "noTime"].contains(key), (marker as? String) == ""
        else {
            throw fail(
                "The time filter must be exactly one of {\"morning\": \"\"}, {\"afternoon\": \"\"}, {\"evening\": \"\"}, {\"night\": \"\"}, or {\"noTime\": \"\"}; got \(describe(value))."
            )
        }
    }

    private static func validateIDList(name: String, value: Any?) throws {
        guard let dict = dictionary(value) else {
            throw fail("The \(name) filter must be an object with include and exclude lists; got \(describe(value)).")
        }
        for key in ["include", "exclude"] {
            if let list = dict[key], stringList(list) == nil {
                throw fail("The \(name) \(key) list must be a list of strings; got \(describe(list)).")
            }
        }
        if let operation = dict["operation"] {
            guard let text = operation as? String, ["and", "or"].contains(text) else {
                throw fail("The \(name) operation must be \"and\" or \"or\"; got \(describe(operation)).")
            }
        }
    }

    private static func validateLocation(_ value: Any?) throws {
        guard let dict = dictionary(value) else {
            throw fail("The location filter must be an object; got \(describe(value)).")
        }
        let hasVehicle = dict["vehicle"] != nil
        let hasLocation = dict["location"] != nil
        if hasVehicle && hasLocation {
            throw fail("Pass either a vehicle location filter or a specific location, not both.")
        }
        if hasVehicle {
            guard let vehicle = dict["vehicle"] as? String, ["connected", "disconnected"].contains(vehicle) else {
                throw fail(
                    "The vehicle filter must be \"connected\" or \"disconnected\"; got \(describe(dict["vehicle"]))."
                )
            }
            return
        }
        guard hasLocation, let location = dictionary(dict["location"]) else {
            throw fail(
                "The location filter must be {\"vehicle\": \"connected\" or \"disconnected\"} or a specific location object."
            )
        }
        guard location["title"] is String else {
            throw fail("A specific location filter needs a title string; got \(describe(location["title"])).")
        }
        guard let latitude = doubleValue(location["latitude"]), (-90 ... 90).contains(latitude) else {
            throw fail(
                "A specific location filter needs a latitude number from -90 to 90; got \(describe(location["latitude"]))."
            )
        }
        guard let longitude = doubleValue(location["longitude"]), (-180 ... 180).contains(longitude) else {
            throw fail(
                "A specific location filter needs a longitude number from -180 to 180; got \(describe(location["longitude"]))."
            )
        }
        if let radius = location["radius"], (doubleValue(radius) ?? -1) < 0 {
            throw fail("A specific location radius must be a number of 0 or more; got \(describe(radius)).")
        }
        if let proximity = location["proximity"] {
            guard let text = proximity as? String,
                ["enter", "arrive", "arriving", "leave", "leaving", "exit"].contains(
                    text.trimmingCharacters(in: .whitespaces)
                )
            else {
                throw fail("A specific location proximity must be enter or leave; got \(describe(proximity)).")
            }
        }
    }

    private static func validateParent(_ value: Any?) throws {
        guard let dict = dictionary(value), dict.count == 1 else {
            throw fail(
                "The parent filter must be exactly {\"any\": \"\"}, {\"none\": \"\"}, or {\"include\": [...]}; got \(describe(value))."
            )
        }
        if isMarker(dict, "any") || isMarker(dict, "none") { return }
        if dict["any"] != nil || dict["none"] != nil {
            throw fail(
                "The parent filter must be exactly {\"any\": \"\"}, {\"none\": \"\"}, or {\"include\": [...]}; got \(describe(value))."
            )
        }
        guard let include = stringList(dict["include"]), !include.isEmpty else {
            throw fail(
                "The parent include filter must be a non-empty list of reminder identifiers; got \(describe(dict["include"]))."
            )
        }
    }

    private static func validateAnyNone(name: String, value: Any?) throws {
        guard let dict = dictionary(value), dict.count == 1, isMarker(dict, "any") || isMarker(dict, "none") else {
            throw fail(
                "The \(name) filter must be exactly {\"any\": \"\"} or {\"none\": \"\"}; got \(describe(value))."
            )
        }
    }

    private static func validateText(_ value: Any?) throws {
        guard let dict = dictionary(value), let contains = dict["contains"] as? String,
            !contains.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw fail("The text filter must be {\"contains\": \"...\"} with non-empty text; got \(describe(value)).")
        }
    }

    // MARK: - Evaluation

    /// True when the record matches every condition (or any, under `"operation": "or"`).
    ///
    /// Pure and deterministic: `now` and `calendar` are the only clock. A filter with a condition this
    /// evaluator cannot decode matches nothing, as RemCTL refuses it rather than widening it.
    static func evaluate(_ filter: [String: Any], record: Record, now: Date, calendar: Calendar) -> Bool {
        if filter.isEmpty { return true }
        guard let parsed = parse(filter) else { return false }
        let outcomes = parsed.families.map { familyMatches($0, record: record, now: now, calendar: calendar) }
        return parsed.matchAny ? outcomes.contains(true) : outcomes.allSatisfy { $0 }
    }

    /// The records the filter matches, in their given order.
    static func matching(_ filter: [String: Any], records: [Record], now: Date, calendar: Calendar) -> [Record] {
        if filter.isEmpty { return records }
        guard let parsed = parse(filter) else { return [] }
        return records.filter { record in
            let outcomes = parsed.families.map { familyMatches($0, record: record, now: now, calendar: calendar) }
            return parsed.matchAny ? outcomes.contains(true) : outcomes.allSatisfy { $0 }
        }
    }

    // MARK: - Parsing a filter for evaluation

    private static let supportedPriorities: Set<String> = ["none", "low", "medium", "high"]

    private struct Day: Equatable, Comparable {
        var year: Int
        var month: Int
        var day: Int

        static func < (lhs: Day, rhs: Day) -> Bool {
            (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
        }
    }

    private enum RelativeUnit: String {
        case minute, hour, day, week, month, year
    }

    private enum DateRule {
        case any
        case noDate
        case today(includePastDue: Bool)
        case on(Day)
        case before(Day)
        case after(Day)
        case range(first: Day, last: Day)
        case relative(direction: Int, amount: Int, unit: RelativeUnit, includePastDue: Bool)
    }

    private enum TimeKind: String {
        case morning, afternoon, evening, night, noTime

        var hours: (start: Int, end: Int)? {
            switch self {
            case .morning: return (6, 12)
            case .afternoon: return (12, 18)
            case .evening: return (18, 24)
            case .night: return (0, 6)
            case .noTime: return nil
            }
        }
    }

    private enum Family {
        case flagged
        case priorities(Set<String>)
        case tagsAny
        case tagsUntagged
        case tags(include: Set<String>, exclude: Set<String>, all: Bool)
        case date(DateRule)
        case time(TimeKind)
        case lists(include: Set<String>, exclude: Set<String>)
        case locationSpecific(latitude: Double?, longitude: Double?, leaving: Bool)
        case completed(Bool)
        case urgent(Bool)
        case sections(include: Set<String>, exclude: Set<String>)
        case parentAny
        case parentNone
        case parentInclude(Set<String>)
        case subtasksAny
        case subtasksNone
        case text(needle: String)
    }

    private struct ParsedFilter {
        var matchAny: Bool
        var families: [Family]
    }

    /// RemCTL's summarizer, reduced to what evaluation needs. Nil means a condition is unsupported or
    /// malformed, which RemCTL refuses rather than partially evaluates. `"or"` and `"any"` both mean
    /// match-any (matching `validate`, which accepts `"all"`, `"any"`, `"and"`, and `"or"`).
    private static func parse(_ filter: [String: Any]) -> ParsedFilter? {
        var families: [Family] = []
        for (key, value) in filter where key != "operation" {
            guard let family = parseFamily(key, value) else { return nil }
            families.append(family)
        }
        guard !families.isEmpty else { return nil }
        let matchAny = (filter["operation"] as? String).map { ["any", "or"].contains($0) } ?? false
        return ParsedFilter(matchAny: matchAny, families: families)
    }

    private static func parseFamily(_ key: String, _ value: Any) -> Family? {
        switch key {
        case "flagged":
            return boolValue(value) == true ? .flagged : nil
        case "priorities":
            guard let priorities = stringList(value), !priorities.isEmpty else { return nil }
            var names = Set<String>()
            for priority in priorities {
                let name = priority.trimmingCharacters(in: .whitespaces).lowercased()
                guard supportedPriorities.contains(name) else { return nil }
                names.insert(name)
            }
            return .priorities(names)
        case "hashtags":
            return parseHashtags(value)
        case "date":
            guard let dict = dictionary(value), let rule = parseDateRule(dict) else { return nil }
            return .date(rule)
        case "time":
            guard let dict = dictionary(value), dict.count == 1, let (name, marker) = dict.first,
                (marker as? String) == "", let kind = TimeKind(rawValue: name)
            else { return nil }
            return .time(kind)
        case "lists":
            guard let parsed = parseIDList(value) else { return nil }
            return .lists(include: parsed.include, exclude: parsed.exclude)
        case "location":
            return parseLocation(value)
        case "completed":
            guard let flag = boolValue(value) else { return nil }
            return .completed(flag)
        case "urgent":
            guard let flag = boolValue(value) else { return nil }
            return .urgent(flag)
        case "sections":
            guard let parsed = parseIDList(value) else { return nil }
            return .sections(include: parsed.include, exclude: parsed.exclude)
        case "parent":
            return parseParent(value)
        case "subtasks":
            guard let dict = dictionary(value), dict.count == 1 else { return nil }
            if isMarker(dict, "any") { return .subtasksAny }
            if isMarker(dict, "none") { return .subtasksNone }
            return nil
        case "text":
            guard let dict = dictionary(value), let contains = dict["contains"] as? String else { return nil }
            return .text(needle: foldedText(contains))
        default:
            return nil
        }
    }

    private static func parseHashtags(_ value: Any) -> Family? {
        guard let dict = dictionary(value) else { return nil }
        if isMarker(dict, "any") { return .tagsAny }
        if isMarker(dict, "untagged") { return .tagsUntagged }
        guard let inner = dictionary(dict["hashtags"]) else { return nil }
        guard let operation = inner["operation"] as? String, ["and", "or"].contains(operation) else { return nil }
        guard let include = stringListOrEmpty(inner, "include"), let exclude = stringListOrEmpty(inner, "exclude")
        else { return nil }
        return .tags(
            include: Set(include.map(foldedTag)),
            exclude: Set(exclude.map(foldedTag)),
            all: operation == "and"
        )
    }

    private static func parseDateRule(_ dict: [String: Any]) -> DateRule? {
        if isMarker(dict, "any") { return .any }
        if isMarker(dict, "noDate") { return .noDate }
        if let today = dict["today"] {
            guard let includePastDue = boolValue(today) else { return nil }
            return .today(includePastDue: includePastDue)
        }
        if dict.count == 1 {
            if let raw = dict["onDate"] {
                guard let text = raw as? String, let day = parseDay(text) else { return nil }
                return .on(day)
            }
            if let raw = dict["beforeDate"] {
                guard let text = raw as? String, let day = parseDay(text) else { return nil }
                return .before(day)
            }
            if let raw = dict["afterDate"] {
                guard let text = raw as? String, let day = parseDay(text) else { return nil }
                return .after(day)
            }
            if let raw = dict["dateRange"] {
                guard let range = stringList(raw), range.count == 2,
                    let first = parseDay(range[0]), let last = parseDay(range[1])
                else { return nil }
                return .range(first: first, last: last)
            }
        }
        guard let relative = dictionary(dict["relativeRange"]) else { return nil }
        guard relative["direction"] != nil, relative["magnitude"] != nil, relative["units"] != nil else { return nil }
        guard let amount = integerValue(relative["magnitude"]), (0 ... 10_000).contains(amount) else { return nil }
        guard let unitsText = relative["units"] as? String, let unit = relativeUnit(unitsText) else { return nil }
        // RemCTL's evaluator reads any direction but "inPast" as in-next; validation is stricter.
        let direction: Int
        if let text = relative["direction"] as? String {
            direction = relativeDirection(text) ?? 1
        } else {
            direction = 1
        }
        let includePastDue = relative["includePastDue"].flatMap(boolValue) ?? false
        return .relative(direction: direction, amount: amount, unit: unit, includePastDue: includePastDue)
    }

    private static func parseIDList(_ value: Any) -> (include: Set<String>, exclude: Set<String>)? {
        guard let dict = dictionary(value) else { return nil }
        if let operation = dict["operation"] {
            guard let text = operation as? String, ["and", "or"].contains(text) else { return nil }
        }
        guard let include = stringListOrEmpty(dict, "include"), let exclude = stringListOrEmpty(dict, "exclude") else {
            return nil
        }
        return (Set(include.map { $0.lowercased() }), Set(exclude.map { $0.lowercased() }))
    }

    private static func parseLocation(_ value: Any) -> Family? {
        guard let dict = dictionary(value) else { return nil }
        if dict["vehicle"] != nil {
            guard let vehicle = dict["vehicle"] as? String, ["connected", "disconnected"].contains(vehicle) else {
                return nil
            }
            // Supported by RemCTL's summarizer, but its evaluator refuses it: this macOS build exposes no
            // car-trigger metadata. Unsupported here means the whole filter matches nothing.
            return nil
        }
        guard let location = dictionary(dict["location"]) else { return nil }
        let proximity = location["proximity"] as? String ?? ""
        let leaving = ["leave", "leaving", "exit"].contains(proximity)
        return .locationSpecific(
            latitude: location["latitude"].flatMap(doubleValue),
            longitude: location["longitude"].flatMap(doubleValue),
            leaving: leaving
        )
    }

    private static func parseParent(_ value: Any) -> Family? {
        guard let dict = dictionary(value), dict.count == 1 else { return nil }
        if isMarker(dict, "any") { return .parentAny }
        if isMarker(dict, "none") { return .parentNone }
        guard let include = stringList(dict["include"]) else { return nil }
        return .parentInclude(Set(include.map { $0.lowercased() }))
    }

    // MARK: - Matching one record

    private static func familyMatches(_ family: Family, record: Record, now: Date, calendar: Calendar) -> Bool {
        switch family {
        case .flagged:
            return record.flagged
        case .priorities(let names):
            return names.contains(RemindersQuery.priorityName(for: record.priority))
        case .tagsAny:
            return !record.tags.isEmpty
        case .tagsUntagged:
            return record.tags.isEmpty
        case .tags(let include, let exclude, let all):
            let tags = Set(record.tags.map(foldedTag))
            // RemCTL's summarized spec carries no spelling for an include/exclude-empty selection, and its
            // evaluator reads that case as "has any tag". Kept here so a stored empty selection agrees.
            if include.isEmpty && exclude.isEmpty { return !record.tags.isEmpty }
            return tags.isDisjoint(with: exclude)
                && (include.isEmpty || (all ? include.isSubset(of: tags) : !include.isDisjoint(with: tags)))
        case .date(let rule):
            return dateMatches(rule, record: record, now: now, calendar: calendar)
        case .time(let kind):
            return timeMatches(kind, record: record)
        case .lists(let include, let exclude):
            // RemCTL ignores the lists operation: a record sits in one list, so include is a membership test.
            let keys = Set([record.listID, record.listUUID, record.listName].compactMap { $0?.lowercased() })
            return keys.isDisjoint(with: exclude) && (include.isEmpty || !keys.isDisjoint(with: include))
        case .locationSpecific(let latitude, let longitude, let leaving):
            return record.alarms.contains { alarm in
                guard alarmLeaving(alarm.proximity) == leaving,
                    let latitude, let longitude, let alarmLatitude = alarm.latitude,
                    let alarmLongitude = alarm.longitude
                else { return false }
                return abs(latitude - alarmLatitude) < 0.00001 && abs(longitude - alarmLongitude) < 0.00001
            }
        case .completed(let flag):
            return record.completed == flag
        case .urgent(let flag):
            return record.urgent == flag
        case .sections(let include, let exclude):
            let keys = Set([record.sectionID].compactMap { $0?.lowercased() })
            return keys.isDisjoint(with: exclude) && (include.isEmpty || !keys.isDisjoint(with: include))
        case .parentAny:
            return hasParent(record)
        case .parentNone:
            return !hasParent(record)
        case .parentInclude(let include):
            guard let parentID = record.parentID else { return false }
            return include.contains(parentID.lowercased())
        case .subtasksAny:
            return record.hasSubtasks
        case .subtasksNone:
            return !record.hasSubtasks
        case .text(let needle):
            if needle.isEmpty { return true }
            let fields = [record.title, record.notes, record.url] + record.links
            return fields.contains { field in
                guard let field else { return false }
                return foldedText(field).contains(needle)
            }
        }
    }

    private static func dateMatches(_ rule: DateRule, record: Record, now: Date, calendar: Calendar) -> Bool {
        let shown = record.display ?? record.due
        let scheduled = shown.flatMap { day(from: $0) }
        switch rule {
        case .noDate:
            return scheduled == nil
        case .any:
            return scheduled != nil
        case .today(let includePastDue):
            guard let scheduled, let today = todayDay(now: now, calendar: calendar) else { return false }
            return includePastDue ? scheduled <= today : scheduled == today
        case .on(let day):
            return scheduled == day
        case .before(let day):
            guard let scheduled else { return false }
            return scheduled < day
        case .after(let day):
            guard let scheduled else { return false }
            return scheduled > day
        case .range(let first, let last):
            guard let scheduled else { return false }
            return first <= scheduled && scheduled <= last
        case .relative(let direction, let amount, let unit, let includePastDue):
            return relativeMatches(
                direction: direction,
                amount: amount,
                unit: unit,
                includePastDue: includePastDue,
                shown: shown,
                scheduled: scheduled,
                now: now,
                calendar: calendar
            )
        }
    }

    private static func relativeMatches(
        direction: Int,
        amount: Int,
        unit: RelativeUnit,
        includePastDue: Bool,
        shown: DateComponents?,
        scheduled: Day?,
        now: Date,
        calendar: Calendar
    ) -> Bool {
        guard let today = todayDay(now: now, calendar: calendar) else { return false }
        if unit == .hour || unit == .minute {
            guard let shown, shown.hour != nil,
                let target = RemindersQuery.Views.dueDate(of: shown, calendar: calendar)
            else { return false }
            let delta = TimeInterval(amount * (unit == .hour ? 3600 : 60))
            if direction < 0 {
                return now.addingTimeInterval(-delta) <= target && target <= now
            }
            if includePastDue {
                return target <= now.addingTimeInterval(delta)
            }
            return now <= target && target <= now.addingTimeInterval(delta)
        }
        guard let scheduled else { return false }
        let boundary: Day
        switch unit {
        case .day, .week:
            let days = amount * direction * (unit == .week ? 7 : 1)
            var start = DateComponents()
            start.year = today.year
            start.month = today.month
            start.day = today.day
            guard let todayDate = calendar.date(from: start),
                let boundaryDate = calendar.date(byAdding: .day, value: days, to: todayDate),
                let boundaryDay = day(from: calendar.dateComponents([.year, .month, .day], from: boundaryDate))
            else { return false }
            boundary = boundaryDay
        case .month, .year:
            let months = amount * direction * (unit == .year ? 12 : 1)
            let absolute = today.year * 12 + (today.month - 1) + months
            let (year, monthZeroBased) = floorDivMod(absolute, 12)
            let month = monthZeroBased + 1
            boundary = Day(year: year, month: month, day: min(today.day, daysInMonth(year: year, month: month)))
        case .hour, .minute:
            return false  // handled above
        }
        if direction < 0 {
            return boundary <= scheduled && scheduled <= today
        }
        return includePastDue ? scheduled <= boundary : today <= scheduled && scheduled <= boundary
    }

    private static func timeMatches(_ kind: TimeKind, record: Record) -> Bool {
        let shown = record.display ?? record.due
        if kind == .noTime {
            return shown == nil || shown?.hour == nil
        }
        guard let hour = shown?.hour, let range = kind.hours else { return false }
        return hour >= range.start && hour < range.end
    }

    // MARK: - Value helpers

    private static func fail(_ message: String) -> RemindersInputError {
        RemindersInputError(code: "invalid_filter", message: message)
    }

    private static func describe(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "nothing" }
        if let text = value as? String { return "\"\(text)\"" }
        if let flag = boolValue(value) { return flag ? "true" : "false" }
        return "\(value)"
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? {
        guard let value, !(value is NSNull) else { return nil }
        return value as? [String: Any]
    }

    /// The strict Bool: JSON true/false or a Swift Bool, never a number.
    private static func boolValue(_ value: Any?) -> Bool? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        if type(of: value) == type(of: Bool(true)) {
            return value as? Bool
        }
        return nil
    }

    private static func stringList(_ value: Any?) -> [String]? {
        guard let value, !(value is NSNull) else { return nil }
        return value as? [String]
    }

    private static func stringListOrEmpty(_ dict: [String: Any], _ key: String) -> [String]? {
        guard let raw = dict[key] else { return [] }
        return stringList(raw)
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        guard boolValue(value) == nil, let number = value as? NSNumber else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    /// An integer magnitude: an integral number or a string of digits, as RemCTL's builder accepts both.
    private static func integerValue(_ value: Any?) -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(trimmed)
        }
        guard boolValue(value) == nil, let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded() == double, double >= Double(Int.min), double <= Double(Int.max) else {
            return nil
        }
        return Int(double)
    }

    private static func isMarker(_ dict: [String: Any], _ key: String) -> Bool {
        dict.count == 1 && (dict[key] as? String) == ""
    }

    private static func hasParent(_ record: Record) -> Bool {
        record.parentID?.isEmpty == false
    }

    private static func alarmLeaving(_ proximity: String?) -> Bool {
        guard let proximity else { return false }
        return ["leave", "leaving", "exit"].contains(proximity.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// Tags compare folded, as iMCP search folds them and as tag creation strips a leading "#".
    private static func foldedTag(_ tag: String) -> String {
        var text = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("#") {
            text = String(text.dropFirst())
        }
        return foldedText(text)
    }

    private static func foldedText(_ text: String) -> String {
        RemindersQuery.folded(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func relativeDirection(_ raw: String) -> Int? {
        switch raw.trimmingCharacters(in: .whitespaces) {
        case "in-next", "innext", "inNext", "next": return 1
        case "in-past", "inpast", "inPast", "past": return -1
        default: return nil
        }
    }

    private static func relativeUnit(_ raw: String) -> RelativeUnit? {
        var text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasSuffix("s") {
            text = String(text.dropLast())
        }
        return RelativeUnit(rawValue: text)
    }

    // MARK: - Days

    private static func day(from components: DateComponents) -> Day? {
        guard let year = components.year, let month = components.month, let day = components.day else { return nil }
        return Day(year: year, month: month, day: day)
    }

    private static func todayDay(now: Date, calendar: Calendar) -> Day? {
        let components = calendar.dateComponents([.year, .month, .day], from: now)
        guard let year = components.year, let month = components.month, let day = components.day else { return nil }
        return Day(year: year, month: month, day: day)
    }

    /// RemCTL's filter date formats (`%Y-%m-%d`, `%d-%m-%Y`, `%d/%m/%Y`, `%Y/%m/%d`), separator first,
    /// then in RemCTL's format order, and only for real calendar dates.
    private static func parseDay(_ raw: String) -> Day? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        let separator: Character
        if text.contains("-"), !text.contains("/") {
            separator = "-"
        } else if text.contains("/"), !text.contains("-") {
            separator = "/"
        } else {
            return nil
        }
        let parts = text.split(separator: separator, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
            parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
            let first = Int(parts[0]), let second = Int(parts[1]), let third = Int(parts[2])
        else { return nil }
        let yearFirst = Day(year: first, month: second, day: third)
        let dayFirst = Day(year: third, month: second, day: first)
        let candidates = separator == "-" ? [yearFirst, dayFirst] : [dayFirst, yearFirst]
        return candidates.first { isRealDay($0) }
    }

    private static func isRealDay(_ day: Day) -> Bool {
        guard day.year >= 1, day.year <= 9999, (1 ... 12).contains(day.month) else { return false }
        return day.day >= 1 && day.day <= daysInMonth(year: day.year, month: day.month)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            return leap ? 29 : 28
        default: return 0
        }
    }

    private static func floorDivMod(_ value: Int, _ divisor: Int) -> (quotient: Int, remainder: Int) {
        let quotient = value >= 0 ? value / divisor : -((-value + divisor - 1) / divisor)
        return (quotient, value - quotient * divisor)
    }
}
