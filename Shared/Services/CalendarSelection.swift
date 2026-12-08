import EventKit
import Foundation
import OSLog

private let log = Logger.service("calendar")

/// What a selectable item is, which decides the name in an error
/// and the Settings pane the error points to.
enum SelectionKind: Equatable {
    case calendar
    case reminderList
}

/// A calendar as the selection sees it: an identifier and a title.
/// A reminder list is an `EKCalendar` too, so the same selection also covers reminder lists.
protocol CalendarSelectable {
    var selectionIdentifier: String { get }
    var selectionTitle: String { get }
    var selectionKind: SelectionKind { get }
}

extension CalendarSelectable {
    var selectionKind: SelectionKind { .calendar }
}

/// Which calendars iMCP exposes to clients.
///
/// By default, iMCP exposes every calendar, including calendars added later.
/// Turning off "Show new calendars automatically" in Settings
/// hides calendars that iMCP hasn't seen before until someone selects them.
/// Calendars are tracked by identifier,
/// so renaming a calendar or an account losing a calendar for a while
/// doesn't change the choices for the others.
///
/// Reminder lists use the same type with their own store (`CalendarSelectionStore.reminderLists`),
/// so "calendar" in the names here also means a reminder list.
struct CalendarSelection: Codable, Equatable {
    /// Whether a calendar that isn't in `selected` or `deselected` is shown.
    var showsNewCalendars = true
    private(set) var selected: Set<String> = []
    private(set) var deselected: Set<String> = []

    private enum CodingKeys: String, CodingKey {
        case showsNewCalendars
        case selected
        case deselected
    }

    init(
        showsNewCalendars: Bool = true,
        selected: Set<String> = [],
        deselected: Set<String> = []
    ) {
        self.showsNewCalendars = showsNewCalendars
        self.selected = selected
        self.deselected = deselected
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A stored value with none of the known keys is corrupt, not a first
        // run: `decodeIfPresent` alone would turn `{"calendars":42}` into the
        // default and share every calendar. Only a missing key gets the
        // first-run default.
        var sawKnownKey = false
        if let shows = try container.decodeIfPresent(Bool.self, forKey: .showsNewCalendars) {
            showsNewCalendars = shows
            sawKnownKey = true
        }
        if let selected = try container.decodeIfPresent(Set<String>.self, forKey: .selected) {
            self.selected = selected
            sawKnownKey = true
        }
        if let deselected = try container.decodeIfPresent(Set<String>.self, forKey: .deselected) {
            self.deselected = deselected
            sawKnownKey = true
        }
        guard sawKnownKey else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "no known keys")
            )
        }
    }

    /// Whether any calendar can be hidden: one was turned off, or new ones are hidden.
    /// Where it is false, every calendar is shown, so a check can be skipped.
    var hidesAnything: Bool { !showsNewCalendars || !deselected.isEmpty }

    func isSelected(_ identifier: String) -> Bool {
        if selected.contains(identifier) { return true }
        if deselected.contains(identifier) { return false }
        return showsNewCalendars
    }

    mutating func setSelected(_ isSelected: Bool, for identifier: String) {
        if isSelected {
            selected.insert(identifier)
            deselected.remove(identifier)
        } else {
            deselected.insert(identifier)
            selected.remove(identifier)
        }
    }

    /// Changes whether new calendars are shown,
    /// keeping every calendar in `identifiers` as it is now.
    mutating func setShowsNewCalendars(_ shows: Bool, existing identifiers: [String]) {
        for identifier in identifiers {
            setSelected(isSelected(identifier), for: identifier)
        }
        showsNewCalendars = shows
    }

    func filter<Calendar: CalendarSelectable>(_ calendars: [Calendar]) -> [Calendar] {
        calendars.filter { isSelected($0.selectionIdentifier) }
    }

    /// How many of the calendars are selected, which Settings shows beside an account's name.
    func selectedCount<Calendar: CalendarSelectable>(of calendars: [Calendar]) -> Int {
        filter(calendars).count
    }

    /// The calendars named in a request, matched case-insensitively.
    ///
    /// A name that matches a selected calendar resolves to it.
    /// A name that matches only calendars that aren't selected is an error,
    /// so a client learns why instead of getting no results.
    /// A name that matches no calendar at all resolves to nothing.
    func resolve<Calendar: CalendarSelectable>(
        names: [String],
        in calendars: [Calendar]
    ) throws -> [Calendar] {
        var resolved: [Calendar] = []
        for name in names {
            let matches = calendars.filter {
                $0.selectionTitle.lowercased() == name.lowercased()
            }
            let selectedMatches = matches.filter { isSelected($0.selectionIdentifier) }
            if selectedMatches.isEmpty, !matches.isEmpty {
                throw CalendarSelectionError.notShared(name, kind: matches[0].selectionKind)
            }
            resolved.append(contentsOf: selectedMatches)
        }
        return resolved
    }

    /// Throws unless the calendar is selected.
    func require<Calendar: CalendarSelectable>(_ calendar: Calendar) throws {
        guard isSelected(calendar.selectionIdentifier) else {
            throw CalendarSelectionError.notShared(calendar.selectionTitle, kind: calendar.selectionKind)
        }
    }
}

enum CalendarSelectionError: LocalizedError, Equatable {
    case notShared(String, kind: SelectionKind = .calendar)

    var errorDescription: String? {
        switch self {
        case .notShared(let title, .calendar):
            return
                "The calendar \"\(title)\" isn't shared with iMCP+. "
                + "The person using iMCP+ can choose calendars in Settings, under Calendar."
        case .notShared(let title, .reminderList):
            return
                "The reminder list \"\(title)\" isn't shared with iMCP+. "
                + "The person using iMCP+ can choose reminder lists in Settings, under Reminders."
        }
    }
}

/// Keeps the selection in `UserDefaults`.
struct CalendarSelectionStore {
    static let key = "calendarSelection"
    static let reminderListsKey = "reminderListSelection"

    /// The store for the reminder lists that iMCP exposes.
    static var reminderLists: CalendarSelectionStore {
        CalendarSelectionStore(key: reminderListsKey, noun: "reminder list")
    }

    var key = CalendarSelectionStore.key
    /// What the store holds, for log messages.
    var noun = "calendar"
    var defaults: UserDefaults = .standard

    var selection: CalendarSelection {
        get {
            // A missing key is a first run: share everything. A present value
            // that is not data, or that decodes to nothing, is corrupt: share
            // nothing until it is set again.
            guard let object = defaults.object(forKey: key) else {
                return CalendarSelection()
            }
            guard let data = object as? Data else {
                log.error(
                    "Selection of \(noun, privacy: .public)s is not data; sharing none until updated: \(String(describing: type(of: object)), privacy: .public)"
                )
                return CalendarSelection(showsNewCalendars: false)
            }
            do {
                return try JSONDecoder().decode(CalendarSelection.self, from: data)
            } catch {
                log.error(
                    "Failed to decode selection of \(noun, privacy: .public)s; sharing none until updated: \(error.localizedDescription, privacy: .public)"
                )
                return CalendarSelection(showsNewCalendars: false)
            }
        }
        nonmutating set {
            do {
                defaults.set(try JSONEncoder().encode(newValue), forKey: key)
            } catch {
                log.error(
                    "Failed to encode selection of \(noun, privacy: .public)s: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
}

extension EKCalendar: CalendarSelectable {
    var selectionIdentifier: String { calendarIdentifier }
    var selectionTitle: String { title }
    var selectionKind: SelectionKind { allowedEntityTypes == .reminder ? .reminderList : .calendar }

    /// Calendars or reminder lists grouped by account, for choosing which to share.
    ///
    /// The accounts are in Finder order of name,
    /// and the calendars in each account are in Finder order of title,
    /// then in order of identifier.
    static func groupedBySource(_ calendars: [EKCalendar]) -> [(source: String, calendars: [EKCalendar])] {
        Dictionary(grouping: calendars, by: { $0.source.title })
            .map { source, calendars in
                (
                    source: source,
                    calendars: calendars.sorted(byLocalizedName: { $0.title }, tieBreaker: { $0.calendarIdentifier })
                )
            }
            // The accounts are grouped by name, so no two have the same name.
            .sorted(byLocalizedName: { $0.source }, tieBreaker: { $0.source })
    }
}
