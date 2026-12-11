import CoreLocation
import EventKit
import Foundation
import JSONSchema
import MapKit
import OSLog
import Ontology
import OrderedCollections

private let log = Logger.service("reminders")

/// Day names as the reminders tools accept and emit them: bare names for
/// every week, ordinal-prefixed names for one weekday of the month.
private let recurrenceDayNames = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
private let recurrenceDayValues =
    recurrenceDayNames
    + [
        "first", "second", "third", "fourth", "fifth", "last",
        "second-to-last", "third-to-last", "fourth-to-last", "fifth-to-last",
    ].flatMap { ordinal in
        recurrenceDayNames.map { "\(ordinal) \($0)" }
    }

private let monthNames = [
    "january", "february", "march", "april", "may", "june", "july", "august",
    "september", "october", "november", "december",
]

/// Reminder properties accepted by both `reminders_create` and `reminders_update`.
/// Passing `null` for an optional property in `reminders_update` clears it.
private let reminderProperties: OrderedDictionary<String, JSONSchema> = [
    "title": .string(),
    "notes": .anyOf([
        .string(description: "Notes for the reminder. Pass null to clear."),
        .null,
    ]),
    "url": .anyOf([
        .string(description: "URL attached to the reminder. Pass null to clear.", format: .uri),
        .null,
    ]),
    "list": .string(
        description:
            "Reminder list name, or the identifier of one of several lists sharing a name"
    ),
    "list_id": .string(
        description:
            "Reminder list identifier, as returned by reminders_lists. Pass list or list_id, not both."
    ),
    "start": .anyOf([
        .string(
            description:
                "Start date/time for the reminder. YYYY-MM-DD is a date-only start with no time; a datetime without a timezone uses local time. Pass null to clear.",
            format: .dateTime
        ),
        .null,
    ]),
    "due": .anyOf([
        .string(
            description:
                "Due date. YYYY-MM-DD is all-day; YYYY-MM-DD HH:MM is timed in local time; an ISO 8601 datetime with an offset such as Z or +02:00 is also accepted. Pass null to clear (a repeating reminder must keep its due date)."
        ),
        .null,
    ]),
    "recurrence": .anyOf([
        .string(
            description:
                "Recurrence spec: daily, weekly, monthly, or yearly, then optionally an interval xN and details. Examples: \"weekly mon,wed,fri\", \"monthly 1,15\", \"monthly 4th-fri\", \"monthly last-fri\", \"daily x2\", \"monthly x2 last-fri\". \"clear\", \"none\", or \"never\" stops repeating. A repeating reminder needs a due date."
        ),
        .object(
            description:
                "Recurrence rule for a repeating reminder. Pass null to stop repeating.",
            properties: [
                "frequency": .string(
                    description: "How often the reminder repeats",
                    enum: [
                        .string("daily"), .string("weekly"), .string("monthly"),
                        .string("yearly"),
                    ]
                ),
                "interval": .integer(
                    description: "Repeat every N units of the frequency",
                    default: .int(1),
                    minimum: 1
                ),
                "daysOfTheWeek": .array(
                    description:
                        "Days of the week the reminder repeats on; prefix an ordinal (first through fifth, last, or second-to-last through fifth-to-last) to repeat on one weekday of the month, e.g. \"second tuesday\"",
                    items: .string(enum: recurrenceDayValues.map { .string($0) })
                ),
                "daysOfTheMonth": .array(
                    description:
                        "Days of the month the reminder repeats on; nonzero, with negatives counting from the end (-1 is the last day)",
                    items: .integer(minimum: -31, maximum: 31)
                ),
                "monthsOfTheYear": .array(
                    description: "Months the reminder repeats in",
                    items: .string(enum: monthNames.map { .string($0) })
                ),
                "weeksOfTheYear": .array(
                    description:
                        "Weeks of the year the reminder repeats in; nonzero, with negatives counting from the end",
                    items: .integer(minimum: -53, maximum: 53)
                ),
                "daysOfTheYear": .array(
                    description:
                        "Days of the year the reminder repeats on; nonzero, with negatives counting from the end",
                    items: .integer(minimum: -366, maximum: 366)
                ),
                "setPositions": .array(
                    description:
                        "Which of the matched occurrences to keep; nonzero, e.g. -1 for the last one of each period",
                    items: .integer(minimum: -366, maximum: 366)
                ),
                "end": .object(
                    description:
                        "End condition; omit to repeat indefinitely. Pass date or count, not both.",
                    properties: [
                        "date": .string(
                            description:
                                "Date of the last occurrence (inclusive; a date-only value includes that whole day)",
                            format: .dateTime
                        ),
                        "count": .integer(
                            description: "Total number of occurrences",
                            minimum: 1
                        ),
                    ],
                    additionalProperties: false
                ),
            ],
            required: ["frequency"],
            additionalProperties: false
        ),
        .null,
    ]),
    "priority": .anyOf([
        .string(
            description: "Priority name",
            enum: EKReminderPriority.allCases.map { .string($0.stringValue) }
        ),
        .integer(
            description:
                "Apple priority number: 0 none, 1 to 4 high, 5 medium, 6 to 9 low",
            minimum: 0,
            maximum: 9
        ),
    ]),
    "alarms": .anyOf([
        .array(
            description: "Alarm configurations for the reminder. Pass null to remove all alarms.",
            items: .anyOf([
                // Relative alarm in minutes, as accepted before alarms took
                // structured configurations (kept for compatibility)
                .integer(description: "Minutes before the due date"),
                .string(
                    description:
                        "15m, 1h, 1d, or 1w before the due date (needs a due date), or a date such as 2026-05-27 09:30 for an absolute alarm"
                ),
                // Relative alarm (minutes before due date)
                .object(
                    properties: [
                        "type": .string(
                            const: "relative"
                        ),
                        "minutes": .integer(
                            description: "Minutes offset from the due date (positive is before)"
                        ),
                        "sound": .string(
                            description: "Sound name to play when alarm triggers",
                            enum: Sound.allCases.map { .string($0.rawValue) }
                        ),
                        "emailAddress": .string(
                            description: "Email address to send notification to"
                        ),
                    ],
                    required: ["minutes"],
                    additionalProperties: false
                ),
                // Absolute alarm (specific date/time)
                .object(
                    properties: [
                        "type": .string(
                            const: "absolute"
                        ),
                        "datetime": .string(
                            description:
                                "Alarm date/time. If timezone is omitted, local time is assumed.",
                            format: .dateTime
                        ),
                        "sound": .string(
                            description: "Sound name to play when alarm triggers",
                            enum: Sound.allCases.map { .string($0.rawValue) }
                        ),
                        "emailAddress": .string(
                            description: "Email address to send notification to"
                        ),
                    ],
                    required: ["type", "datetime"],
                    additionalProperties: false
                ),
                // Proximity alarm (location-based): a free-text location that is
                // geocoded, or explicit coordinates
                .anyOf([
                    .object(
                        properties: [
                            "type": .string(
                                const: "proximity"
                            ),
                            "proximity": .string(
                                description: "Proximity trigger type",
                                default: .string("enter"),
                                enum: [
                                    .string("enter"), .string("leave"), .string("arriving"),
                                    .string("leaving"),
                                ]
                            ),
                            "location": .string(
                                description:
                                    "Place name or address to trigger on, resolved with Maps"
                            ),
                            "radius": .number(
                                description: "Radius in meters. Omit to use the system default.",
                                minimum: 0
                            ),
                            "sound": .string(
                                description: "Sound name to play when alarm triggers",
                                enum: Sound.allCases.map { .string($0.rawValue) }
                            ),
                            "emailAddress": .string(
                                description: "Email address to send notification to"
                            ),
                        ],
                        required: ["type", "location"],
                        additionalProperties: false
                    ),
                    .object(
                        properties: [
                            "type": .string(
                                const: "proximity"
                            ),
                            "proximity": .string(
                                description: "Proximity trigger type",
                                default: .string("enter"),
                                enum: [
                                    .string("enter"), .string("leave"), .string("arriving"),
                                    .string("leaving"),
                                ]
                            ),
                            "locationTitle": .string(
                                description:
                                    "Title of the place (for example Apple Park); used with latitude and longitude"
                            ),
                            "latitude": .number(
                                minimum: -90,
                                maximum: 90
                            ),
                            "longitude": .number(
                                minimum: -180,
                                maximum: 180
                            ),
                            "radius": .number(
                                description: "Radius in meters. Omit to use the system default.",
                                minimum: 0
                            ),
                            "sound": .string(
                                description: "Sound name to play when alarm triggers",
                                enum: Sound.allCases.map { .string($0.rawValue) }
                            ),
                            "emailAddress": .string(
                                description: "Email address to send notification to"
                            ),
                        ],
                        required: ["type", "locationTitle", "latitude", "longitude"],
                        additionalProperties: false
                    ),
                    .object(
                        properties: [
                            "type": .string(
                                const: "proximity"
                            ),
                            "proximity": .string(
                                description: "Proximity trigger type",
                                default: .string("enter"),
                                enum: [
                                    .string("enter"), .string("leave"), .string("arriving"),
                                    .string("leaving"),
                                ]
                            ),
                            "address": .string(
                                description:
                                    "Street address with a town or postal code. Geocoded strictly: an ambiguous, imprecise, or unconfirmed match is refused. Use reminders_resolve_location to preview the match."
                            ),
                            "locationTitle": .string(
                                description: "Title for the alarm; defaults to the match's name"
                            ),
                            "radius": .number(
                                description: "Radius in meters, 1 to 100000; default 100",
                                minimum: 1,
                                maximum: 100_000
                            ),
                            "sound": .string(
                                description: "Sound name to play when alarm triggers",
                                enum: Sound.allCases.map { .string($0.rawValue) }
                            ),
                            "emailAddress": .string(
                                description: "Email address to send notification to"
                            ),
                        ],
                        required: ["type", "address"],
                        additionalProperties: false
                    ),
                ]),
            ])
        ),
        .null,
    ]),
    "tags": .array(
        description:
            "Synced tags. On create they become the reminder's tags; on update they are added to its tags (use set_tags to replace). Needs Private Reminders features.",
        items: .string(description: "One tag, with or without a leading #")
    ),
    "links": .array(
        description:
            "Rich links to add beside the reminder's existing ones. Each is a public http or https page or an app link. Needs Private Reminders features.",
        items: .string(description: "A link", format: .uri)
    ),
    "flagged": .boolean(
        description: "Flag (true) or unflag (false) the reminder. Needs Private Reminders features."
    ),
    "urgent": .boolean(
        description: "Turn the reminder's urgent state on (true) or off (false). Needs Private Reminders features."
    ),
    "section": .string(
        description:
            "Name of the section in the reminder's list (or in the smart_list when smart_list or smart_list_id is also passed) to put the reminder in. Needs Private Reminders features."
    ),
    "section_id": .string(
        description:
            "Identifier of the section to put the reminder in, from reminders_sections or reminders_smart_lists. Needs Private Reminders features."
    ),
    "new_section": .string(
        description:
            "Name of a new section to create in the reminder's list (or smart list) and put the reminder in. Needs Private Reminders features."
    ),
    "smart_list": .string(
        description:
            "Name of a custom smart list: with section, section_id, or new_section, the section is in this smart list instead of the reminder's list. Needs Private Reminders features."
    ),
    "smart_list_id": .string(
        description:
            "Identifier of a custom smart list, from reminders_smart_lists. Needs Private Reminders features."
    ),
    "subtasks": .array(
        description:
            "Subtasks to add under this reminder, in order, at most 20. Each needs a title; notes, due, start, priority, alarms, recurrence, and url are EventKit fields, and tags, links, flagged, urgent, and early_reminder are private ones. Subtasks cannot have subtasks of their own.",
        items: .object(
            properties: [
                "title": .string(description: "The subtask's title"),
                "notes": .anyOf([.string(description: "Notes"), .null]),
                "due": .anyOf([.string(description: "Due date, as on reminders_create"), .null]),
                "start": .anyOf([.string(description: "Start date/time"), .null]),
                "priority": .anyOf([
                    .string(
                        description: "Priority name",
                        enum: EKReminderPriority.allCases.map { .string($0.stringValue) }
                    ),
                    .integer(description: "Apple priority number: 0 none, 1 to 4 high, 5 medium, 6 to 9 low"),
                ]),
                "alarms": .array(
                    description: "Alarms, as on reminders_create",
                    items: .anyOf([.integer(), .string(), .object(properties: [:], additionalProperties: true)])
                ),
                "recurrence": .anyOf([
                    .string(description: "Recurrence spec, as on reminders_create"),
                    .object(properties: [:], additionalProperties: true), .null,
                ]),
                "url": .anyOf([.string(description: "URL attached to the subtask"), .null]),
                "tags": .array(description: "Synced tags for the subtask (private)", items: .string()),
                "links": .array(description: "Rich links for the subtask (private)", items: .string(format: .uri)),
                "flagged": .boolean(description: "Flag the subtask (private)"),
                "urgent": .boolean(description: "Mark the subtask urgent (private)"),
                "early_reminder": .string(description: "Early reminder like 15m or 1h, or clear (private)"),
            ],
            required: ["title"],
            additionalProperties: false
        )
    ),
    "assign": .string(
        description:
            "Assign the reminder to a person the list is shared with: their sharee_id from reminders_sharees, their email address or phone number, their name, or me for the list's owner. Needs Private Reminders features and a shared list."
    ),
    "early_reminder": .string(
        description:
            "Early reminder before the due date: 15m, 1h, 2d, 1w, 1mo, or clear. The reminder needs a due date. Needs Private Reminders features."
    ),
    "messaging_contact": .array(
        description:
            "Who Reminders suggests when messaging a person about this reminder (its When Messaging a Person trigger): up to 10 names, phone numbers, or email addresses. A name is looked up in Contacts. Needs Private Reminders features.",
        items: .string(description: "A name, phone number, or email address")
    ),
    "grocery": .boolean(
        description:
            "Ask Reminders to categorize this reminder as a grocery item. The target list must be a Groceries list. Needs Private Reminders features."
    ),
    "alarm": .string(
        description:
            "One alarm, as one entry of alarms: 15m, 1h, 1d before the due date, or a date such as 2026-05-27 09:30. Not together with alarms."
    ),
    "location_address": .string(
        description:
            "Street address with a town or postal code for a location alarm. Resolved strictly before anything is written. Not together with latitude and longitude. Needs a proximity alarm: pass radius or proximity, or neither for the defaults."
    ),
    "location_title": .string(
        description: "Title for the location alarm, used with location_address, latitude, or longitude"
    ),
    "latitude": .number(description: "Latitude for a location alarm, with longitude", minimum: -90, maximum: 90),
    "longitude": .number(description: "Longitude for a location alarm, with latitude", minimum: -180, maximum: 180),
    "radius": .number(
        description:
            "Location alarm radius in meters, 1 to 100000 (default 100), with location_address, latitude, or longitude",
        minimum: 1,
        maximum: 100_000
    ),
    "proximity": .string(
        description:
            "Location alarm trigger: arriving or leaving (default arriving), with location_address, latitude, or longitude",
        enum: [.string("arriving"), .string("leaving"), .string("enter"), .string("leave")]
    ),
    "operation_id": .string(
        description:
            "A unique ID for this change (12 to 128 letters, digits, hyphens, or underscores). Repeating the same call with the same operation_id returns the first result instead of changing anything again."
    ),
]

final class RemindersService: Service {
    private let eventStore = EKEventStore()

    /// Which reminder lists clients may see and change, chosen in Settings under Reminders.
    let listSelectionStore = CalendarSelectionStore.reminderLists

    static let shared = RemindersService()

    var isActivated: Bool {
        get async {
            return EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        }
    }

    func activate() async throws {
        try await eventStore.requestFullAccessToReminders()
    }

    var tools: [Tool] {
        // `return` turns off the protocol's result builder.
        return builtInTools.map { $0.acceptingReminderLinks() }
    }

    @ToolBuilder private var builtInTools: [Tool] {
        Tool(
            name: "reminders_lists",
            description:
                "List available reminder lists with their color and whether they are editable. With Private Reminders features on, each list also carries its icon (symbol) or emoji, group, whether it is a Groceries list, whether it is pinned, and its sharing state; without it, a list says details is basic. counts true adds the number of active, completed, and overdue reminders in each list, subtasks included.",
            inputSchema: .object(
                properties: [
                    "counts": .boolean(description: "Include the number of reminders in each list by status")
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Reminder Lists",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard try await self.eventStore.requestFullAccessToReminders() else {
                log.error("Reminders access not authorized")
                throw NSError(
                    domain: "RemindersError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Reminders access not authorized"]
                )
            }

            try Self.rejectUnknownKeys(arguments, allowed: ["counts"])
            let reminderLists = self.sharedLists()
            var counts: [String: Value] = [:]
            let wantsCounts = try Self.boolArgument(arguments["counts"], default: false)
            if wantsCounts, !reminderLists.isEmpty {
                let reminders = try await self.fetch(
                    self.eventStore.predicateForReminders(in: reminderLists)
                )
                counts = Self.listCounts(reminders)
            }
            let details = await self.privateListDetails()

            return reminderLists.map { reminderList in
                var row: [String: Value] = [
                    "identifier": .string(reminderList.calendarIdentifier),
                    "title": .string(reminderList.title),
                    "source": .string(reminderList.source.title),
                    "colorHex": Self.hex(of: reminderList).map { .string($0) } ?? .null,
                    "isEditable": .bool(reminderList.allowsContentModifications),
                    "isSubscribed": .bool(reminderList.isSubscribed),
                ]
                #if os(macOS)
                    row["color"] = .string(reminderList.color.accessibilityName)
                #endif
                if let found = counts[reminderList.calendarIdentifier] {
                    row["counts"] = found
                } else if wantsCounts {
                    // A list with no reminders has no entry in listCounts; it still gets its zeros.
                    row["counts"] = .object([
                        "active": .int(0), "completed": .int(0), "overdue": .int(0), "total": .int(0),
                    ])
                }
                return RemindersLists.merge(
                    row,
                    details: details.rows?[reminderList.calendarIdentifier.lowercased()],
                    note: details.note
                )
            }
        }

        Tool(
            name: "reminders_list_icons",
            description:
                "List the icon names that Reminders' list picker offers, for the symbol option of reminders_lists_create and reminders_lists_update. Reads nothing from Reminders. Using an icon needs Private Reminders features.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Icons",
                readOnlyHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { _ in
            try Value(jsonObject: RemindersLists.catalogue())
        }

        Tool(
            name: "reminders_fetch",
            description:
                "Get reminders from the reminders app with flexible filtering options. With Private Reminders features on, up to 200 matches also carry tags, links, flag, urgent state, section, and parent.",
            inputSchema: .object(
                properties: [
                    "completed": .boolean(
                        description:
                            "If true, fetch completed reminders; if false, fetch incomplete; if omitted, fetch all"
                    ),
                    "start": .string(
                        description:
                            "Start date/time range for fetching reminders. If timezone is omitted, local time is assumed. Date-only uses local midnight.",
                        format: .dateTime
                    ),
                    "end": .string(
                        description:
                            "End date/time range for fetching reminders. If timezone is omitted, local time is assumed. A date-only value includes that whole day.",
                        format: .dateTime
                    ),
                    "lists": .array(
                        description:
                            "Names of reminder lists to fetch from; if empty, fetches from all lists",
                        items: .string()
                    ),
                    "query": .string(
                        description: "Text to search for in reminder titles"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Reminders",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let filters = try FetchFilters(arguments)

            guard try await self.eventStore.requestFullAccessToReminders() else {
                log.error("Reminders access not authorized")
                throw NSError(
                    domain: "RemindersError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Reminders access not authorized"]
                )
            }

            // A name that matches only lists that aren't shared is an error.
            var reminderLists = self.sharedLists()
            if !filters.lists.isEmpty {
                var seen = Set<String>()
                reminderLists = try self.listSelectionStore.selection.resolve(
                    names: filters.lists,
                    in: self.eventStore.calendars(for: .reminder)
                ).filter { seen.insert($0.calendarIdentifier).inserted }
            }
            // With no list to look in, EventKit would search every list.
            guard !reminderLists.isEmpty else { return JSONLDGraph([Value]()) }

            let calendar = Calendar.current
            let startDate = filters.start.map {
                calendar.normalizedStartDate(from: $0.date, isDateOnly: $0.isDateOnly)
            }
            let endDate = filters.end.map {
                calendar.normalizedEndDate(from: $0.date, isDateOnly: $0.isDateOnly)
            }

            // Choose predicates based on completion status: completed reminders match by
            // completion date and incomplete ones by due date.
            let completedPredicate = self.eventStore.predicateForCompletedReminders(
                withCompletionDateStarting: startDate,
                ending: endDate,
                calendars: reminderLists
            )
            let incompletePredicate = self.eventStore.predicateForIncompleteReminders(
                withDueDateStarting: startDate,
                ending: endDate,
                calendars: reminderLists
            )
            let predicates: [NSPredicate]
            if let completed = filters.completed {
                predicates = [completed ? completedPredicate : incompletePredicate]
            } else if startDate != nil || endDate != nil {
                // Without a completion status, a date range applies to both kinds.
                predicates = [incompletePredicate, completedPredicate]
            } else {
                predicates = [self.eventStore.predicateForReminders(in: reminderLists)]
            }

            var reminders: [EKReminder] = []
            for predicate in predicates {
                reminders += try await self.fetch(predicate)
            }

            // Apply additional filters
            var filteredReminders = reminders

            // Filter by search text if provided
            if let searchText = filters.query, !searchText.isEmpty {
                filteredReminders = filteredReminders.filter {
                    $0.title?.localizedCaseInsensitiveContains(searchText) == true
                }
            }

            let records = try await self.completeRecords(
                filteredReminders,
                limit: Self.fetchEnrichLimit,
                base: { try self.payload(for: $0, isListItem: true) }
            )
            return JSONLDGraph(records.items)
        }

        Tool(
            name: "reminders_create",
            description: "Create a new reminder with specified properties",
            inputSchema: .object(
                properties: reminderProperties.merging(
                    [
                        // Create keeps its pre-existing lenient fallback; the
                        // shared entry has to stay neutral because update is
                        // strict about unmatched names.
                        "list": .string(
                            description:
                                "Reminder list name, or the identifier of one of several lists sharing a name. An unmatched name uses the default list."
                        )
                    ] as OrderedDictionary,
                    uniquingKeysWith: { _, new in new }
                ),
                required: ["title"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Reminder",
                destructiveHint: true,
                // Proximity alarms can geocode a location through Maps.
                openWorldHint: true
            )
        ) { arguments in
            guard try await self.eventStore.requestFullAccessToReminders() else {
                log.error("Reminders access not authorized")
                throw NSError(
                    domain: "RemindersError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Reminders access not authorized"]
                )
            }

            guard case .string(let title) = arguments["title"] else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Reminder title is required"]
                )
            }

            // inputSchema is advertised, not enforced: `completed` belongs to
            // the update schema only, and a create that carried it would
            // otherwise silently create a completed reminder.
            try Self.rejectUnknownKeys(arguments, allowed: Set(reminderProperties.keys))

            let arguments = try Self.applyingAlarmSugar(arguments, isUpdate: false)
            let journal = try self.journalContext(tool: "reminders_create", arguments: arguments)
            if let replay = journal.replay { return replay }

            let reminder = EKReminder(eventStore: self.eventStore)
            reminder.title = title

            // Set calendar (list), defaulting to the default list when the
            // provided name does not match an existing list.
            var calendar = self.eventStore.defaultCalendarForNewReminders()
            switch (arguments["list"], arguments["list_id"]) {
            case (nil, nil): break
            case (.some, .some):
                throw RemindersInputError(
                    code: "list_conflict",
                    message: "Pass list or list_id, not both."
                )
            case (.some(.string(let listName)), nil):
                calendar = try self.listIfPresent(named: listName) ?? calendar
            case (nil, .some(.string(let listID))):
                calendar = try self.list(["identifier": .string(listID)])
            default:
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "List must be a string."]
                )
            }
            // The default list can be one that isn't shared.
            if let calendar { try self.listSelectionStore.selection.require(calendar) }
            reminder.calendar = calendar

            // Private fields are parsed and resolved before anything is saved,
            // so a bad section, assignee, or contact changes nothing.
            let privateFields = try await self.privateFieldsForWrite(
                arguments,
                isUpdate: false,
                reminderID: nil,
                listID: calendar?.calendarIdentifier
            )
            if case .set = privateFields.early {
                let due = try Self.dueChange(arguments["due"], calendar: Self.localCalendar)
                if case .set = due {
                } else {
                    throw RemindersInputError(
                        code: "early_reminder_requires_due_date",
                        message: "An early reminder needs a due date. Nothing was created."
                    )
                }
            }
            if privateFields.grocery, let listID = calendar?.calendarIdentifier,
                await self.listIsGroceries(listID) == false
            {
                throw RemindersInputError(
                    code: "invalid_target",
                    message:
                        "That list is not a Groceries list, so grocery categorization cannot apply. Nothing was created."
                )
            }
            if let replay = try self.reserveJournal(journal) { return replay }

            try await self.apply(arguments, to: reminder)

            // Save the reminder
            try self.eventStore.save(reminder, commit: true)

            var created = try self.payload(for: reminder)
            created = await self.finishPrivateFields(privateFields, reminder: reminder, into: created)
            self.finishJournal(journal, result: created)
            return created
        }

        Tool(
            name: "reminders_update",
            description:
                "Update an existing reminder. Only provide values for properties that need to be changed; omit any properties that should remain unchanged. Pass null to clear an optional property.",
            inputSchema: .object(
                properties: ([
                    "identifier": .string(
                        description:
                            "Identifier of the reminder to update, as returned by reminders_fetch or reminders_create, or its deepLink (x-apple-reminderkit://REMCDReminder/<UUID>)"
                    )
                ] as OrderedDictionary)
                .merging(reminderProperties, uniquingKeysWith: { _, new in new })
                .merging(
                    [
                        // The shared entries carry create-specific behavior;
                        // for an update, omission means "leave unchanged", so
                        // advertising create's priority default would have
                        // clients wipe priorities they never meant to touch,
                        // and create's unmatched-list fallback is an error.
                        "priority": .anyOf([
                            .string(
                                description: "Priority name; omit to leave unchanged",
                                enum: EKReminderPriority.allCases.map { .string($0.stringValue) }
                            ),
                            .integer(
                                description:
                                    "Apple priority number: 0 none, 1 to 4 high, 5 medium, 6 to 9 low; omit to leave unchanged",
                                minimum: 0,
                                maximum: 9
                            ),
                        ]),
                        "list": .string(
                            description:
                                "Reminder list name, or the identifier of one of several lists sharing a name. Must match an existing list."
                        ),
                    ] as OrderedDictionary,
                    uniquingKeysWith: { _, new in new }
                )
                .merging(
                    [
                        "set_tags": .array(
                            description:
                                "Replace all of the reminder's synced tags with these. Cannot be combined with tags, remove_tags, or clear_tags. Needs Private Reminders features.",
                            items: .string(description: "One tag, with or without a leading #")
                        ),
                        "remove_tags": .array(
                            description:
                                "Remove these synced tags from the reminder, keeping the rest. Cannot be combined with tags, set_tags, or clear_tags. Needs Private Reminders features.",
                            items: .string(description: "One tag, with or without a leading #")
                        ),
                        "clear_tags": .boolean(
                            description:
                                "Remove all of the reminder's synced tags. Cannot be combined with tags, set_tags, or remove_tags. Needs Private Reminders features."
                        ),
                        "set_links": .array(
                            description:
                                "Replace all of the reminder's rich links with these; an empty array removes them all. Cannot be combined with links or url. Needs Private Reminders features.",
                            items: .string(description: "A link", format: .uri)
                        ),
                        "no_section": .boolean(
                            description:
                                "Take the reminder out of its section, keeping it in its list. Cannot be combined with section, section_id, or new_section. Needs Private Reminders features."
                        ),
                        "unassign": .boolean(
                            description:
                                "Clear the reminder's assignment. Cannot be combined with assign. Needs Private Reminders features."
                        ),
                        "clear_messaging_contact": .boolean(
                            description:
                                "Clear the reminder's When Messaging a Person trigger. Cannot be combined with messaging_contact. Needs Private Reminders features."
                        ),
                        "expected_modified_at": .string(
                            description:
                                "Refuse the update when the reminder changed since this time (its modifiedAt from reminders_get, as an ISO 8601 date). Nothing is changed or journaled on a conflict.",
                            format: .dateTime
                        ),
                        "completed": .boolean(
                            description:
                                "Completion state. Setting true records completion at the current time and advances recurring reminders; false clears the completion date."
                        ),
                        "completion_date": .string(
                            description:
                                "When it was completed: YYYY-MM-DD or YYYY-MM-DD HH:MM. Only with completed true, and not for a repeating reminder."
                        ),
                        "location_alarm": .anyOf([
                            .object(
                                description:
                                    "A proximity alarm, with the same properties as a proximity entry of alarms. Replaces only the reminder's location alarms; its time alarms stay. Not together with alarms. Pass null to remove only the location alarms.",
                                properties: [
                                    "type": .string(enum: [.string("proximity")]),
                                    "proximity": .string(enum: [.string("enter"), .string("leave")]),
                                    "location": .string(),
                                    "address": .string(),
                                    "locationTitle": .string(),
                                    "latitude": .number(),
                                    "longitude": .number(),
                                    "radius": .number(),
                                    "sound": .string(),
                                    "emailAddress": .string(),
                                ],
                                additionalProperties: true
                            ),
                            .null,
                        ]),
                    ] as OrderedDictionary,
                    uniquingKeysWith: { _, new in new }
                ),
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Update Reminder",
                readOnlyHint: false,
                destructiveHint: true,
                // Proximity alarms can geocode a location through Maps.
                openWorldHint: true
            )
        ) { arguments in
            guard try await self.eventStore.requestFullAccessToReminders() else {
                log.error("Reminders access not authorized")
                throw NSError(
                    domain: "RemindersError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Reminders access not authorized"]
                )
            }

            guard case .string(let identifier) = arguments["identifier"] else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Reminder identifier is required"]
                )
            }

            // inputSchema is advertised, not enforced: an unexpected key is
            // an error, not a silent no-op.
            try Self.rejectUnknownKeys(
                arguments,
                allowed: Set(reminderProperties.keys).union([
                    "identifier", "completed", "completion_date", "location_alarm",
                    "set_tags", "remove_tags", "clear_tags", "set_links", "no_section", "unassign",
                    "clear_messaging_contact", "expected_modified_at",
                ])
            )

            let arguments = try Self.applyingAlarmSugar(arguments, isUpdate: true)
            let journal = try self.journalContext(tool: "reminders_update", arguments: arguments)
            if let replay = journal.replay { return replay }

            guard
                let reminder = self.eventStore.calendarItem(withIdentifier: identifier)
                    as? EKReminder
            else {
                throw NSError(
                    domain: "RemindersError",
                    code: 3,
                    userInfo: [
                        NSLocalizedDescriptionKey: "No reminder found with identifier \(identifier)"
                    ]
                )
            }

            // A reminder in a list that isn't shared can't be changed,
            // and can't be moved out of it.
            if let current = reminder.calendar {
                try self.listSelectionStore.selection.require(current)
            }

            // Move to another list when requested; unlike reminders_create,
            // an unmatched list name is an error rather than a silent default.
            // The move happens after apply: EventKit retains unsaved
            // mutations, so a validation error must not leave it behind.
            let targetList: EKCalendar?
            switch (arguments["list"], arguments["list_id"]) {
            case (nil, nil): targetList = nil
            case (.some, .some):
                throw RemindersInputError(
                    code: "list_conflict",
                    message: "Pass list or list_id, not both."
                )
            case (.some(.string(let listName)), nil):
                targetList = try self.list(named: listName)
            case (nil, .some(.string(let listID))):
                targetList = try self.list(["identifier": .string(listID)])
            default:
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "List must be a string."]
                )
            }

            // Modifiability is checked before anything is mutated: EventKit
            // retains unsaved mutations in its shared store, so throwing
            // after apply would leave them for the next successful save.
            let finalList = targetList ?? reminder.calendar
            guard let finalList, finalList.allowsContentModifications else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Reminder list \"\(finalList?.title ?? "")\" does not allow modifications"
                    ]
                )
            }

            // A stale-edit check and the private fields are settled before anything changes.
            if let expected = try Self.expectedModifiedAt(arguments) {
                let current = reminder.lastModifiedDate ?? .distantPast
                guard abs(current.timeIntervalSince(expected)) <= 1 else {
                    throw RemindersInputError(
                        code: "conflict",
                        message:
                            "This reminder changed in Reminders. Reload it before saving. Its modifiedAt is now \(Self.iso8601String(current))."
                    )
                }
            }
            let destinationID = finalList.calendarIdentifier
            let privateFields = try await self.privateFieldsForWrite(
                arguments,
                isUpdate: true,
                reminderID: identifier,
                listID: destinationID
            )
            if case .set = privateFields.early {
                let dueChange = try Self.dueChange(arguments["due"], calendar: Self.localCalendar)
                let hasDue: Bool
                switch dueChange {
                case .set: hasDue = true
                case .clear: hasDue = false
                case .absent: hasDue = reminder.dueDateComponents != nil
                }
                guard hasDue else {
                    throw RemindersInputError(
                        code: "early_reminder_requires_due_date",
                        message: "An early reminder needs a due date."
                    )
                }
            }
            if privateFields.grocery, await self.listIsGroceries(destinationID) == false {
                throw RemindersInputError(
                    code: "invalid_target",
                    message: "That list is not a Groceries list, so grocery categorization cannot apply."
                )
            }

            // A move to another list clones instead when the reminder has subtasks or the
            // destination is shared: an EventKit move would lose them. The move must be the
            // call's only change, apart from a section or grocery ask applied to the copy.
            let isMove = targetList != nil && targetList!.calendarIdentifier != reminder.calendar?.calendarIdentifier
            var needsClone = false
            if isMove, RemindersPrivate.isEnabled() {
                let hasSubtasks = await self.subtaskCount(of: identifier) > 0
                let destinationShared = await self.destinationIsShared(targetList!)
                needsClone = hasSubtasks || destinationShared
            }
            if needsClone {
                let changeKeys: Set<String> = [
                    "title", "notes", "url", "start", "due", "priority", "alarms", "recurrence",
                    "completed", "completion_date", "location_alarm",
                ]
                let hasOtherChanges = arguments.keys.contains {
                    changeKeys.contains($0)
                }
                guard !hasOtherChanges, privateFields.onlySectionOrGrocery else {
                    throw RemindersInputError(
                        code: "list_move_requires_separate_edit",
                        message:
                            "Moving this reminder to another list must be its own change, with no other changes in the same call. Move it first, then make the other changes."
                    )
                }
                if let replay = try self.reserveJournal(journal) { return replay }
                let before = await self.snapshotLines(reminder)
                let cloned = try await RemindersPrivate.run(
                    tool: RemindersPrivate.cloneTool,
                    arguments: ["id": identifier, "list_id": targetList!.calendarIdentifier],
                    listGate: .open
                )
                var copy: EKReminder?
                if let newID = cloned["newId"] as? String {
                    for attempt in 0 ..< 10 {
                        if let found = self.eventStore.calendarItem(withIdentifier: newID) as? EKReminder {
                            copy = found
                            break
                        }
                        if attempt < 9 {
                            try await Task.sleep(for: .milliseconds(100))
                        }
                    }
                }
                guard let newID = cloned["newId"] as? String, let copy else {
                    throw RemindersInputError(
                        code: "list_move_copy_unverified",
                        message:
                            "The copy could not be read back, so the original was kept. Check both lists before trying again."
                    )
                }
                let after = await self.snapshotLines(copy)
                guard before == after else {
                    var kept = try self.payload(for: reminder)
                    if case .object(var fields) = kept {
                        fields["partial"] = .object([
                            "failed": .string("clone_move"),
                            "error": .string("The copy did not match the original, so both reminders are kept."),
                            "completed": .array([]),
                            "oldId": .string(identifier),
                            "newId": .string(newID),
                            "originalDeleted": .bool(false),
                        ])
                        kept = .object(fields)
                    }
                    self.finishJournal(journal, result: kept)
                    return kept
                }
                try self.deleteReminder(identifier: identifier)
                var result = try self.payload(for: copy)
                result = await self.finishPrivateFields(privateFields, reminder: copy, into: result)
                if case .object(var fields) = result {
                    fields["oldId"] = .string(identifier)
                    fields["method"] = .string("clone-delete")
                    result = .object(fields)
                }
                self.finishJournal(journal, result: result)
                return result
            }

            if let replay = try self.reserveJournal(journal) { return replay }
            try await self.apply(arguments, to: reminder)

            if let targetList {
                reminder.calendar = targetList
            }

            // EventKit can still reject the changed reminder when it saves,
            // and its own checks can't all run before apply.
            // Roll back the local changes on failure
            // so that the shared store doesn't keep them for a later save.
            do {
                try self.eventStore.save(reminder, commit: true)
            } catch {
                reminder.rollback()
                throw error
            }

            var updated = try self.payload(for: reminder)
            updated = await self.finishPrivateFields(privateFields, reminder: reminder, into: updated)
            self.finishJournal(journal, result: updated)
            return updated
        }

        Tool(
            name: "reminders_delete",
            description: "Delete a reminder by identifier",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description:
                            "Identifier of the reminder to delete, or its deepLink (x-apple-reminderkit://REMCDReminder/<UUID>)"
                    ),
                    "operation_id": .string(
                        description:
                            "A unique ID for this change (12 to 128 letters, digits, hyphens, or underscores). Repeating the same call with the same operation_id returns the first result instead of changing anything again."
                    ),
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Reminder",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard try await self.eventStore.requestFullAccessToReminders() else {
                log.error("Reminders access not authorized")
                throw NSError(
                    domain: "RemindersError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Reminders access not authorized"]
                )
            }

            guard case .string(let identifier) = arguments["identifier"] else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Reminder identifier is required"]
                )
            }

            try Self.rejectUnknownKeys(arguments, allowed: ["identifier", "operation_id"])
            let journal = try self.journalContext(tool: "reminders_delete", arguments: arguments)
            if let replay = journal.replay { return replay }

            // Deletion uses its own store because removing a reminder runs a
            // consent check that can fail with EKErrorDomain 29 on the shared
            // store after a first-time grant, while other operations succeed
            // (#315). A stale authorization status on the long-lived store is
            // the suspected cause, but this is not confirmed.
            let eventStore = EKEventStore()

            guard
                let reminder = eventStore.calendarItem(withIdentifier: identifier)
                    as? EKReminder
            else {
                throw NSError(
                    domain: "RemindersError",
                    code: 3,
                    userInfo: [
                        NSLocalizedDescriptionKey: "No reminder found with identifier \(identifier)"
                    ]
                )
            }

            if let list = reminder.calendar {
                try self.listSelectionStore.selection.require(list)
            }
            guard reminder.calendar?.allowsContentModifications != false else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Reminder list \"\(reminder.calendar?.title ?? "")\" does not allow modifications"
                    ]
                )
            }

            if let replay = try self.reserveJournal(journal) { return replay }
            try eventStore.remove(reminder, commit: true)

            return self.journaledResult(
                journal,
                Value.object([
                    "deleted": .bool(true),
                    "identifier": .string(identifier),
                ])
            )
        }

        Tool(
            name: "reminders_lists_create",
            description:
                "Create a new reminder list. symbol, emoji, group or group_id, and groceries with grocery_locale also set the list's icon, emoji badge, group, and Groceries mode; they need Private Reminders features, and are checked before the list is made. If they fail after the list is made, the list is deleted again.",
            inputSchema: .object(
                properties: [
                    "title": .string(description: "Title of the new reminder list"),
                    "color": .string(
                        description:
                            "red, orange, yellow, green, blue, purple, brown, gray, cyan, teal, or #RRGGBB"
                    ),
                    "symbol": .string(
                        description: "An icon name from reminders_list_icons, such as education3 (private)"
                    ),
                    "emoji": .string(description: "A single emoji as the list's badge (private)"),
                    "group": .string(description: "Name of the list group to create the list in (private)"),
                    "group_id": .string(description: "Identifier of that group, from reminders_groups (private)"),
                    "groceries": .boolean(description: "Make it a Groceries list (private)"),
                    "grocery_locale": .string(
                        description: "Groceries language such as en_US, the default with groceries (private)"
                    ),
                    "operation_id": .string(
                        description:
                            "A unique ID for this change (12 to 128 letters, digits, hyphens, or underscores). Repeating the same call with the same operation_id returns the first result instead of changing anything again."
                    ),
                ],
                required: ["title"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Reminder List",
                readOnlyHint: false,
                openWorldHint: false
            )
        ) { arguments in
            guard try await self.eventStore.requestFullAccessToReminders() else {
                log.error("Reminders access not authorized")
                throw NSError(
                    domain: "RemindersError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Reminders access not authorized"]
                )
            }

            guard case .string(let title) = arguments["title"], !title.isEmpty else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "List title is required"]
                )
            }
            try Self.rejectUnknownKeys(
                arguments,
                allowed: Set(["title", "color", "operation_id"]).union(
                    RemindersPrivate.listOptionKeys.subtracting(["standard", "ungroup"])
                )
            )
            let color = try Self.colorChange(arguments["color"])
            // Everything ReminderKit is asked to do is checked before the list is made, so a refusal leaves nothing behind.
            let options = try Self.privateListOptions(arguments, tool: "reminders_lists_create")
            let journal = try self.journalContext(tool: "reminders_lists_create", arguments: arguments)
            if let replay = journal.replay { return replay }

            // Prefer the source of the default list (usually iCloud), falling back
            // to the local source so the list is always creatable.
            guard
                let source = self.eventStore.defaultCalendarForNewReminders()?.source
                    ?? self.eventStore.sources.first(where: { $0.sourceType == .local })
                    ?? self.eventStore.sources.first
            else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: "No available source for a new reminder list"
                    ]
                )
            }

            let list = EKCalendar(for: .reminder, eventStore: self.eventStore)
            list.title = title
            list.source = source
            if let color { list.cgColor = color }

            if let replay = try self.reserveJournal(journal) { return replay }
            try self.eventStore.saveCalendar(list, commit: true)

            // A list that a client just created is shared, so the client can use it,
            // even while new lists are otherwise hidden.
            var selection = self.listSelectionStore.selection
            if !selection.isSelected(list.calendarIdentifier) {
                selection.setSelected(true, for: list.calendarIdentifier)
                self.listSelectionStore.selection = selection
            }

            var created: [String: Value] = [
                "identifier": .string(list.calendarIdentifier),
                "title": .string(list.title),
                "source": .string(list.source.title),
                "colorHex": Self.hex(of: list).map { .string($0) } ?? .null,
            ]
            #if os(macOS)
                created["color"] = .string(list.color.accessibilityName)
            #endif
            if let options {
                created["options"] = try await Self.applyPrivateListOptions(
                    options,
                    tool: "reminders_lists_create",
                    list: list,
                    done: "The list \"\(list.title)\" was created",
                    rollback: {
                        try self.eventStore.removeCalendar(list, commit: true)
                        return "The list \"\(list.title)\" that was just created was deleted again"
                    }
                )
            }
            return self.journaledResult(journal, Value.object(created))
        }

        Tool(
            name: "reminders_lists_rename",
            // MCP requires `type: "object"` at the root of inputSchema,
            // and JSONSchema cannot add anyOf to an object schema,
            // so the descriptions of this tool and reminders_lists_delete
            // state that one selector is required.
            // list(_:) rejects a request that has neither.
            description: "Rename a reminder list. Either identifier or name is required.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description:
                            "Identifier of the reminder list to rename, as returned by reminders_lists (preferred)"
                    ),
                    "name": .string(
                        description:
                            "Current name of the reminder list, used when identifier is omitted"
                    ),
                    "title": .string(description: "New title for the reminder list"),
                ],
                required: ["title"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Rename Reminder List",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard try await self.eventStore.requestFullAccessToReminders() else {
                log.error("Reminders access not authorized")
                throw NSError(
                    domain: "RemindersError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Reminders access not authorized"]
                )
            }

            try Self.rejectUnknownKeys(arguments, allowed: ["identifier", "name", "title"])
            let list = try self.list(arguments)

            guard list.allowsContentModifications, !list.isImmutable else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Reminder list \"\(list.title)\" does not allow modifications"
                    ]
                )
            }

            guard case .string(let title) = arguments["title"], !title.isEmpty else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "New list title is required"]
                )
            }

            list.title = title

            // EventKit can still reject the renamed list when it saves.
            // Roll back the title on failure
            // so that the shared store doesn't keep it for a later save.
            do {
                try self.eventStore.saveCalendar(list, commit: true)
            } catch {
                list.rollback()
                throw error
            }

            return Value.object([
                "identifier": .string(list.calendarIdentifier),
                "title": .string(list.title),
                "source": .string(list.source.title),
            ])
        }

        Tool(
            name: "reminders_lists_delete",
            description:
                "Delete a reminder list and every reminder it contains. This cannot be undone. Either identifier or name is required.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description:
                            "Identifier of the reminder list to delete, as returned by reminders_lists (preferred)"
                    ),
                    "name": .string(
                        description:
                            "Name of the reminder list to delete, used when identifier is omitted"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Reminder List",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard try await self.eventStore.requestFullAccessToReminders() else {
                log.error("Reminders access not authorized")
                throw NSError(
                    domain: "RemindersError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Reminders access not authorized"]
                )
            }

            try Self.rejectUnknownKeys(arguments, allowed: ["identifier", "name"])
            let list = try self.list(arguments)

            guard list.allowsContentModifications, !list.isImmutable, !list.isSubscribed else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Reminder list \"\(list.title)\" does not allow modifications"
                    ]
                )
            }

            try self.eventStore.removeCalendar(list, commit: true)

            return Value.object([
                "deleted": .bool(true),
                "identifier": .string(list.calendarIdentifier),
            ])
        }

        // MARK: Named views, search, and single reads
        //
        // The behavior follows viticci/remctl (MIT).

        Tool(
            name: "reminders_today",
            description:
                "Incomplete reminders due today, plus overdue ones unless include_overdue is false. Placed at the display date when a reminder has one, and sorted by it. Each is the complete reminder record (tags, links, flag, urgent state, section, and subtask count with Private Reminders features on).",
            inputSchema: .object(
                properties: [
                    "include_overdue": .boolean(
                        description: "Include reminders due before today (default true)",
                        default: .bool(true)
                    )
                ],
                additionalProperties: false
            ),
            annotations: .init(title: "Reminders Due Today", readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            try await self.requireAccess()
            try Self.rejectUnknownKeys(arguments, allowed: ["include_overdue"])
            let includeOverdue = try Self.boolArgument(arguments["include_overdue"], default: true)
            return try await self.view(.today(includeOverdue: includeOverdue))
        }

        Tool(
            name: "reminders_upcoming",
            description:
                "Incomplete reminders due from the start of today through the end of the day `days` days ahead (days 1 covers today and tomorrow). Placed at the display date when a reminder has one, and sorted by it. Each is the complete reminder record.",
            inputSchema: .object(
                properties: [
                    "days": .integer(
                        description: "Days ahead, 1 to 365 (default 7)",
                        default: .int(7),
                        minimum: 1,
                        maximum: 365
                    )
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Upcoming Reminders",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.requireAccess()
            try Self.rejectUnknownKeys(arguments, allowed: ["days"])
            let days: Int?
            switch arguments["days"] {
            case nil: days = nil
            case .some(let value): days = try Self.integerValue(value, description: "days")
            }
            return try await self.view(.upcoming(days: try RemindersQuery.validatedUpcomingDays(days)))
        }

        Tool(
            name: "reminders_overdue",
            description:
                "Incomplete reminders that are overdue: an all-day reminder due before today, or a timed one whose time has passed. Placed at the display date when a reminder has one, and sorted by it. Each is the complete reminder record.",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(
                title: "Overdue Reminders",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.requireAccess()
            try Self.rejectUnknownKeys(arguments, allowed: [])
            return try await self.view(.overdue)
        }

        Tool(
            name: "reminders_search",
            description:
                "Search reminder titles, notes, URLs, and (with Private Reminders features on) saved links. Ignores case and accents (cafe finds Café); % _ and \\ are ordinary characters. Newest first, with paging: pass nextOffset as offset until hasMore is false.",
            inputSchema: .object(
                properties: [
                    "query": .string(description: "Text to find in titles, notes, URLs, or saved links"),
                    "include_completed": .boolean(
                        description: "Also search completed reminders (default false)",
                        default: .bool(false)
                    ),
                    "list": .string(description: "Limit to the list with this name"),
                    "list_id": .string(
                        description: "Limit to the list with this identifier, as returned by reminders_lists"
                    ),
                    "limit": .integer(
                        description: "Page size, 1 to 500 (default 100)",
                        default: .int(100),
                        minimum: 1,
                        maximum: 500
                    ),
                    "offset": .integer(description: "Items to skip (default 0)", minimum: 0),
                ],
                required: ["query"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Search Reminders",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.requireAccess()
            try Self.rejectUnknownKeys(
                arguments,
                allowed: ["query", "include_completed", "list", "list_id", "limit", "offset"]
            )
            guard case .string(let query) = arguments["query"] else {
                throw RemindersInputError(code: "invalid_query", message: "query is required.")
            }
            let includeCompleted = try Self.boolArgument(
                arguments["include_completed"],
                default: false
            )
            let paging = try RemindersQuery.validatedPaging(
                limit: try arguments["limit"].map { try Self.integerValue($0, description: "limit") },
                offset: try arguments["offset"].map {
                    try Self.integerValue($0, description: "offset")
                }
            )
            let calendars = try self.listFilter(arguments) ?? self.sharedLists()
            guard !calendars.isEmpty else {
                return Value.object([
                    "items": .array([]), "count": .int(0), "total": .int(0),
                    "offset": .int(paging.offset), "limit": .int(paging.limit),
                    "hasMore": .bool(false), "nextOffset": .null,
                ])
            }

            let reminders = try await self.fetch(
                self.eventStore.predicateForReminders(in: calendars)
            )
            // A saved link is ReminderKit's, so it is searched only while the private features are on.
            let linked = await RemindersPrivate.linkMatches(
                query: query,
                listIDs: calendars.map(\.calendarIdentifier)
            )
            let matches =
                reminders
                .filter { includeCompleted || !$0.isCompleted }
                .filter {
                    RemindersQuery.matches(
                        query: query,
                        fields: [$0.title, $0.notes, $0.url?.absoluteString]
                    ) || linked.contains($0.calendarItemIdentifier.lowercased())
                }
                .sorted {
                    let lhs = $0.creationDate ?? .distantPast
                    let rhs = $1.creationDate ?? .distantPast
                    return lhs == rhs
                        ? $0.calendarItemIdentifier < $1.calendarItemIdentifier : lhs > rhs
                }
            let page = RemindersQuery.page(matches, limit: paging.limit, offset: paging.offset)
            let records = try await self.completeRecords(page.items)
            return Self.withNote(
                Value.object([
                    "items": .array(records.items),
                    "count": .int(page.count),
                    "total": .int(page.total),
                    "offset": .int(page.offset),
                    "limit": .int(page.limit),
                    "hasMore": .bool(page.hasMore),
                    "nextOffset": page.nextOffset.map { .int($0) } ?? .null,
                ]),
                records.note
            )
        }

        Tool(
            name: "reminders_get",
            description:
                "Get one reminder by identifier with every field: list, notes, dates, display date, all-day flag, priority, URL, alarms (relative, absolute, location), every recurrence rule, and completion. With Private Reminders features on it also has tags, links, flag, urgent state, section, parent, and its subtasks with their own fields.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description:
                            "Reminder identifier, as returned by any reminders tool, or its deepLink (x-apple-reminderkit://REMCDReminder/<UUID>)"
                    )
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(title: "Get Reminder", readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            try await self.requireAccess()
            try Self.rejectUnknownKeys(arguments, allowed: ["identifier"])
            guard case .string(let identifier) = arguments["identifier"],
                let reminder = self.eventStore.calendarItem(withIdentifier: identifier)
                    as? EKReminder
            else {
                throw RemindersInputError(
                    code: "reminder_not_found",
                    message: "No reminder found with that identifier."
                )
            }
            if let list = reminder.calendar {
                try self.listSelectionStore.selection.require(list)
            }
            let record = try await self.completeRecords([reminder], withSubtasks: true)
            return Self.withNote(record.items.first ?? self.detail(for: reminder), record.note)
        }

        Tool(
            name: "reminders_lists_get",
            description:
                "Get one reminder list by identifier or name with its color and counts of active, completed, and overdue reminders. With Private Reminders features on it also carries the list's icon or emoji, group, Groceries setting, pin, sections, sharees, and sharing state. Either identifier or name is required.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description: "Identifier of the list, as returned by reminders_lists (preferred)"
                    ),
                    "name": .string(description: "Name of the list, used when identifier is omitted"),
                ],
                additionalProperties: false
            ),
            annotations: .init(title: "Get Reminder List", readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            try await self.requireAccess()
            try Self.rejectUnknownKeys(arguments, allowed: ["identifier", "name"])
            let list = try self.list(arguments)
            let reminders = try await self.fetch(
                self.eventStore.predicateForReminders(in: [list])
            )
            let now = Date()
            let calendar = Calendar.current
            let active = reminders.filter { !$0.isCompleted }
            let details = await self.privateListDetails(listID: list.calendarIdentifier)
            var fields: [String: Value] = [
                "identifier": .string(list.calendarIdentifier),
                "title": .string(list.title),
                "source": .string(list.source.title),
                "colorHex": Self.hex(of: list).map { .string($0) } ?? .null,
                "isEditable": .bool(list.allowsContentModifications),
                "isSubscribed": .bool(list.isSubscribed),
                "activeCount": .int(active.count),
                "completedCount": .int(reminders.count - active.count),
                "overdueCount": .int(
                    active.filter {
                        RemindersQuery.Views.isOverdue(
                            RemindersRecord.shown(
                                due: $0.dueDateComponents,
                                absoluteAlarms: Self.absoluteAlarms($0),
                                calendar: calendar
                            ),
                            now: now,
                            calendar: calendar
                        )
                    }.count
                ),
            ]
            #if os(macOS)
                fields["color"] = .string(list.color.accessibilityName)
                if RemindersPrivate.isEnabled() {
                    if let reply = try? await RemindersPrivate.perform(
                        RemindersPrivate.Request(
                            action: "sections",
                            args: ["mode": "list", "list_id": list.calendarIdentifier]
                        )
                    ), let sections = reply["sections"] as? [[String: Any]] {
                        fields["sections"] = RemindersLists.value(sections)
                    }
                    if let reply = try? await RemindersPrivate.perform(
                        RemindersPrivate.Request(
                            action: "sharees",
                            args: ["list_id": list.calendarIdentifier]
                        )
                    ), let sharees = reply["sharees"] as? [[String: Any]] {
                        fields["sharees"] = RemindersLists.value(sharees)
                    }
                }
            #endif
            return RemindersLists.merge(
                fields,
                details: details.rows?[list.calendarIdentifier.lowercased()],
                note: details.note
            )
        }

        // MARK: Batch writes

        Tool(
            name: "reminders_complete",
            description:
                "Complete or uncomplete up to 50 reminders. Each reminder is written once and never retried; the result lists succeeded, failed, and uncertain identifiers. An uncertain one may have changed: read it back with reminders_get before trying again. Completing a repeating reminder advances it by one occurrence.",
            inputSchema: .object(
                properties: [
                    "identifiers": .array(
                        description: "Reminder identifiers or deepLinks, 1 to 50",
                        items: .string(),
                        minItems: 1,
                        maxItems: 50
                    ),
                    "completed": .boolean(
                        description: "true to complete (default), false to uncomplete",
                        default: .bool(true)
                    ),
                    "completion_date": .string(
                        description:
                            "When it was completed: YYYY-MM-DD or YYYY-MM-DD HH:MM. Not allowed for repeating reminders or when uncompleting."
                    ),
                    "operation_id": .string(
                        description:
                            "A unique ID for this change (12 to 128 letters, digits, hyphens, or underscores). Repeating the same call with the same operation_id returns the first result instead of changing anything again."
                    ),
                ],
                required: ["identifiers"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Complete Reminders",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            // Completing is an update: respect the reminders_update switch
            // before any reminder is fetched.
            guard !RemindersQuery.isUpdateDisabled() else {
                throw RemindersInputError(
                    code: "tool_disabled",
                    message: "Batch completion is unavailable while reminders_update is disabled."
                )
            }
            try await self.requireAccess()
            try Self.rejectUnknownKeys(
                arguments,
                allowed: ["identifiers", "completed", "completion_date", "operation_id"]
            )
            let plan = try Self.batchPlan(arguments["identifiers"])
            let completed = try Self.boolArgument(arguments["completed"], default: true)
            var completionDate: Date?
            switch arguments["completion_date"] {
            case nil, .null: break
            case .string(let text):
                guard completed else {
                    throw RemindersInputError(
                        code: "completion_date_requires_completed",
                        message: "completion_date applies only when completing."
                    )
                }
                completionDate = try RemindersQuery.parseCompletionDate(text)
            default:
                throw RemindersInputError(
                    code: "invalid_completion_date",
                    message: "completion_date must be YYYY-MM-DD or YYYY-MM-DD HH:MM."
                )
            }
            let journal = try self.journalContext(tool: "reminders_complete", arguments: arguments)
            if let replay = journal.replay { return replay }
            if let replay = try self.reserveJournal(journal) { return replay }
            let batchResult = self.runBatch(
                operation: completed ? "complete" : "uncomplete",
                plan: plan,
                store: self.eventStore
            ) { store, identifier in
                guard let reminder = store.calendarItem(withIdentifier: identifier) as? EKReminder
                else { return .failed("reminder_not_found", "No reminder found with that identifier.") }
                if let refusal = self.listRefusal(for: reminder) {
                    return .failed("list_not_shared", refusal)
                }
                guard reminder.calendar?.allowsContentModifications != false else {
                    return .failed(
                        "list_not_modifiable",
                        "Reminder list \"\(reminder.calendar?.title ?? "")\" does not allow modifications"
                    )
                }
                let repeating = !(reminder.recurrenceRules ?? []).isEmpty
                if completionDate != nil, repeating {
                    return .failed(
                        "completion_date_not_allowed_for_repeating",
                        "A repeating reminder cannot take a completion date; completing it advances the series."
                    )
                }
                if reminder.isCompleted == completed, completionDate == nil, !repeating {
                    return .unchanged
                }
                reminder.isCompleted = completed
                if let completionDate { reminder.completionDate = completionDate }
                do {
                    try store.save(reminder, commit: true)
                    return .changed
                } catch {
                    reminder.rollback()
                    // The write threw. It may still have landed, so look at
                    // the stored state through a fresh store; never retry.
                    // A repeating reminder advances instead of flipping, so
                    // its stored state cannot settle the question.
                    let stored = EKEventStore().calendarItem(withIdentifier: identifier) as? EKReminder
                    if repeating {
                        return .uncertain(error.localizedDescription)
                    }
                    guard let stored else {
                        // The reminder is gone, so the write cannot be
                        // confirmed either way. Report it and stop the batch.
                        return .uncertain(
                            "The reminder could not be read back after the write failed, so it may or may not have changed."
                        )
                    }
                    if stored.isCompleted == completed {
                        return .uncertain(error.localizedDescription)
                    }
                    return .failed("write_failed", error.localizedDescription)
                }
            }
            return self.journaledResult(journal, batchResult)
        }

        Tool(
            name: "reminders_delete_batch",
            description:
                "Delete up to 50 reminders. Each is deleted once and never retried; the result lists succeeded, failed, and uncertain identifiers. An uncertain one may already be gone: check with reminders_get before trying again.",
            inputSchema: .object(
                properties: [
                    "identifiers": .array(
                        description: "Reminder identifiers or deepLinks, 1 to 50",
                        items: .string(),
                        minItems: 1,
                        maxItems: 50
                    ),
                    "operation_id": .string(
                        description:
                            "A unique ID for this change (12 to 128 letters, digits, hyphens, or underscores). Repeating the same call with the same operation_id returns the first result instead of changing anything again."
                    ),
                ],
                required: ["identifiers"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Reminders",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard !RemindersQuery.isDeleteDisabled() else {
                throw RemindersInputError(
                    code: "tool_disabled",
                    message: "Batch deletion is unavailable while reminders_delete is disabled."
                )
            }
            try await self.requireAccess()
            try Self.rejectUnknownKeys(arguments, allowed: ["identifiers", "operation_id"])
            let plan = try Self.batchPlan(arguments["identifiers"])
            let journal = try self.journalContext(tool: "reminders_delete_batch", arguments: arguments)
            if let replay = journal.replay { return replay }
            if let replay = try self.reserveJournal(journal) { return replay }
            // Deletion uses its own store; see reminders_delete.
            let batchResult = self.runBatch(operation: "delete", plan: plan, store: EKEventStore()) {
                store,
                identifier in
                guard let reminder = store.calendarItem(withIdentifier: identifier) as? EKReminder
                else { return .failed("reminder_not_found", "No reminder found with that identifier.") }
                if let refusal = self.listRefusal(for: reminder) {
                    return .failed("list_not_shared", refusal)
                }
                guard reminder.calendar?.allowsContentModifications != false else {
                    return .failed(
                        "list_not_modifiable",
                        "Reminder list \"\(reminder.calendar?.title ?? "")\" does not allow modifications"
                    )
                }
                do {
                    try store.remove(reminder, commit: true)
                    return .changed
                } catch {
                    // The batch shares one store. Drop the pending removal so
                    // a later item's commit cannot apply a delete reported
                    // here as failed or uncertain.
                    store.reset()
                    if EKEventStore().calendarItem(withIdentifier: identifier) == nil {
                        return .uncertain(error.localizedDescription)
                    }
                    return .failed("write_failed", error.localizedDescription)
                }
            }
            return self.journaledResult(journal, batchResult)
        }

        // MARK: Locations

        Tool(
            name: "reminders_resolve_location",
            description:
                "Geocode a street address without writing anything, so you can review the match before using it in a location alarm. Refuses a match that is ambiguous, covers more than about a kilometer, does not carry the street or place you typed, or has no town or postal code in the query. Apple's geocoder resolves addresses better than business names.",
            inputSchema: .object(
                properties: [
                    "query": .string(
                        description:
                            "Street address with a town or postal code, for example 1 Apple Park Way, Cupertino"
                    )
                ],
                required: ["query"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Resolve Location",
                readOnlyHint: true,
                openWorldHint: true
            )
        ) { arguments in
            try Self.rejectUnknownKeys(arguments, allowed: ["query"])
            guard case .string(let query) = arguments["query"],
                !query.trimmingCharacters(in: .whitespaces).isEmpty
            else {
                throw RemindersInputError(code: "invalid_query", message: "query is required.")
            }
            let match = try await Self.resolveAddress(query)
            return Value.object([
                "query": .string(query),
                "title": match.name.map { .string($0) } ?? .null,
                "address": .string(match.summary),
                "latitude": .double(match.latitude),
                "longitude": .double(match.longitude),
                "radiusMeters": match.radiusMeters.map { .double($0) } ?? .null,
            ])
        }

        // MARK: Lists

        Tool(
            name: "reminders_lists_update",
            description:
                "Change a reminder list's title or color, and with Private Reminders features on its icon (symbol), emoji badge, Groceries mode (groceries, standard, grocery_locale), or group (group, group_id, or ungroup true). Either identifier or name selects the list; pass at least one change. Everything is checked before anything is saved; title and color are saved first, then the private changes in one save that is read back; if the private changes fail, the title and color are put back.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description: "Identifier of the list, as returned by reminders_lists (preferred)"
                    ),
                    "name": .string(description: "Current name of the list, used when identifier is omitted"),
                    "title": .string(description: "New title"),
                    "color": .string(
                        description:
                            "red, orange, yellow, green, blue, purple, brown, gray, cyan, teal, or #RRGGBB"
                    ),
                    "symbol": .string(
                        description: "An icon name from reminders_list_icons, such as education3 (private)"
                    ),
                    "emoji": .string(description: "A single emoji as the list's badge (private)"),
                    "group": .string(description: "Name of the list group to move the list into (private)"),
                    "group_id": .string(description: "Identifier of that group, from reminders_groups (private)"),
                    "ungroup": .boolean(description: "true takes the list out of its group (private)"),
                    "groceries": .boolean(description: "true makes it a Groceries list (private)"),
                    "standard": .boolean(
                        description: "true turns a Groceries list back into a standard list (private)"
                    ),
                    "grocery_locale": .string(description: "Groceries language such as en_US (private)"),
                    "operation_id": .string(
                        description:
                            "A unique ID for this change (12 to 128 letters, digits, hyphens, or underscores). Repeating the same call with the same operation_id returns the first result instead of changing anything again."
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Update Reminder List",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            // Renaming is gated by its own switch, before any list is read;
            // a color change is not a rename.
            let wantsRename = arguments["title"] != nil
            if wantsRename, RemindersQuery.isListRenameDisabled() {
                throw RemindersInputError(
                    code: "tool_disabled",
                    message: "Renaming a list is unavailable while reminders_lists_rename is disabled."
                )
            }
            try await self.requireAccess()
            try Self.rejectUnknownKeys(
                arguments,
                allowed: Set(["identifier", "name", "title", "color", "operation_id"])
                    .union(RemindersPrivate.listOptionKeys)
            )
            let list = try self.list(arguments)
            guard list.allowsContentModifications, !list.isImmutable else {
                throw RemindersInputError(
                    code: "list_not_modifiable",
                    message: "Reminder list \"\(list.title)\" does not allow modifications"
                )
            }
            let options = try Self.privateListOptions(
                arguments,
                tool: "reminders_lists_update",
                listID: list.calendarIdentifier
            )
            guard arguments["title"] != nil || arguments["color"] != nil || options != nil else {
                throw RemindersInputError(
                    code: "nothing_to_update",
                    message: "Pass title, color, or a list option such as symbol, emoji, group, or groceries."
                )
            }
            let journal = try self.journalContext(tool: "reminders_lists_update", arguments: arguments)
            if let replay = journal.replay { return replay }
            var newTitle: String?
            switch arguments["title"] {
            case nil: break
            case .string(let title) where !title.isEmpty: newTitle = title
            default:
                throw RemindersInputError(
                    code: "invalid_title",
                    message: "title must be a non-empty string."
                )
            }
            let newColor = try Self.colorChange(arguments["color"])
            if let replay = try self.reserveJournal(journal) { return replay }
            let previousTitle = list.title
            let previousColor = list.cgColor
            if newTitle != nil || newColor != nil {
                if let newTitle { list.title = newTitle }
                if let newColor { list.cgColor = newColor }
                do {
                    try self.eventStore.saveCalendar(list, commit: true)
                } catch {
                    list.rollback()
                    throw error
                }
            }
            var updated: [String: Value] = [
                "identifier": .string(list.calendarIdentifier),
                "title": .string(list.title),
                "source": .string(list.source.title),
                "colorHex": Self.hex(of: list).map { .string($0) } ?? .null,
            ]
            #if os(macOS)
                updated["color"] = .string(list.color.accessibilityName)
            #endif
            if let options {
                // A failed private change puts the title and color back, so the call changes all or nothing.
                var rollback: (() throws -> String)?
                if newTitle != nil || newColor != nil {
                    rollback = {
                        list.title = previousTitle
                        list.cgColor = previousColor
                        do {
                            try self.eventStore.saveCalendar(list, commit: true)
                        } catch {
                            list.rollback()
                            throw error
                        }
                        return "The title and color of \"\(previousTitle)\" were put back"
                    }
                }
                updated["options"] = try await Self.applyPrivateListOptions(
                    options,
                    tool: "reminders_lists_update",
                    list: list,
                    done: newTitle != nil || newColor != nil
                        ? "The title or color of \"\(list.title)\" was saved" : "Nothing else was changed",
                    rollback: rollback
                )
            }
            return self.journaledResult(journal, Value.object(updated))
        }

        Tool(
            name: "reminders_status",
            description:
                "Report how the Reminders tools stand, without reading any reminder: whether iMCP+ may use Reminders, whether tools that make changes are allowed, how many reminder lists there are and how many are shared, whether Private Reminders features are on and, when they are, whether this Mac's ReminderKit still has every class and selector that iMCP+ uses, which Reminders tools are switched off (the engine's included), and what the Reminders engine covers and has retired.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Reminders Status",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            #if os(macOS)
                let catalog = EngineCatalog.shared
                let engine = EngineCatalog.remindersEngine
                let engineTools = catalog.toolNames(for: engine)
                let inputs = RemindersStatus.Inputs(
                    access: RemindersStatus.accessName(EKEventStore.authorizationStatus(for: .reminder).rawValue),
                    os: ProcessInfo.processInfo.operatingSystemVersionString,
                    changesAllowed: RemindersPrivate.writesEnabled(in: .standard),
                    privateEnabled: RemindersPrivate.isEnabled(),
                    lists: await self.isActivated
                        ? RemindersStatus.ListCounts(
                            total: self.eventStore.calendars(for: .reminder).count,
                            shared: self.sharedLists().count
                        ) : nil,
                    probe: await RemindersStatus.probe(),
                    switchedOff: RemindersStatus.switchedOff(
                        among: Self.shared.tools.map(\.name),
                        isDisabled: { RemindersQuery.isToolDisabled($0) }
                    ),
                    engineBundled: catalog.isBundled(engine),
                    engineTools: engineTools.count,
                    covered: catalog.declaredCoverage().filter { engineTools.contains($0.tool) },
                    retired: catalog.declaredRetirements().filter { engineTools.contains($0.tool) }
                )
                return RemindersStatus.report(inputs)
            #else
                return ["available": true] as Value
            #endif
        }

        // MARK: Show in Reminders

        #if os(macOS)
            RemindersShow.tool

            // MARK: Private metadata (ReminderKit, on unless "Private Reminders features" is turned off)

            RemindersPrivateTools.tags
            RemindersPrivateTools.addLink
            RemindersPrivateTools.flag
            RemindersPrivateTools.getPrivate
            RemindersPrivateTools.sections
            RemindersPrivateTools.subtasks
            RemindersPrivateTools.listAppearance
            RemindersPrivateTools.listPin
            RemindersPrivateTools.sharees
            RemindersPrivateTools.listSharing
            RemindersPrivateTools.groups
            RemindersPrivateTools.smartLists
            RemindersPrivateTools.templates
            RemindersPrivateTools.recentlyDeleted
            RemindersPrivateTools.restore
            RemindersPrivateTools.flagged { try await self.flaggedView(urgent: false) }
            RemindersPrivateTools.urgent { try await self.flaggedView(urgent: true) }
            RemindersPrivateTools.smartListItems { try await self.smartListItems($0) }
            RemindersPrivateTools.smartFilterPreview { try await self.smartFilterPreview($0) }
            RemindersPrivateTools.exportReminders { try await self.exportReminders($0) }
            RemindersPrivateTools.importReminders { try await self.importReminders($0) }
            RemindersPrivateTools.stats { try await self.stats($0) }
            RemindersPrivateTools.move
            RemindersPrivateTools.assign
            RemindersPrivateTools.earlyReminder
            RemindersPrivateTools.messagingContact
            RemindersPrivateTools.attachments
            RemindersPrivateTools.attachmentAdd
        #endif
    }

    // MARK: - Shared helpers for the views, search, and batch tools

    /// Every reminder list on this Mac, grouped by account, for choosing which to share.
    func listsBySource() -> [(source: String, calendars: [EKCalendar])] {
        EKCalendar.groupedBySource(eventStore.calendars(for: .reminder))
    }

    /// The reminder lists that clients may see.
    private func sharedLists() -> [EKCalendar] {
        listSelectionStore.selection.filter(eventStore.calendars(for: .reminder))
    }

    /// Why a client can't use this reminder, or nil when its list is shared.
    private func listRefusal(for reminder: EKReminder) -> String? {
        guard let list = reminder.calendar else { return nil }
        do {
            try listSelectionStore.selection.require(list)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// What ReminderKit adds to the lists, by lowercased identifier, or nil with the reason it isn't there.
    /// Never throws: the lists are still returned from EventKit alone.
    private func privateListDetails(listID: String? = nil) async -> (rows: [String: [String: Any]]?, note: String?) {
        do {
            let reply = try await RemindersPrivate.run(
                tool: listID == nil ? "reminders_lists" : "reminders_lists_get",
                arguments: listID.map { ["list_id": $0] } ?? [:]
            )
            return (RemindersLists.detailsByID(reply), nil)
        } catch let error as RemindersInputError {
            // Off by choice is the usual reason; anything else is worth saying.
            return (nil, error.code == "private_disabled" ? nil : "\(error.message) (\(error.code))")
        } catch {
            return (nil, "ReminderKit could not be read: \(error)")
        }
    }

    /// The count of reminders in each list by status, keyed by list identifier.
    private static func listCounts(_ reminders: [EKReminder]) -> [String: Value] {
        let now = Date()
        let calendar = Calendar.current
        var tally: [String: (active: Int, completed: Int, overdue: Int)] = [:]
        for reminder in reminders {
            guard let id = reminder.calendar?.calendarIdentifier else { continue }
            var counts = tally[id] ?? (0, 0, 0)
            if reminder.isCompleted {
                counts.completed += 1
            } else {
                counts.active += 1
                if RemindersQuery.Views.isOverdue(reminder.dueDateComponents, now: now, calendar: calendar) {
                    counts.overdue += 1
                }
            }
            tally[id] = counts
        }
        return tally.mapValues {
            .object([
                "active": .int($0.active), "completed": .int($0.completed), "overdue": .int($0.overdue),
                "total": .int($0.active + $0.completed),
            ])
        }
    }

    /// The list options in a call as the bridge's arguments, or nil when the call has none.
    /// A call that has some is refused here, before it changes anything, if ReminderKit may not be used for it.
    private static func privateListOptions(
        _ arguments: [String: Value],
        tool: String,
        listID: String = UUID().uuidString
    ) throws -> [String: Any]? {
        let plain = try RemindersPrivateTools.plainArguments(arguments)
        guard RemindersPrivate.usesPrivateListOptions(plain) else { return nil }
        var options = plain.filter { RemindersPrivate.listOptionKeys.contains($0.key) && !($0.value is NSNull) }
        options["list_id"] = listID
        _ = try RemindersPrivate.preflight(tool: tool, arguments: options)
        return options
    }

    /// Carries out the private list options on a list that exists, and says what happened.
    /// A failure here comes after the part of the call that EventKit already saved, so that part is undone
    /// with `rollback`, which returns what it undid. When there is nothing to undo, or undoing fails,
    /// the message says which part was saved.
    private static func applyPrivateListOptions(
        _ options: [String: Any],
        tool: String,
        list: EKCalendar,
        done: String,
        rollback: (() throws -> String)?
    ) async throws -> Value {
        var options = options
        options["list_id"] = list.calendarIdentifier
        return try await applyPrivateListOptions(
            listID: list.calendarIdentifier,
            done: done,
            run: { try await RemindersPrivate.run(tool: tool, arguments: options) },
            rollback: rollback
        )
    }

    /// The testable half of ``applyPrivateListOptions(_:tool:list:done:rollback:)``.
    static func applyPrivateListOptions(
        listID: String,
        done: String,
        run: () async throws -> [String: Any],
        rollback: (() throws -> String)?
    ) async throws -> Value {
        do {
            return try Value(jsonObject: try await run())
        } catch {
            let reason = (error as? RemindersInputError)?.message ?? "\(error)"
            if let rollback, let undone = try? rollback() {
                throw RemindersInputError(
                    code: "list_options_not_applied",
                    message:
                        "The icon, group, or Groceries change was not applied: \(reason) \(undone), so nothing was changed."
                )
            }
            throw RemindersInputError(
                code: "list_options_not_applied",
                message:
                    "\(done) (identifier \(listID)), but the icon, group, or Groceries change was not applied: \(reason) Use reminders_lists_update with that identifier to try again."
            )
        }
    }

    /// The arguments of `reminders_fetch`.
    struct FetchFilters {
        let completed: Bool?
        let start: (date: Date, isDateOnly: Bool)?
        let end: (date: Date, isDateOnly: Bool)?
        /// The names of the lists to fetch from, or an empty array for every list.
        let lists: [String]
        let query: String?

        init(_ arguments: [String: Value]) throws {
            completed = try arguments.bool("completed")
            start = try arguments.date("start")
            end = try arguments.date("end")
            lists = try arguments.strings("lists") ?? []
            query = try arguments.string("query")
        }
    }

    // MARK: - Private fields on create and update

    /// The ReminderKit-side fields one subtask carries, parsed before anything is saved.
    struct SubtaskFields {
        var title: String
        /// EventKit fields for `apply`: title, notes, due, start, priority, alarms, recurrence, url.
        var ekArguments: [String: Value]
        var tags: [String]?
        var links: [String]?
        var flagged: Bool?
        var urgent: Bool?
        var early: RemindersRecord.EarlySpec?

        var hasPrivate: Bool {
            tags != nil || links != nil || flagged != nil || urgent != nil || early != nil
        }
    }

    /// Everything ReminderKit-side that one create or update call asked for, validated up front
    /// so a bad private field changes nothing. `nil` fields were not passed.
    struct PrivateFields {
        var tagsSet: [String]?
        var linksSet: [String]?
        var linksAdd: [String]?
        var flagged: Bool?
        var urgent: Bool?
        var sectionMode: String?
        var sectionName: String?
        var sectionID: String?
        var newSectionName: String?
        var smartListID: String?
        var smartSectionIDs: [String]?
        var assignSpec: [String: Any]?
        var unassign = false
        var early: RemindersRecord.EarlySpec?
        var messaging: (phones: [String], emails: [String])?
        var grocery = false
        var subtasks: [SubtaskFields] = []

        var hasAny: Bool {
            tagsSet != nil || linksSet != nil || linksAdd != nil || flagged != nil || urgent != nil
                || sectionMode != nil || assignSpec != nil || unassign || early != nil || messaging != nil
                || grocery || !subtasks.isEmpty
        }

        /// Whether only a section change and grocery categorization ride along (they may follow a clone move).
        var onlySectionOrGrocery: Bool {
            tagsSet == nil && linksSet == nil && linksAdd == nil && flagged == nil && urgent == nil
                && assignSpec == nil && !unassign && early == nil && messaging == nil && subtasks.isEmpty
        }
    }

    /// The argument keys that need Private Reminders features on a create or update call.
    private static let privateArgumentKeys: Set<String> = [
        "tags", "set_tags", "remove_tags", "clear_tags", "links", "set_links", "flagged", "urgent",
        "section", "section_id", "new_section", "no_section", "smart_list", "smart_list_id", "subtasks",
        "assign", "unassign", "early_reminder", "messaging_contact", "clear_messaging_contact", "grocery",
    ]

    private static func hasPrivateArguments(_ arguments: [String: Value]) -> Bool {
        arguments.keys.contains { privateArgumentKeys.contains($0) && arguments[$0] != .null }
    }

    private static func fieldBool(_ value: Value?, name: String) throws -> Bool? {
        switch value {
        case nil, .null: return nil
        case .bool(let flag): return flag
        default:
            throw RemindersInputError(code: "invalid_\(name)", message: "\(name) must be true or false.")
        }
    }

    private static func fieldStrings(_ value: Value?, name: String, maxCount: Int) throws -> [String] {
        switch value {
        case nil, .null: return []
        case .array(let items):
            guard items.count <= maxCount else {
                throw RemindersInputError(
                    code: "invalid_\(name)",
                    message: "\(name) takes at most \(maxCount) entries."
                )
            }
            return try items.map { item in
                guard case .string(let text) = item else {
                    throw RemindersInputError(
                        code: "invalid_\(name)",
                        message: "\(name) must be an array of strings."
                    )
                }
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        default:
            throw RemindersInputError(code: "invalid_\(name)", message: "\(name) must be an array of strings.")
        }
    }

    /// Synced tags as ReminderKit stores them: cleaned, deduped ignoring case, at most 50.
    private static func cleanedTags(_ values: [String]) throws -> [String] {
        guard values.count <= 50 else {
            throw RemindersInputError(code: "invalid_tags", message: "tags takes at most 50 entries.")
        }
        var out: [String] = []
        var seen = Set<String>()
        for value in values {
            let tag = try RemindersPrivate.cleanTag(value)
            if seen.insert(tag.lowercased()).inserted { out.append(tag) }
        }
        return out
    }

    private static func validatedLinks(
        _ values: [String],
        resolver: (String) async -> [String]?
    ) async throws -> [String] {
        var out: [String] = []
        for value in values {
            let link = try RemindersPrivate.validatedLink(value)
            try await RemindersPrivate.verifyResolution(of: link, resolver: resolver)
            if !out.contains(link) { out.append(link) }
        }
        return out
    }

    /// Folds the alarm and location sugar arguments into `alarms` (create) or `location_alarm` (update).
    /// Runs before validation reads anything, so a conflict changes nothing.
    static func applyingAlarmSugar(
        _ arguments: [String: Value],
        isUpdate: Bool
    ) throws -> [String: Value] {
        var out = arguments
        if let alarm = out["alarm"] {
            guard out["alarms"] == nil else {
                throw RemindersInputError(
                    code: "invalid_arguments",
                    message: "Pass alarm or alarms, not both."
                )
            }
            out["alarms"] = .array([alarm])
            out.removeValue(forKey: "alarm")
        }
        let locationKeys = ["location_address", "location_title", "latitude", "longitude", "radius", "proximity"]
        guard locationKeys.contains(where: { out[$0] != nil }) else { return out }
        if out["alarms"] != nil || out["location_alarm"] != nil {
            throw RemindersInputError(
                code: "invalid_arguments",
                message:
                    "Pass location fields or alarms, not both. The location fields replace only the location alarms."
            )
        }
        func number(_ key: String) throws -> Double? {
            switch out[key] {
            case nil, .null: return nil
            case .int(let value): return Double(value)
            case .double(let value): return value
            default:
                throw RemindersInputError(code: "invalid_\(key)", message: "\(key) must be a number.")
            }
        }
        let address: String? = {
            guard case .string(let text) = out["location_address"] else { return nil }
            return text
        }()
        if out["location_address"] != nil, address == nil {
            throw RemindersInputError(
                code: "invalid_location_address",
                message: "location_address must be a string."
            )
        }
        let latitude = try number("latitude")
        let longitude = try number("longitude")
        if (latitude == nil) != (longitude == nil) {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass latitude and longitude together."
            )
        }
        if address != nil, latitude != nil {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass location_address or latitude and longitude, not both."
            )
        }
        guard address != nil || latitude != nil else {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass location_address, or latitude and longitude, for a location alarm."
            )
        }
        if let latitude, !(-90 ... 90).contains(latitude) {
            throw RemindersInputError(code: "invalid_latitude", message: "latitude must be between -90 and 90.")
        }
        if let longitude, !(-180 ... 180).contains(longitude) {
            throw RemindersInputError(code: "invalid_longitude", message: "longitude must be between -180 and 180.")
        }
        if let radius = try number("radius"), !(1 ... 100_000).contains(radius) {
            throw RemindersInputError(
                code: "invalid_radius",
                message: "radius must be between 1 and 100000 meters."
            )
        }
        var alarm: [String: Value] = ["type": .string("proximity")]
        if let address {
            alarm["address"] = .string(address)
        } else {
            alarm["latitude"] = .double(latitude!)
            alarm["longitude"] = .double(longitude!)
        }
        if case .string(let title) = out["location_title"] {
            alarm["locationTitle"] = .string(title)
        } else if out["location_title"] == nil, address == nil {
            alarm["locationTitle"] = .string("Location")
        }
        if let radius = try number("radius") { alarm["radius"] = .double(radius) }
        if case .string(let proximity) = out["proximity"] {
            alarm["proximity"] = .string(proximity)
        }
        for key in locationKeys { out.removeValue(forKey: key) }
        if isUpdate {
            out["location_alarm"] = .object(alarm)
        } else {
            out["alarms"] = .array([.object(alarm)])
        }
        return out
    }

    /// Parses and validates the private fields of one create or update call. Section and smart-list
    /// targets are resolved with read-only bridge calls, and messaging names with Contacts, all before
    /// anything is saved. `listID` is the reminder's (or its move destination's) list;
    /// `reminderID` is set on update, for reading the tags an add or remove builds on.
    func parsePrivateFields(
        _ arguments: [String: Value],
        isUpdate: Bool,
        reminderID: String?,
        listID: String?,
        performer: (RemindersPrivate.Request) async throws -> [String: Any] = {
            try await RemindersPrivate.perform($0)
        },
        resolver: (String) async -> [String]? = { await RemindersPrivate.resolveAddresses($0) },
        messagingLookup: RemindersPrivate.MessagingLookup = RemindersPrivate.defaultMessagingLookup
    ) async throws -> PrivateFields {
        var fields = PrivateFields()

        // Tags: create sets them; update adds, sets, removes, or clears (one mode only).
        let addTags = try Self.fieldStrings(arguments["tags"], name: "tags", maxCount: 50)
        let setTags = try Self.fieldStrings(arguments["set_tags"], name: "set_tags", maxCount: 50)
        let removeTags = try Self.fieldStrings(arguments["remove_tags"], name: "remove_tags", maxCount: 50)
        let clearTags = try Self.fieldBool(arguments["clear_tags"], name: "clear_tags") ?? false
        let hasAdd = arguments["tags"] != nil && arguments["tags"] != .null
        let replaceModes = [
            arguments["set_tags"] != nil && arguments["set_tags"] != .null,
            arguments["remove_tags"] != nil && arguments["remove_tags"] != .null,
            clearTags,
        ].filter { $0 }.count
        if hasAdd, replaceModes > 0 {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass tags alone, or one of set_tags, remove_tags, or clear_tags."
            )
        }
        if replaceModes > 1 {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass only one of set_tags, remove_tags, or clear_tags."
            )
        }
        if !isUpdate {
            if hasAdd { fields.tagsSet = try Self.cleanedTags(addTags) }
        } else if arguments["set_tags"] != nil && arguments["set_tags"] != .null {
            let cleaned = try Self.cleanedTags(setTags)
            guard !cleaned.isEmpty else {
                throw RemindersInputError(
                    code: "invalid_arguments",
                    message: "set_tags needs at least one tag. Use clear_tags to remove them all."
                )
            }
            fields.tagsSet = cleaned
        } else if clearTags {
            fields.tagsSet = []
        } else if hasAdd || (!removeTags.isEmpty) {
            // Add and remove build on the tags the reminder has now.
            var current: [String] = []
            if let reminderID {
                let found = await RemindersPrivate.details(
                    ids: [reminderID],
                    fields: ["tags"],
                    performer: performer
                )
                current = found.rows?[reminderID.lowercased()]?.tags ?? []
            }
            if hasAdd {
                var merged = current
                for tag in try Self.cleanedTags(addTags)
                where !merged.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                    merged.append(tag)
                }
                fields.tagsSet = merged
            } else {
                let dropping = Set(try Self.cleanedTags(removeTags).map { $0.lowercased() })
                fields.tagsSet = current.filter { !dropping.contains($0.lowercased()) }
            }
        }

        // Links: `links` adds; `set_links` (update) replaces every rich link.
        var linksAdd = try await Self.validatedLinks(
            try Self.fieldStrings(arguments["links"], name: "links", maxCount: 50),
            resolver: resolver
        )
        if isUpdate, arguments["set_links"] != nil, arguments["set_links"] != .null {
            if arguments["url"] != nil, arguments["url"] != .null {
                throw RemindersInputError(
                    code: "invalid_arguments",
                    message: "Pass url or set_links, not both."
                )
            }
            fields.linksSet = try await Self.validatedLinks(
                try Self.fieldStrings(arguments["set_links"], name: "set_links", maxCount: 50),
                resolver: resolver
            )
            linksAdd = []
        }
        // A url with Private Reminders features on also becomes a rich link, beside the EventKit field.
        if fields.linksSet == nil, case .string(let url) = arguments["url"] {
            let rich = try RemindersPrivate.validatedLink(url)
            try await RemindersPrivate.verifyResolution(of: rich, resolver: resolver)
            if !linksAdd.contains(rich) { linksAdd.append(rich) }
        }
        if !linksAdd.isEmpty { fields.linksAdd = linksAdd }

        fields.flagged = try Self.fieldBool(arguments["flagged"], name: "flagged")
        fields.urgent = try Self.fieldBool(arguments["urgent"], name: "urgent")

        // Sections, in the reminder's list or in a custom smart list.
        let noSection = try Self.fieldBool(arguments["no_section"], name: "no_section") ?? false
        let sectionGiven = [
            arguments["section"] != nil, arguments["section_id"] != nil,
            arguments["new_section"] != nil, noSection,
        ].filter { $0 }.count
        if sectionGiven > 1 {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass only one of section, section_id, new_section, or no_section."
            )
        }
        let smartName = try arguments.string("smart_list")
        let smartID = try arguments.string("smart_list_id")
        if smartName != nil, smartID != nil {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass smart_list or smart_list_id, not both."
            )
        }
        if sectionGiven > 0 || smartName != nil || smartID != nil {
            fields.smartListID = try await self.resolveSmartList(
                name: smartName,
                id: smartID,
                performer: performer
            )
            try await self.resolveSection(
                arguments,
                into: &fields,
                listID: listID,
                performer: performer
            )
        }

        // Assignment.
        if isUpdate, try Self.fieldBool(arguments["unassign"], name: "unassign") == true,
            arguments["assign"] != nil
        {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass assign or unassign, not both."
            )
        }
        if isUpdate, try Self.fieldBool(arguments["unassign"], name: "unassign") == true {
            fields.unassign = true
        }
        if let assign = try arguments.string("assign") {
            guard assign.count <= 512 else {
                throw RemindersInputError(code: "invalid_assign", message: "assign must be at most 512 characters.")
            }
            let phoneCharacters = CharacterSet(charactersIn: "0123456789+-(). ")
            let looksLikePhone =
                assign.count >= 7 && assign.unicodeScalars.allSatisfy { phoneCharacters.contains($0) }
                && assign.filter(\.isNumber).count >= 7
            if UUID(uuidString: assign) != nil {
                fields.assignSpec = ["sharee_id": assign]
            } else if assign.contains("@") || looksLikePhone {
                fields.assignSpec = ["address": try RemindersPrivate.shareAddress(assign)]
            } else {
                fields.assignSpec = ["name": assign]
            }
        }

        // Early reminder.
        if let raw = try arguments.string("early_reminder") {
            guard let spec = RemindersRecord.parseEarly(raw) else {
                throw RemindersInputError(
                    code: "invalid_early_reminder",
                    message: "early_reminder must be like 15m, 1h, 2d, 1w, 1mo, or clear."
                )
            }
            fields.early = spec
        }

        // Messaging contact.
        let clearMessaging =
            try Self.fieldBool(arguments["clear_messaging_contact"], name: "clear_messaging_contact") ?? false
        if clearMessaging, arguments["messaging_contact"] != nil, arguments["messaging_contact"] != .null {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass messaging_contact or clear_messaging_contact, not both."
            )
        }
        if clearMessaging {
            fields.messaging = ([], [])
        } else if arguments["messaging_contact"] != nil, arguments["messaging_contact"] != .null {
            let values = try Self.fieldStrings(arguments["messaging_contact"], name: "messaging_contact", maxCount: 10)
            let classified = try RemindersPrivate.classifyMessaging(values)
            let resolved = try RemindersPrivate.resolveMessaging(
                names: classified.names,
                lookup: messagingLookup
            )
            var phones = classified.phones
            var emails = classified.emails
            for phone in resolved.phones where !phones.contains(phone) { phones.append(phone) }
            for email in resolved.emails
            where !emails.contains(where: { $0.caseInsensitiveCompare(email) == .orderedSame }) {
                emails.append(email)
            }
            guard !phones.isEmpty || !emails.isEmpty else {
                throw RemindersInputError(
                    code: "invalid_messaging_contact",
                    message: "Messaging contacts need at least one phone number or email address."
                )
            }
            fields.messaging = (phones, emails)
        }

        fields.grocery = try Self.fieldBool(arguments["grocery"], name: "grocery") ?? false

        // Subtasks.
        if arguments["subtasks"] != nil, arguments["subtasks"] != .null {
            fields.subtasks = try await Self.parseSubtasks(arguments["subtasks"], resolver: resolver)
        }
        return fields
    }

    /// Resolves a smart_list name or id to a custom smart list's identifier, with read-only bridge calls.
    private func resolveSmartList(
        name: String?,
        id: String?,
        performer: (RemindersPrivate.Request) async throws -> [String: Any]
    ) async throws -> String? {
        if let id {
            guard UUID(uuidString: id) != nil else {
                throw RemindersInputError(
                    code: "invalid_smart_list_id",
                    message: "smart_list_id must be a smart list identifier from reminders_smart_lists."
                )
            }
            return id
        }
        guard let name else { return nil }
        let reply = try await performer(
            RemindersPrivate.Request(action: "smart_lists", args: ["mode": "list"])
        )
        let rows =
            (reply["smartLists"] as? [[String: Any]])
            ?? (reply["lists"] as? [[String: Any]])
            ?? (reply["items"] as? [[String: Any]])
            ?? []
        let named = rows.filter {
            (($0["name"] as? String) ?? "").caseInsensitiveCompare(name) == .orderedSame
        }
        guard let only = named.first, named.count == 1, let found = only["id"] as? String else {
            throw RemindersInputError(
                code: named.isEmpty ? "not_found" : "ambiguous_smart_list",
                message: named.isEmpty
                    ? "No custom smart list named \"\(name)\". reminders_smart_lists lists them."
                    : "More than one custom smart list is named \"\(name)\". Pass smart_list_id."
            )
        }
        return found
    }

    /// Resolves the section choice of one call into `fields`, checking it exists where the
    /// bridge can list sections. Smart-list sections are named by identifier here: Reminders
    /// exposes no name enumeration for them, so a name needs the smart list's detail to resolve.
    private func resolveSection(
        _ arguments: [String: Value],
        into fields: inout PrivateFields,
        listID: String?,
        performer: (RemindersPrivate.Request) async throws -> [String: Any]
    ) async throws {
        if try Self.fieldBool(arguments["no_section"], name: "no_section") == true {
            fields.sectionMode = "none"
            return
        }
        let name = try arguments.string("section")
        let id = try arguments.string("section_id")
        let newName = try arguments.string("new_section")
        if let newName {
            guard !newName.isEmpty, newName.count <= 512 else {
                throw RemindersInputError(
                    code: "invalid_new_section",
                    message: "new_section must be a section name of at most 512 characters."
                )
            }
            fields.sectionMode = "new"
            fields.newSectionName = newName
            if fields.smartListID != nil {
                // Creating a smart-list section needs the existing order; without it, refuse
                // rather than risk losing the order Reminders already has.
                fields.smartSectionIDs = try await self.smartSectionIDs(
                    fields.smartListID!,
                    performer: performer
                )
                guard fields.smartSectionIDs != nil else {
                    throw RemindersInputError(
                        code: "smart_sections_unavailable",
                        message:
                            "The smart list's sections could not be read, so a new section cannot be added safely. Pass section_id to use an existing section."
                    )
                }
            }
            return
        }
        guard name != nil || id != nil else { return }
        fields.sectionMode = "assign"
        fields.sectionName = name
        if let id {
            guard UUID(uuidString: id) != nil else {
                throw RemindersInputError(
                    code: "invalid_section_id",
                    message: "section_id must be a section identifier from reminders_sections or reminders_smart_lists."
                )
            }
            fields.sectionID = id
        }
        if fields.smartListID != nil {
            if fields.sectionID == nil {
                // No name enumeration for smart sections: resolve through the detail when it lists them.
                let sections = try await self.smartSections(fields.smartListID!, performer: performer) ?? []
                let named = sections.filter {
                    (($0["name"] as? String) ?? "").caseInsensitiveCompare(name ?? "") == .orderedSame
                }
                guard let found = named.first, named.count == 1, let sectionID = found["id"] as? String else {
                    throw RemindersInputError(
                        code: named.isEmpty ? "section_not_found" : "ambiguous_section",
                        message: "Pass section_id for a section of a smart list, from reminders_smart_lists."
                    )
                }
                fields.sectionID = sectionID
            }
            return
        }
        guard let listID else {
            throw RemindersInputError(
                code: "missing_list",
                message: "A section needs the reminder's list. Pass list or list_id."
            )
        }
        let reply = try await performer(
            RemindersPrivate.Request(action: "sections", args: ["mode": "list", "list_id": listID])
        )
        let sections = (reply["sections"] as? [[String: Any]]) ?? []
        if let sectionID = fields.sectionID {
            guard sections.contains(where: { ($0["id"] as? String) == sectionID }) else {
                throw RemindersInputError(
                    code: "section_not_found",
                    message: "No section with that identifier is in the reminder's list. reminders_sections lists them."
                )
            }
        } else if let name {
            let named = sections.filter {
                (($0["name"] as? String) ?? "").caseInsensitiveCompare(name) == .orderedSame
            }
            guard let found = named.first, named.count == 1, let sectionID = found["id"] as? String else {
                throw RemindersInputError(
                    code: named.isEmpty ? "section_not_found" : "ambiguous_section",
                    message: named.isEmpty
                        ? "No section named \"\(name)\" is in the reminder's list. reminders_sections lists them."
                        : "More than one section is named \"\(name)\". Pass section_id."
                )
            }
            fields.sectionID = sectionID
        }
    }

    private func smartSections(
        _ smartListID: String,
        performer: (RemindersPrivate.Request) async throws -> [String: Any]
    ) async throws -> [[String: Any]]? {
        let reply = try await performer(
            RemindersPrivate.Request(action: "smart_lists", args: ["mode": "get", "id": smartListID])
        )
        let detail = (reply["smartList"] as? [String: Any]) ?? reply
        return detail["sections"] as? [[String: Any]]
    }

    private func smartSectionIDs(
        _ smartListID: String,
        performer: (RemindersPrivate.Request) async throws -> [String: Any]
    ) async throws -> [String]? {
        guard let sections = try await smartSections(smartListID, performer: performer) else { return nil }
        return sections.compactMap { $0["id"] as? String }
    }

    /// Parses subtask objects. Unknown keys are refused;
    /// a nested `subtasks` key is refused too: Reminders allows one level.
    private static func parseSubtasks(
        _ value: Value?,
        resolver: (String) async -> [String]?
    ) async throws -> [SubtaskFields] {
        guard case .array(let items) = value else {
            throw RemindersInputError(code: "invalid_subtasks", message: "subtasks must be an array of objects.")
        }
        guard items.count <= 20 else {
            throw RemindersInputError(code: "invalid_subtasks", message: "subtasks takes at most 20 entries.")
        }
        let allowed: Set<String> = [
            "title", "notes", "due", "start", "priority", "alarms", "recurrence", "url",
            "tags", "links", "flagged", "urgent", "early_reminder",
        ]
        var out: [SubtaskFields] = []
        for item in items {
            guard case .object(let object) = item else {
                throw RemindersInputError(
                    code: "invalid_subtasks",
                    message: "Each subtask must be an object with a title."
                )
            }
            if let unknown = object.keys.filter({ !allowed.contains($0) }).sorted().first {
                throw RemindersInputError(
                    code: "invalid_subtask",
                    message: "Unknown subtask property \"\(unknown)\". Subtasks cannot have subtasks of their own."
                )
            }
            guard case .string(let rawTitle) = object["title"] else {
                throw RemindersInputError(code: "invalid_subtask", message: "Each subtask needs a title.")
            }
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.count <= 1024 else {
                throw RemindersInputError(
                    code: "invalid_subtask",
                    message: "Each subtask title must be a non-empty string."
                )
            }
            var ek: [String: Value] = ["title": .string(title)]
            for key in ["notes", "due", "start", "priority", "alarms", "recurrence", "url"] {
                if let field = object[key] { ek[key] = field }
            }
            // Validate the EventKit fields now, before the parent is saved.
            _ = try Self.stringChange(ek["notes"], description: "notes")
            _ = try Self.dueChange(ek["due"], calendar: localCalendar)
            _ = try Self.dateComponentsChange(ek["start"], description: "start", calendar: localCalendar)
            _ = try Self.priorityChange(ek["priority"])
            _ = try Self.urlChange(ek["url"])
            if case .array(let alarms) = ek["alarms"] {
                for alarm in alarms { _ = try Self.parsedAlarm(from: alarm) }
            }
            var subtask = SubtaskFields(title: title, ekArguments: ek)
            if object["tags"] != nil {
                subtask.tags = try Self.cleanedTags(
                    try Self.fieldStrings(object["tags"], name: "tags", maxCount: 50)
                )
            }
            if object["links"] != nil {
                subtask.links = try await Self.validatedLinks(
                    try Self.fieldStrings(object["links"], name: "links", maxCount: 50),
                    resolver: resolver
                )
            }
            subtask.flagged = try Self.fieldBool(object["flagged"], name: "flagged")
            subtask.urgent = try Self.fieldBool(object["urgent"], name: "urgent")
            if let raw = try object.string("early_reminder") {
                guard let spec = RemindersRecord.parseEarly(raw) else {
                    throw RemindersInputError(
                        code: "invalid_early_reminder",
                        message: "early_reminder must be like 15m, 1h, 2d, 1w, 1mo, or clear."
                    )
                }
                // An early reminder needs the subtask's due date (bridge enforces it too).
                if case .set = spec, ek["due"] == nil || ek["due"] == .null {
                    throw RemindersInputError(
                        code: "early_reminder_requires_due_date",
                        message: "A subtask with an early reminder needs a due date."
                    )
                }
                subtask.early = spec
            }
            out.append(subtask)
        }
        return out
    }

    /// The bridge arguments for one `reminder.fields` save from parsed private fields.
    private static func fieldsBridgeArguments(
        _ fields: PrivateFields,
        identifier: String
    ) -> [String: Any] {
        var args: [String: Any] = ["id": identifier]
        if let tagsSet = fields.tagsSet { args["tagsSet"] = tagsSet }
        if let linksSet = fields.linksSet { args["linksSet"] = linksSet }
        if let linksAdd = fields.linksAdd { args["linksAdd"] = linksAdd }
        if let flagged = fields.flagged { args["flagged"] = flagged }
        if let urgent = fields.urgent { args["urgent"] = urgent }
        if let sectionMode = fields.sectionMode {
            args["sectionMode"] = sectionMode
            if let sectionName = fields.sectionName { args["sectionName"] = sectionName }
            if let sectionID = fields.sectionID { args["sectionID"] = sectionID }
            if let newSectionName = fields.newSectionName { args["newSectionName"] = newSectionName }
            if let smartListID = fields.smartListID { args["smartListID"] = smartListID }
            if let smartSectionIDs = fields.smartSectionIDs { args["existingSectionIDs"] = smartSectionIDs }
        }
        if let assignSpec = fields.assignSpec { args["assign"] = assignSpec }
        if fields.unassign { args["unassign"] = true }
        if let early = fields.early {
            switch early {
            case .clear: args["earlyClear"] = true
            case .set(let unitCode, let count):
                args["early"] = ["unit": unitCode, "count": count]
            }
        }
        if let messaging = fields.messaging {
            args["messaging"] = ["phones": messaging.phones, "emails": messaging.emails]
        }
        return args
    }

    /// A subtask's private fields as `reminder.fields` arguments.
    private static func subtaskBridgeArguments(
        _ subtask: SubtaskFields,
        identifier: String
    ) -> [String: Any] {
        var args: [String: Any] = ["id": identifier]
        if let tags = subtask.tags { args["tagsSet"] = tags }
        if let links = subtask.links { args["linksAdd"] = links }
        if let flagged = subtask.flagged { args["flagged"] = flagged }
        if let urgent = subtask.urgent { args["urgent"] = urgent }
        if let early = subtask.early {
            switch early {
            case .clear: args["earlyClear"] = true
            case .set(let unitCode, let count):
                args["early"] = ["unit": unitCode, "count": count]
            }
        }
        return args
    }

    /// Applies parsed private fields to a saved reminder in one bridge save.
    /// Throws the bridge's error; the caller reports it as a partial result.
    private func applyPrivateFields(_ fields: PrivateFields, to identifier: String) async throws -> [String: Any] {
        try await RemindersPrivate.run(
            tool: RemindersPrivate.fieldsTool,
            arguments: Self.fieldsBridgeArguments(fields, identifier: identifier),
            listGate: .open
        )
    }

    /// Merges the bridge save's record fields into a payload and names any field that
    /// did not read back as asked for.
    private static func mergingBridgeRecord(
        into payload: Value,
        result: [String: Any]
    ) -> (value: Value, failed: [String]) {
        guard case .object(var fields) = payload else { return (payload, []) }
        if let record = result["record"] as? [String: Any],
            let recordValue = try? Value(jsonObject: record),
            case .object(let recordFields) = recordValue
        {
            for key in [
                "tags", "links", "flagged", "urgent", "section", "assignment", "earlyReminder", "earlyReminders",
                "messagingContact", "attachments",
            ] {
                if let value = recordFields[key] { fields[key] = value }
            }
        }
        let requested = result["fields"] as? [String: Bool] ?? [:]
        let failed = requested.filter { !$0.value }.map(\.key).sorted()
        return (.object(fields), failed)
    }

    /// A payload with the partial-failure note the engine reports: what failed, the error,
    /// and the identifier to finish the change on, never a re-create.
    private static func withPartial(
        _ payload: Value,
        failed: String,
        error: String,
        completed: [String]
    ) -> Value {
        guard case .object(var fields) = payload else { return payload }
        fields["partial"] = .object([
            "failed": .string(failed),
            "error": .string(error),
            "completed": .array(completed.map { .string($0) }),
        ])
        return .object(fields)
    }

    /// Creates subtasks under a saved parent: titles first in one bridge save, then each
    /// subtask's EventKit fields and private fields. Stops at the first failure and reports it.
    private func applySubtasks(
        _ specs: [SubtaskFields],
        parentID: String
    ) async throws -> (applied: Int, partial: [String: Any]?) {
        guard !specs.isEmpty else { return (0, nil) }
        let created = try await RemindersPrivate.run(
            tool: RemindersPrivate.subtaskCreateTool,
            arguments: ["parent_id": parentID, "titles": specs.map(\.title)],
            listGate: .open
        )
        let children = created["subtasks"] as? [[String: Any]] ?? []
        var completed: [String] = []
        for (index, spec) in specs.enumerated() {
            guard index < children.count, let childID = children[index]["id"] as? String else {
                return (
                    completed.count,
                    [
                        "failed": "subtask:\(spec.title)",
                        "error": "The subtask was not created under the reminder.",
                        "completed": completed,
                    ]
                )
            }
            do {
                guard let child = eventStore.calendarItem(withIdentifier: childID) as? EKReminder else {
                    throw RemindersInputError(
                        code: "not_found",
                        message: "The new subtask could not be read back."
                    )
                }
                try await apply(spec.ekArguments, to: child)
                do {
                    try eventStore.save(child, commit: true)
                } catch {
                    child.rollback()
                    throw error
                }
                if spec.hasPrivate {
                    _ = try await RemindersPrivate.run(
                        tool: RemindersPrivate.fieldsTool,
                        arguments: Self.subtaskBridgeArguments(spec, identifier: childID),
                        listGate: .open
                    )
                }
                completed.append(spec.title)
            } catch {
                let reason = (error as? RemindersInputError)?.message ?? "\(error)"
                return (
                    completed.count,
                    ["failed": "subtask:\(spec.title)", "error": reason, "completed": completed]
                )
            }
        }
        return (completed.count, nil)
    }

    /// Whether Reminders categorized the reminder as a grocery item within a few seconds.
    /// Reminders does this itself for Groceries lists, so no note is needed when it lands.
    private func groceryCategorized(_ identifier: String) async -> Bool {
        for attempt in 0 ..< 6 {
            if attempt > 0 {
                do {
                    try await Task.sleep(nanoseconds: 500_000_000)
                } catch {
                    return false
                }
            }
            if Task.isCancelled { return false }
            let found = await RemindersPrivate.details(ids: [identifier], fields: ["section"])
            if found.rows?[identifier.lowercased()]?.section != nil { return true }
        }
        return false
    }

    /// How many subtasks a reminder has, when ReminderKit can say.
    private func subtaskCount(of identifier: String) async -> Int {
        let found = await RemindersPrivate.details(ids: [identifier], fields: ["subtasks"])
        return found.rows?[identifier.lowercased()]?.subtaskIds?.count ?? 0
    }

    /// The fields a clone move compares, as text lines: what ReminderKit and EventKit
    /// agree the reminder is. Recurrence, alarms, tags, attachments, section, and
    /// subtask order are not compared, as the engine does not compare them.
    private func snapshotLines(_ reminder: EKReminder) async -> [String] {
        var lines: [String] = []
        func text(_ value: Value?) -> String {
            switch value {
            case .string(let string): return string
            case .int(let int): return "\(int)"
            case .double(let double): return "\(double)"
            case .bool(let bool): return "\(bool)"
            case .null: return "null"
            default: return ""
            }
        }
        if case .object(let fields) = detail(for: reminder) {
            for key in ["title", "notes", "dueDate", "displayDate", "priority", "completedAt", "completed"] {
                lines.append("\(key)=\(text(fields[key]))")
            }
        }
        let found = await RemindersPrivate.details(
            ids: [reminder.calendarItemIdentifier],
            fields: ["flags", "links", "subtasks"]
        )
        if let details = found.rows?[reminder.calendarItemIdentifier.lowercased()] {
            lines.append("flagged=\(details.flagged)")
            lines.append("urgent=\(details.urgent)")
            lines.append("links=\(details.links.sorted().joined(separator: ","))")
            for childID in details.subtaskIds ?? [] {
                if let child = eventStore.calendarItem(withIdentifier: childID) as? EKReminder {
                    lines.append("subtask=\(child.title ?? "")")
                }
            }
        }
        return lines
    }

    /// Parses the private fields of one create or update call, refusing them first while
    /// Private Reminders features is off, so nothing is read or changed for a refused call.
    func privateFieldsForWrite(
        _ arguments: [String: Value],
        isUpdate: Bool,
        reminderID: String?,
        listID: String?,
        defaults: UserDefaults = .standard
    ) async throws -> PrivateFields {
        if Self.hasPrivateArguments(arguments), !RemindersPrivate.isEnabled(defaults: defaults) {
            throw RemindersInputError(code: "private_disabled", message: RemindersPrivate.disabledMessage)
        }
        guard Self.hasPrivateArguments(arguments) || RemindersPrivate.isEnabled(defaults: defaults) else {
            return PrivateFields()
        }
        return try await parsePrivateFields(
            arguments,
            isUpdate: isUpdate,
            reminderID: reminderID,
            listID: listID
        )
    }

    /// Applies one saved reminder's private fields, subtasks, and grocery ask, merging each
    /// step into the payload. A failed step becomes the payload's partial note; the reminder stays.
    private func finishPrivateFields(
        _ fields: PrivateFields,
        reminder: EKReminder,
        into payload: Value
    ) async -> Value {
        var result = payload
        var completed: [String] = []
        let identifier = reminder.calendarItemIdentifier
        let compositeOnly = PrivateFields(
            tagsSet: fields.tagsSet,
            linksSet: fields.linksSet,
            linksAdd: fields.linksAdd,
            flagged: fields.flagged,
            urgent: fields.urgent,
            sectionMode: fields.sectionMode,
            sectionName: fields.sectionName,
            sectionID: fields.sectionID,
            newSectionName: fields.newSectionName,
            smartListID: fields.smartListID,
            smartSectionIDs: fields.smartSectionIDs,
            assignSpec: fields.assignSpec,
            unassign: fields.unassign,
            early: fields.early,
            messaging: fields.messaging
        )
        if compositeOnly.hasAny {
            do {
                let bridgeResult = try await applyPrivateFields(compositeOnly, to: identifier)
                let merged = Self.mergingBridgeRecord(into: result, result: bridgeResult)
                result = merged.value
                if !merged.failed.isEmpty {
                    return Self.withPartial(
                        result,
                        failed: merged.failed.joined(separator: ","),
                        error: "Some fields did not read back as asked for.",
                        completed: completed
                    )
                }
                completed.append("privateFields")
            } catch {
                let reason = (error as? RemindersInputError)?.message ?? "\(error)"
                return Self.withPartial(result, failed: "privateFields", error: reason, completed: completed)
            }
        }
        if !fields.subtasks.isEmpty {
            do {
                let applied = try await applySubtasks(fields.subtasks, parentID: identifier)
                if let partial = applied.partial {
                    let failed = partial["failed"] as? String ?? "subtasks"
                    let error = partial["error"] as? String ?? "A subtask could not be finished."
                    let done = (partial["completed"] as? [String] ?? []).map { "subtask:\($0)" }
                    return Self.withPartial(
                        result,
                        failed: failed,
                        error: error,
                        completed: completed + done
                    )
                }
                completed.append("subtasks")
            } catch {
                let reason = (error as? RemindersInputError)?.message ?? "\(error)"
                return Self.withPartial(result, failed: "subtasks", error: reason, completed: completed)
            }
        }
        if fields.grocery {
            if await groceryCategorized(identifier) {
                completed.append("grocery")
            } else {
                return Self.withPartial(
                    result,
                    failed: "grocery",
                    error: "Reminders did not categorize it as a grocery item. The reminder was kept as is.",
                    completed: completed
                )
            }
        }
        return result
    }

    /// Whether a destination list is shared with other people, when ReminderKit can say.
    private func destinationIsShared(_ calendar: EKCalendar) async -> Bool {
        guard RemindersPrivate.isEnabled(),
            let reply = try? await RemindersPrivate.perform(
                RemindersPrivate.Request(
                    action: "lists.info",
                    args: ["list_id": calendar.calendarIdentifier]
                )
            )
        else { return false }
        func isShared(_ dict: [String: Any]) -> Bool {
            if let sharing = dict["sharing"] as? [String: Any] {
                if let count = sharing["shareeCount"] as? Int, count > 0 { return true }
                if let shared = sharing["isShared"] as? Bool, shared { return true }
            }
            if let rowID = dict["id"] as? String,
                rowID.caseInsensitiveCompare(calendar.calendarIdentifier) == .orderedSame
            {
                if let count = dict["shareeCount"] as? Int, count > 0 { return true }
            }
            return false
        }
        if isShared(reply) { return true }
        for key in ["lists", "list"] {
            if let rows = reply[key] as? [[String: Any]], rows.contains(where: isShared) { return true }
            if let row = reply[key] as? [String: Any], isShared(row) { return true }
        }
        return false
    }

    /// Whether a list is a Groceries list, when ReminderKit can say (`nil` when it cannot).
    private func listIsGroceries(_ listID: String) async -> Bool? {
        guard RemindersPrivate.isEnabled(),
            let reply = try? await RemindersPrivate.perform(
                RemindersPrivate.Request(action: "lists.info", args: ["list_id": listID])
            )
        else { return nil }
        func flag(_ dict: [String: Any]) -> Bool? {
            if let listType = dict["listType"] as? String { return listType == "groceries" }
            if let grocery = dict["grocery"] as? [String: Any],
                let enabled = grocery["enabled"] as? NSNumber
            {
                return enabled.boolValue
            }
            return nil
        }
        if let rows = reply["lists"] as? [[String: Any]],
            let row = rows.first(where: {
                ($0["id"] as? String)?.caseInsensitiveCompare(listID) == .orderedSame
            }) ?? rows.first,
            let known = flag(row)
        {
            return known
        }
        if let row = reply["list"] as? [String: Any] { return flag(row) }
        return flag(reply)
    }

    /// Deletes a reminder through its own store, as `reminders_delete` does.
    private func deleteReminder(identifier: String) throws {
        let store = EKEventStore()
        guard let reminder = store.calendarItem(withIdentifier: identifier) as? EKReminder else { return }
        try store.remove(reminder, commit: true)
    }

    /// The expected modification time of `expected_modified_at`, or throws when it does not parse.
    private static func expectedModifiedAt(_ arguments: [String: Value]) throws -> Date? {
        switch arguments["expected_modified_at"] {
        case nil, .null: return nil
        case .string(let text):
            let parsed = try RemindersQuery.parseDue(text, calendar: localCalendar)
            return localCalendar.date(from: parsed.components)
        default:
            throw RemindersInputError(
                code: "invalid_expected_modified_at",
                message: "expected_modified_at must be an ISO 8601 date-time such as 2026-12-08T10:00:00Z."
            )
        }
    }

    // MARK: - Operation journal

    /// One call's place in the operation journal, when the client passed an operation_id.
    struct JournalContext {
        var operationID: String?
        var digest: String?
        /// The stored result of the same call, ready to return again.
        var replay: Value?
    }

    /// Looks a call up in the journal before anything changes. A replay comes back ready to return;
    /// a started-but-unfinished call and a reused operation_id with different arguments throw.
    private func journalContext(tool: String, arguments: [String: Value]) throws -> JournalContext {
        guard arguments["operation_id"] != nil else { return JournalContext() }
        guard case .string(let operationID) = arguments["operation_id"],
            RemindersJournal.operationIDValid(operationID)
        else {
            throw RemindersInputError(
                code: "invalid_operation_id",
                message: "operation_id must be 12 to 128 letters, digits, hyphens, or underscores."
            )
        }
        let digest = RemindersJournal.digest(
            tool: tool,
            arguments: try RemindersPrivateTools.plainArguments(arguments)
        )
        switch try RemindersJournal.lookup(operationID: operationID, digest: digest) {
        case .miss:
            return JournalContext(operationID: operationID, digest: digest)
        case .replay(let result):
            return JournalContext(
                operationID: operationID,
                digest: digest,
                replay: try Value(jsonObject: result)
            )
        case .uncertain:
            throw RemindersInputError(
                code: "operation_uncertain",
                message:
                    "This change was already started with the same operation_id. Read the result back, for example with reminders_get, before making another change."
            )
        case .conflict:
            throw RemindersInputError(
                code: "operation_conflict",
                message: "operation_id has already been used for a different change. Use a new operation_id."
            )
        }
    }

    /// Writes the journal entry before the change runs, so a crash or timeout replays as uncertain.
    /// Returns a stored replay value if a racing call with the same `operation_id` finished first.
    private func reserveJournal(_ context: JournalContext) throws -> Value? {
        guard let operationID = context.operationID, let digest = context.digest else { return nil }
        switch try RemindersJournal.reserveIfAbsent(operationID: operationID, digest: digest) {
        case .miss:
            return nil
        case .replay(let result):
            return try Value(jsonObject: result)
        case .conflict:
            throw RemindersInputError(
                code: "operation_conflict",
                message: "operation_id has already been used for a different change. Use a new operation_id."
            )
        case .uncertain:
            throw RemindersInputError(
                code: "operation_uncertain",
                message:
                    "This change was already started with the same operation_id. Read the result back, for example with reminders_get, before making another change."
            )
        }
    }

    /// Stores a finished call's result in the journal and returns it for the tool handler.
    private func journaledResult(_ context: JournalContext, _ result: Value) -> Value {
        finishJournal(context, result: result)
        return result
    }

    /// Stores a finished call's result in the journal for at-most-once replay.
    private func finishJournal(_ context: JournalContext, result: Value) {
        guard let operationID = context.operationID else { return }
        do {
            let data = try JSONEncoder().encode(result)
            guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            try RemindersJournal.store(operationID: operationID, result: dict)
        } catch {
            log.error(
                "Could not store reminders journal result for \(operationID, privacy: .private): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    // MARK: - Shared helpers for the views, search, and batch tools

    private func requireAccess() async throws {
        guard try await eventStore.requestFullAccessToReminders() else {
            log.error("Reminders access not authorized")
            throw NSError(
                domain: "RemindersError",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Reminders access not authorized"]
            )
        }
    }

    private func fetch(_ predicate: NSPredicate) async throws -> [EKReminder] {
        try Task.checkCancellation()
        final class FetchBox: @unchecked Sendable {
            private let lock = NSLock()
            private var token: Any?
            private var continuation: CheckedContinuation<[EKReminder], Error>?
            private var cancelled = false

            func start(
                _ continuation: CheckedContinuation<[EKReminder], Error>,
                store: EKEventStore,
                predicate: NSPredicate
            ) {
                let alreadyCancelled = lock.withLock { () -> Bool in
                    if cancelled { return true }
                    self.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let token = store.fetchReminders(matching: predicate) { [self] reminders in
                    self.finish(.success(reminders ?? []))
                }
                let shouldCancel = lock.withLock { () -> Bool in
                    if cancelled || self.continuation == nil { return true }
                    self.token = token
                    return false
                }
                if shouldCancel { store.cancelFetchRequest(token) }
            }

            func finish(_ result: Result<[EKReminder], Error>) {
                let continuation = lock.withLock { () -> CheckedContinuation<[EKReminder], Error>? in
                    let current = self.continuation
                    self.continuation = nil
                    self.token = nil
                    return current
                }
                continuation?.resume(with: result)
            }

            func cancel(store: EKEventStore) {
                let (token, continuation) = lock.withLock { () -> (Any?, CheckedContinuation<[EKReminder], Error>?) in
                    cancelled = true
                    let currentToken = self.token
                    let currentContinuation = self.continuation
                    self.token = nil
                    self.continuation = nil
                    return (currentToken, currentContinuation)
                }
                if let token { store.cancelFetchRequest(token) }
                continuation?.resume(throwing: CancellationError())
            }
        }
        let box = FetchBox()
        let store = self.eventStore
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.start(continuation, store: store, predicate: predicate)
            }
        } onCancel: {
            box.cancel(store: store)
        }
    }

    /// The lists named by `list` or `list_id`, or nil for every list.
    private func listFilter(_ arguments: [String: Value]) throws -> [EKCalendar]? {
        switch (arguments["list"], arguments["list_id"]) {
        case (nil, nil): return nil
        case (.some, .some):
            throw RemindersInputError(
                code: "list_conflict",
                message: "Pass list or list_id, not both."
            )
        case (.some(.string(let name)), nil): return [try list(named: name)]
        case (nil, .some(.string(let identifier))):
            return [try list(["identifier": .string(identifier)])]
        default:
            throw RemindersInputError(
                code: "invalid_list",
                message: "list and list_id must be strings."
            )
        }
    }

    private static func boolArgument(_ value: Value?, default defaultValue: Bool) throws -> Bool {
        switch value {
        case nil: return defaultValue
        case .bool(let bool): return bool
        default:
            throw RemindersInputError(code: "invalid_argument", message: "Expected a boolean.")
        }
    }

    private static func batchPlan(_ value: Value?) throws -> (unique: [String], duplicatesIgnored: [String]) {
        guard case .array(let values) = value else {
            throw RemindersInputError(
                code: "invalid_identifiers",
                message: "identifiers must be an array of 1 to 50 strings."
            )
        }
        let identifiers = try values.map { value -> String in
            guard case .string(let identifier) = value else {
                throw RemindersInputError(
                    code: "invalid_identifiers",
                    message: "identifiers must be an array of 1 to 50 strings."
                )
            }
            return identifier
        }
        let plan = try RemindersQuery.batchPlan(identifiers)
        return (plan.unique, plan.duplicatesIgnored)
    }

    private enum ViewKind {
        case today(includeOverdue: Bool)
        case upcoming(days: Int)
        case overdue
    }

    private func view(_ kind: ViewKind) async throws -> Value {
        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)
        let upperBound: Int
        switch kind {
        case .today, .overdue: upperBound = 1
        case .upcoming(let days): upperBound = days + 1
        }
        guard let end = calendar.date(byAdding: .day, value: upperBound, to: startOfToday) else {
            return .array([])
        }
        let lists = sharedLists()
        guard !lists.isEmpty else {
            return Value.object(["items": .array([]), "count": .int(0)])
        }
        // Over-fetch past the end of the window and decide each reminder's
        // view locally, so all-day and timed reminders follow the same rules.
        // A reminder shown at an alarm later than its due time is fetched with a day to spare.
        let fetchEnd = calendar.date(byAdding: .day, value: 1, to: end) ?? end
        let reminders = try await fetch(
            eventStore.predicateForIncompleteReminders(
                withDueDateStarting: nil,
                ending: fetchEnd,
                calendars: lists
            )
        )
        let placed = reminders.map {
            (
                reminder: $0,
                shown: RemindersRecord.shown(
                    due: $0.dueDateComponents,
                    absoluteAlarms: Self.absoluteAlarms($0),
                    calendar: calendar
                )
            )
        }
        let selected = placed.filter { entry in
            switch kind {
            case .today(let includeOverdue):
                return RemindersQuery.Views.isDueToday(entry.shown, now: now, calendar: calendar)
                    || (includeOverdue
                        && RemindersQuery.Views.isOverdue(entry.shown, now: now, calendar: calendar))
            case .upcoming(let days):
                return RemindersQuery.Views.isUpcoming(entry.shown, days: days, now: now, calendar: calendar)
            case .overdue:
                return RemindersQuery.Views.isOverdue(entry.shown, now: now, calendar: calendar)
            }
        }
        .sorted {
            RemindersRecord.viewOrder(
                ($0.shown, $0.reminder.calendarItemIdentifier),
                ($1.shown, $1.reminder.calendarItemIdentifier),
                calendar: calendar
            )
        }
        let records = try await completeRecords(selected.map(\.reminder))
        return Self.withNote(
            Value.object(["items": .array(records.items), "count": .int(selected.count)]),
            records.note
        )
    }

    /// The flagged or urgent reminders in the lists that clients may see, complete records, by due date.
    /// Both need ReminderKit, so they refuse while Private Reminders features is off.
    private func flaggedView(urgent: Bool) async throws -> Value {
        try await requireAccess()
        let ids = try await RemindersPrivate.flaggedIDs(urgent: urgent)
        let shared = Set(sharedLists().map(\.calendarIdentifier))
        var seen = Set<String>()
        var reminders: [EKReminder] = []
        for id in ids where seen.insert(id.lowercased()).inserted {
            guard let reminder = eventStore.calendarItem(withIdentifier: id) as? EKReminder,
                !reminder.isCompleted, let list = reminder.calendar, shared.contains(list.calendarIdentifier)
            else { continue }
            reminders.append(reminder)
        }
        let calendar = Calendar.current
        reminders.sort {
            RemindersRecord.flaggedOrder(
                ($0.dueDateComponents, $0.calendarItemIdentifier),
                ($1.dueDateComponents, $1.calendarItemIdentifier),
                calendar: calendar
            )
        }
        let records = try await completeRecords(reminders)
        return Self.withNote(
            Value.object(["items": .array(records.items), "count": .int(reminders.count)]),
            records.note
        )
    }

    /// Every reminder in the lists clients may see, with what ReminderKit adds, for filter evaluation.
    private func smartFilterRecords() async throws -> (
        rows: [(reminder: EKReminder, details: RemindersRecord.Details?)], note: String?
    ) {
        let lists = sharedLists()
        guard !lists.isEmpty else { return ([], nil) }
        let reminders = try await fetch(eventStore.predicateForReminders(in: lists))
        let fetched = await RemindersPrivate.details(ids: reminders.map(\.calendarItemIdentifier))
        let rows = reminders.map {
            (reminder: $0, details: fetched.rows?[$0.calendarItemIdentifier.lowercased()])
        }
        return (rows, fetched.note)
    }

    private static func smartRecord(
        for reminder: EKReminder,
        details: RemindersRecord.Details?
    ) -> RemindersSmartFilter.Record {
        let listID = reminder.calendar?.calendarIdentifier
        let alarms = (reminder.alarms ?? []).compactMap { alarm -> RemindersSmartFilter.LocationAlarm? in
            guard let location = alarm.structuredLocation else { return nil }
            let proximity: String? =
                switch alarm.proximity {
                case .enter: "arriving"
                case .leave: "leaving"
                default: nil
                }
            return RemindersSmartFilter.LocationAlarm(
                latitude: location.geoLocation?.coordinate.latitude,
                longitude: location.geoLocation?.coordinate.longitude,
                proximity: proximity
            )
        }
        return RemindersSmartFilter.Record(
            id: reminder.calendarItemIdentifier,
            title: reminder.title ?? "",
            notes: reminder.notes,
            completed: reminder.isCompleted,
            flagged: details?.flagged ?? false,
            urgent: details?.urgent ?? false,
            priority: reminder.priority,
            tags: details?.tags ?? [],
            links: details?.links ?? [],
            listID: listID,
            sectionID: details?.section?.id,
            parentID: details?.parentId,
            hasSubtasks: !(details?.subtaskIds?.isEmpty ?? true),
            due: reminder.dueDateComponents,
            start: reminder.startDateComponents,
            url: reminder.url?.absoluteString,
            isAllDay: reminder.dueDateComponents != nil && reminder.dueDateComponents?.hour == nil,
            listUUID: listID,
            listName: reminder.calendar?.title,
            display: RemindersRecord.displayComponents(
                due: reminder.dueDateComponents,
                absoluteAlarms: Self.absoluteAlarms(reminder),
                calendar: .current
            ),
            alarms: alarms
        )
    }

    /// The reminders a custom smart list matches, as complete records, by due date, in pages.
    /// The filter is evaluated over the visible reminders (there is no ReminderKit contents read).
    private func smartListItems(_ arguments: [String: Value]) async throws -> Value {
        try Self.rejectUnknownKeys(
            arguments,
            allowed: ["smart_list", "smart_list_id", "limit", "offset"]
        )
        let name = try arguments.string("smart_list")
        let identifier = try arguments.string("smart_list_id")
        if (name == nil) == (identifier == nil) {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass exactly one of smart_list or smart_list_id."
            )
        }
        if let identifier, UUID(uuidString: identifier) == nil {
            throw RemindersInputError(
                code: "invalid_smart_list_id",
                message: "smart_list_id must be a smart list identifier from reminders_smart_lists."
            )
        }
        let limit = try arguments.integer("limit") ?? 100
        guard (1 ... 500).contains(limit) else {
            throw RemindersInputError(code: "invalid_limit", message: "limit must be from 1 to 500.")
        }
        let offset = try arguments.integer("offset") ?? 0
        guard offset >= 0 else {
            throw RemindersInputError(code: "invalid_offset", message: "offset must be 0 or more.")
        }
        try await requireAccess()

        var getArgs: [String: Any] = ["action": "get"]
        if let name { getArgs["smart_list"] = name }
        if let identifier { getArgs["smart_list_id"] = identifier }
        let detail = try await RemindersPrivate.run(
            tool: "reminders_smart_lists",
            arguments: getArgs
        )
        let smartList = (detail["smartList"] as? [String: Any]) ?? [:]
        guard let filter = smartList["filter"] as? [String: Any] else {
            throw RemindersInputError(
                code: "not_found",
                message: "That smart list has no readable filter, so its contents cannot be matched."
            )
        }
        try RemindersSmartFilter.validate(filter)

        let (rows, note) = try await smartFilterRecords()
        let now = Date()
        let calendar = Calendar.current
        // As in Reminders, completed reminders stay out unless the filter asks for them.
        let visible = (filter["completed"] as? Bool) == true ? rows : rows.filter { !$0.reminder.isCompleted }
        let matched = RemindersSmartFilter.matching(
            filter,
            records: visible.map { Self.smartRecord(for: $0.reminder, details: $0.details) },
            now: now,
            calendar: calendar
        )
        let byID = Dictionary(
            rows.map { ($0.reminder.calendarItemIdentifier, $0.reminder) },
            uniquingKeysWith: { first, _ in first }
        )
        let manualOrder =
            (detail["manualOrder"] as? [String])
            ?? (smartList["manualOrder"] as? [String])
            ?? []
        let ordered = RemindersRecord.smartListOrder(
            matched.compactMap { byID[$0.id] },
            manualOrder: manualOrder,
            id: { $0.calendarItemIdentifier },
            due: { $0.dueDateComponents },
            calendar: calendar
        )
        let page = RemindersQuery.page(ordered, limit: limit, offset: offset)
        let records = try await completeRecords(page.items, limit: page.items.count)
        return Self.withNote(
            Value.object([
                "smartListId": (smartList["id"] as? String).map { .string($0) } ?? .null,
                "items": .array(records.items),
                "count": .int(page.count),
                "total": .int(page.total),
                "offset": .int(page.offset),
                "limit": .int(page.limit),
                "hasMore": .bool(page.hasMore),
                "nextOffset": page.nextOffset.map { .int($0) } ?? .null,
            ]),
            note ?? records.note
        )
    }

    /// How many visible reminders a filter matches, with the first few complete records.
    private func smartFilterPreview(_ arguments: [String: Value]) async throws -> Value {
        try Self.rejectUnknownKeys(arguments, allowed: ["filter", "tags", "limit"])
        let limit = try arguments.integer("limit") ?? 20
        guard (1 ... 100).contains(limit) else {
            throw RemindersInputError(code: "invalid_limit", message: "limit must be from 1 to 100.")
        }
        let hasFilter = arguments["filter"] != nil && arguments["filter"] != .null
        let hasTags = arguments["tags"] != nil && arguments["tags"] != .null
        guard hasFilter != hasTags else {
            throw RemindersInputError(
                code: "invalid_arguments",
                message: "Pass exactly one of filter or tags."
            )
        }
        let filter: [String: Any]
        if hasTags {
            guard case .array(let items) = arguments["tags"] else {
                throw RemindersInputError(code: "invalid_tags", message: "tags must be an array of strings.")
            }
            let tags = try items.map { item -> String in
                guard case .string(let text) = item else {
                    throw RemindersInputError(code: "invalid_tags", message: "tags must be an array of strings.")
                }
                return text
            }
            guard !tags.isEmpty, tags.count <= 50 else {
                throw RemindersInputError(
                    code: "invalid_tags",
                    message: "tags takes 1 to 50 entries."
                )
            }
            filter = RemindersPrivate.tagFilter(tags)
        } else {
            guard let raw = try? RemindersPrivateTools.plainArguments(arguments)["filter"] as? [String: Any] else {
                throw RemindersInputError(
                    code: "invalid_filter",
                    message: "filter must be a JSON object in Reminders' smart-list filter format."
                )
            }
            filter = raw
        }
        try RemindersSmartFilter.validate(filter)
        try await requireAccess()

        let (rows, note) = try await smartFilterRecords()
        let now = Date()
        let calendar = Calendar.current
        // As in Reminders, completed reminders stay out unless the filter asks for them.
        let visible = (filter["completed"] as? Bool) == true ? rows : rows.filter { !$0.reminder.isCompleted }
        let matched = RemindersSmartFilter.matching(
            filter,
            records: visible.map { Self.smartRecord(for: $0.reminder, details: $0.details) },
            now: now,
            calendar: calendar
        )
        let byID = Dictionary(
            rows.map { ($0.reminder.calendarItemIdentifier, $0.reminder) },
            uniquingKeysWith: { first, _ in first }
        )
        let ordered =
            matched
            .compactMap { byID[$0.id] }
            .sorted {
                RemindersRecord.viewOrder(
                    ($0.dueDateComponents, $0.calendarItemIdentifier),
                    ($1.dueDateComponents, $1.calendarItemIdentifier),
                    calendar: calendar
                )
            }
        let records = try await completeRecords(Array(ordered.prefix(limit)), limit: limit)
        return Self.withNote(
            Value.object([
                "count": .int(matched.count),
                "items": .array(records.items),
            ]),
            note ?? records.note
        )
    }

    /// One CSV field: quoted when it holds a comma, quote, or newline, and guarded against
    /// spreadsheet formula injection with a leading apostrophe, as the engine's export does.
    private static func csvField(_ value: String) -> String {
        var text = value
        if let first = text.first, "=+-@\t\r".contains(first) { text = "'" + text }
        if text.contains(",") || text.contains("\"") || text.contains("\n") {
            return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return text
    }

    /// The lists an export or statistics call covers: one named list, or every shared list.
    private func scopedLists(_ arguments: [String: Value]) throws -> [EKCalendar] {
        if let listID = try arguments.string("list_id") {
            guard let list = eventStore.calendar(withIdentifier: listID) else {
                throw RemindersInputError(
                    code: "not_found",
                    message: "No reminder list with that identifier."
                )
            }
            try listSelectionStore.selection.require(list)
            return [list]
        }
        if let name = try arguments.string("list") {
            return [try list(named: name)]
        }
        return sharedLists()
    }

    /// Exports reminders as JSON or CSV text in the result. The JSON form is the file the
    /// engine's export writes, with native identifiers: an envelope naming the format, and
    /// flat rows (subtasks are rows with `parentID`, as the engine exports them).
    private func exportReminders(_ arguments: [String: Value]) async throws -> Value {
        try Self.rejectUnknownKeys(arguments, allowed: ["list", "list_id", "completed", "format"])
        let lists = try scopedLists(arguments)
        let includeCompleted = try arguments.bool("completed") ?? false
        let format = (try arguments.string("format"))?.lowercased() ?? "json"
        guard format == "json" || format == "csv" else {
            throw RemindersInputError(code: "invalid_format", message: "format must be json or csv.")
        }
        try await requireAccess()

        let fetched = try await fetch(eventStore.predicateForReminders(in: lists))
        let visible = fetched.filter { includeCompleted || !$0.isCompleted }
        let records = try await completeRecords(visible, limit: visible.count)
        let byID = Dictionary(
            zip(visible, records.items).map { ($0.0.calendarItemIdentifier, $0.1) },
            uniquingKeysWith: { first, _ in first }
        )
        var subtaskCounts: [String: Int] = [:]
        // Parent links and incomplete-subtask counts from the merged records.
        var parentByID: [String: String] = [:]
        for (id, value) in byID {
            if case .string(let parentID) = value.objectValue?["parentId"] ?? .null {
                parentByID[id] = parentID
            }
        }
        for reminder in visible where !reminder.isCompleted {
            if let parentID = parentByID[reminder.calendarItemIdentifier] {
                subtaskCounts[parentID, default: 0] += 1
            }
        }

        var rows: [[String: Any]] = []
        for reminder in visible {
            guard let value = byID[reminder.calendarItemIdentifier],
                case .object(let fields) = value
            else { continue }
            var row: [String: Any] = [:]
            func put(_ key: String, _ value: Value?) {
                switch value {
                case .string(let text): row[key] = text
                case .bool(let flag): row[key] = flag
                case .int(let int): row[key] = int
                case .double(let double): row[key] = double
                case .array(let items):
                    row[key] = items.map { item -> Any in
                        switch item {
                        case .string(let text): return text
                        case .bool(let flag): return flag
                        case .int(let int): return int
                        case .double(let double): return double
                        default: return ""
                        }
                    }
                case .object:
                    if let data = try? JSONEncoder().encode(value),
                        let dict = try? JSONSerialization.jsonObject(with: data)
                    {
                        row[key] = dict
                    }
                default: break
                }
            }
            row["id"] = reminder.calendarItemIdentifier
            put("title", fields["title"])
            row["list"] = reminder.calendar?.title ?? ""
            row["listId"] = reminder.calendar?.calendarIdentifier ?? ""
            put("notes", fields["notes"])
            put("url", fields["url"])
            put("dueDate", fields["due"])
            put("displayDate", fields["displayDate"])
            put("allDay", fields["allDay"])
            put("priority", fields["priority"])
            put("recurrence", fields["recurrence"])
            put("completed", .bool(reminder.isCompleted))
            put("flagged", fields["flagged"])
            put("urgent", fields["urgent"])
            put("tags", fields["tags"])
            put("links", fields["links"])
            put("section", fields["section"])
            put("assignment", fields["assignment"])
            put("earlyReminder", fields["earlyReminder"])
            put("earlyReminders", fields["earlyReminders"])
            put("messagingContact", fields["messagingContact"])
            put("createdDate", fields["createdAt"])
            put("completionDate", fields["completedAt"])
            row["deepLink"] = RemindersDeepLink.link(for: reminder.calendarItemIdentifier)
            if let parentID = parentByID[reminder.calendarItemIdentifier] {
                row["parentID"] = parentID
                row["isSubtask"] = true
            } else {
                row["isSubtask"] = false
            }
            row["subtaskCount"] = subtaskCounts[reminder.calendarItemIdentifier] ?? 0
            rows.append(row)
        }
        rows.sort {
            let leftList = $0["list"] as? String ?? ""
            let rightList = $1["list"] as? String ?? ""
            if leftList != rightList { return leftList < rightList }
            let leftDue = $0["dueDate"] as? String ?? ""
            let rightDue = $1["dueDate"] as? String ?? ""
            if leftDue != rightDue { return leftDue < rightDue }
            return ($0["title"] as? String ?? "") < ($1["title"] as? String ?? "")
        }

        let content: String
        var truncated = false
        if format == "json" {
            func render(_ subset: [[String: Any]]) -> String {
                let envelope: [String: Any] = [
                    "format": "com.amesconsulting.imcp.reminders",
                    "version": 1,
                    "reminders": subset,
                ]
                let data =
                    (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]))
                    ?? Data("{}".utf8)
                return String(decoding: data, as: UTF8.self)
            }
            var rendered = render(rows)
            while rendered.count > 512_000, rows.count > 1 {
                rows.removeLast()
                truncated = true
                rendered = render(rows)
            }
            content = rendered
        } else {
            func render(_ subset: [[String: Any]]) -> String {
                var lines = ["id,title,list,completed,flagged,urgent,priority,due_date,notes,url,tags"]
                for row in subset {
                    func text(_ key: String) -> String {
                        switch row[key] {
                        case let string as String: return string
                        case let flag as Bool: return flag ? "true" : "false"
                        case let int as Int: return "\(int)"
                        case let strings as [String]: return strings.joined(separator: ",")
                        default: return ""
                        }
                    }
                    lines.append(
                        [
                            text("id"), text("title"), text("list"), text("completed"), text("flagged"),
                            text("urgent"), text("priority"), text("dueDate"), text("notes"), text("url"),
                            text("tags"),
                        ].map(Self.csvField).joined(separator: ",")
                    )
                }
                return lines.joined(separator: "\n")
            }
            var rendered = render(rows)
            while rendered.count > 512_000, rows.count > 1 {
                rows.removeLast()
                truncated = true
                rendered = render(rows)
            }
            content = rendered
        }
        return Value.object([
            "format": .string(format),
            "content": .string(content),
            "count": .int(rows.count),
            "truncated": .bool(truncated),
        ])
    }

    /// One import item, validated: the arguments `apply` and the private parser consume.
    private struct ImportItem {
        var ekArguments: [String: Value]
        var fields: PrivateFields
        var listID: String
    }

    /// Validates one import item against the create/update rules. Identity and unknown
    /// keys are ignored, as the engine's importer ignores them; `completed` is ignored too
    /// (imported reminders start incomplete).
    private func validatedImportItem(
        _ item: [String: Value],
        index: Int
    ) async throws -> ImportItem {
        func fail(_ message: String) -> RemindersInputError {
            RemindersInputError(code: "invalid_import_item", message: "Item \(index): \(message)")
        }
        guard case .string(let rawTitle) = item["title"] else { throw fail("title must be a non-empty string.") }
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw fail("title must be a non-empty string.") }
        for key in ["notes", "list", "url"] {
            if let value = item[key], value != .null, case .string = value {
            } else if item[key] != nil
                && item[key] != .null
            {
                throw fail("\(key) must be a string.")
            }
        }
        var ek: [String: Value] = ["title": .string(title)]
        for key in ["notes", "priority", "recurrence", "url", "start", "alarms"] {
            if let value = item[key] { ek[key] = value }
        }
        if ek["due"] == nil, let dueDate = item["dueDate"] {
            ek["due"] = dueDate
        } else if let due = item["due"] {
            ek["due"] = due
        }
        // The engine's singular alarm sugar.
        if ek["alarms"] == nil, let alarm = item["alarm"] { ek["alarms"] = .array([alarm]) }
        // Validate the EventKit fields with the same parsers create uses.
        _ = try Self.stringChange(ek["notes"], description: "notes")
        _ = try Self.dueChange(ek["due"], calendar: Self.localCalendar)
        _ = try Self.dateComponentsChange(ek["start"], description: "start", calendar: Self.localCalendar)
        _ = try Self.priorityChange(ek["priority"])
        _ = try Self.urlChange(ek["url"])
        if case .string(let spec) = ek["recurrence"] {
            _ = try RemindersQuery.parseRecurrence(spec)
        } else if case .object(let config) = ek["recurrence"] {
            _ = try Self.recurrenceRule(from: config)
        }
        if case .array(let alarms) = ek["alarms"] {
            for alarm in alarms { _ = try Self.parsedAlarm(from: alarm) }
        }
        if let flagged = item["flagged"], flagged != .null, case .bool = flagged {
        } else if item["flagged"] != nil
            && item["flagged"] != .null
        {
            throw fail("flagged must be a boolean.")
        }

        // The target list must resolve; an unmatched name refuses the item (the file named it).
        var calendar = eventStore.defaultCalendarForNewReminders()
        if case .string(let listName) = item["list"] {
            guard let resolved = try listIfPresent(named: listName) else {
                throw fail("list \"\(listName)\" was not found.")
            }
            calendar = resolved
        }
        guard let calendar else { throw fail("no list is available for a new reminder.") }
        try listSelectionStore.selection.require(calendar)

        let fields = try await privateFieldsForWrite(
            item,
            isUpdate: false,
            reminderID: nil,
            listID: calendar.calendarIdentifier
        )
        return ImportItem(ekArguments: ek, fields: fields, listID: calendar.calendarIdentifier)
    }

    /// Imports reminders from an array of objects (or a `reminders` envelope), validating the
    /// whole document before creating anything. With dry_run, nothing is created.
    private func importReminders(_ arguments: [String: Value]) async throws -> Value {
        guard !RemindersQuery.isToolDisabled("reminders_create") else {
            throw RemindersInputError(
                code: "tool_disabled",
                message: "reminders_import is unavailable while reminders_create is disabled."
            )
        }
        try Self.rejectUnknownKeys(arguments, allowed: ["reminders", "dry_run", "operation_id"])
        guard case .array(let rawItems) = arguments["reminders"] else {
            throw RemindersInputError(
                code: "invalid_import",
                message: "reminders must be an array of reminder objects."
            )
        }
        guard rawItems.count <= 500 else {
            throw RemindersInputError(
                code: "invalid_import",
                message: "reminders takes at most 500 entries; this file has \(rawItems.count)."
            )
        }
        let dryRun = try Self.fieldBool(arguments["dry_run"], name: "dry_run") ?? false
        let journal = dryRun ? JournalContext() : try journalContext(tool: "reminders_import", arguments: arguments)
        if let replay = journal.replay { return replay }
        try await requireAccess()

        // Validate every item first: a bad item anywhere creates nothing.
        var items: [ImportItem] = []
        var errors: [[String: Any]] = []
        for (index, raw) in rawItems.enumerated() {
            guard case .object(let object) = raw else {
                errors.append(["index": index, "message": "Item \(index): item must be an object."])
                continue
            }
            do {
                items.append(try await validatedImportItem(object, index: index))
            } catch {
                let message = (error as? RemindersInputError)?.message ?? "\(error)"
                errors.append(["index": index, "message": message])
            }
        }
        if !errors.isEmpty {
            return Value.object([
                "status": .string("error"),
                "code": .string("invalid_import"),
                "total": .int(rawItems.count),
                "created": .int(0),
                "createdIds": .array([]),
                "errors": .array(errors.map { (try? Value(jsonObject: $0)) ?? .null }),
            ])
        }
        if dryRun {
            return Value.object([
                "status": .string("valid"),
                "count": .int(items.count),
                "created": .int(0),
            ])
        }

        if let replay = try reserveJournal(journal) { return replay }

        var createdIds: [String] = []
        var createErrors: [[String: Any]] = []
        for (index, item) in items.enumerated() {
            do {
                let reminder = EKReminder(eventStore: eventStore)
                reminder.title = item.ekArguments["title"]?.stringValue ?? ""
                reminder.calendar = eventStore.calendar(withIdentifier: item.listID)
                try await apply(item.ekArguments, to: reminder)
                try eventStore.save(reminder, commit: true)
                let payload = try self.payload(for: reminder)
                let finished = await finishPrivateFields(item.fields, reminder: reminder, into: payload)
                createdIds.append(reminder.calendarItemIdentifier)
                if case .object(let fields) = finished, let partial = fields["partial"] {
                    createErrors.append([
                        "index": index,
                        "id": reminder.calendarItemIdentifier,
                        "message": partial.objectValue?["error"]?.stringValue ?? "partial",
                    ])
                }
            } catch {
                let message = (error as? RemindersInputError)?.message ?? "\(error)"
                createErrors.append(["index": index, "message": message])
            }
        }
        let result = Value.object([
            "status": .string(createErrors.isEmpty ? "completed" : "partial"),
            "total": .int(items.count),
            "created": .int(createdIds.count),
            "createdIds": .array(createdIds.map { .string($0) }),
            "errors": .array(createErrors.map { (try? Value(jsonObject: $0)) ?? .null }),
        ])
        finishJournal(journal, result: result)
        return result
    }

    /// The engine's statistics shape over the reminders iMCP+ can see.
    private func stats(_ arguments: [String: Value]) async throws -> Value {
        try Self.rejectUnknownKeys(arguments, allowed: ["list", "list_id"])
        let lists = try scopedLists(arguments)
        try await requireAccess()
        let reminders = try await fetch(eventStore.predicateForReminders(in: lists))
        let now = Date()
        let calendar = Calendar.current
        let active = reminders.filter { !$0.isCompleted }
        let overdue = active.filter {
            RemindersQuery.Views.isOverdue(
                RemindersRecord.shown(
                    due: $0.dueDateComponents,
                    absoluteAlarms: Self.absoluteAlarms($0),
                    calendar: calendar
                ),
                now: now,
                calendar: calendar
            )
        }.count
        var flagged = 0
        var urgent = 0
        var sections = 0
        var note: String?
        if RemindersPrivate.isEnabled() {
            let found = await RemindersPrivate.details(
                ids: active.map(\.calendarItemIdentifier),
                fields: ["flags"]
            )
            for item in active {
                if found.rows?[item.calendarItemIdentifier.lowercased()]?.flagged == true { flagged += 1 }
                if found.rows?[item.calendarItemIdentifier.lowercased()]?.urgent == true { urgent += 1 }
            }
            for list in lists {
                if let reply = try? await RemindersPrivate.perform(
                    RemindersPrivate.Request(
                        action: "sections",
                        args: ["mode": "list", "list_id": list.calendarIdentifier]
                    )
                ), let rows = reply["sections"] as? [[String: Any]] {
                    sections += rows.count
                }
            }
        } else {
            note = RemindersRecord.privateOffNote
        }
        var fields: [String: Value] = [
            "total": .int(reminders.count),
            "active": .int(active.count),
            "completed": .int(reminders.count - active.count),
            "overdue": .int(overdue),
            "flagged": .int(flagged),
            "urgent": .int(urgent),
            "lists": .int(lists.count),
            "sections": .int(sections),
        ]
        if let note { fields["privateNote"] = .string(note) }
        return Value.object(fields)
    }

    /// One reminder as JSON text for the `reminders://reminder/` resource, or nil when it is gone.
    func reminderResource(identifier: String) async throws -> String? {
        try await requireAccess()
        let normalized = RemindersDeepLink.identifier(from: identifier) ?? identifier
        guard let reminder = eventStore.calendarItem(withIdentifier: normalized) as? EKReminder else {
            return nil
        }
        if let list = reminder.calendar {
            try listSelectionStore.selection.require(list)
        }
        let records = try await completeRecords([reminder], withSubtasks: true)
        guard let first = records.items.first else { return nil }
        return String(decoding: try JSONEncoder().encode(first), as: UTF8.self)
    }

    /// A list's active reminders as JSON text for the `reminders://list/` resource (first 100).
    func listResource(identifier: String) async throws -> String? {
        try await requireAccess()
        guard let list = eventStore.calendar(withIdentifier: identifier) else { return nil }
        try listSelectionStore.selection.require(list)
        let reminders = try await fetch(eventStore.predicateForReminders(in: [list]))
        let calendar = Calendar.current
        let active =
            reminders
            .filter { !$0.isCompleted }
            .sorted {
                RemindersRecord.viewOrder(
                    ($0.dueDateComponents, $0.calendarItemIdentifier),
                    ($1.dueDateComponents, $1.calendarItemIdentifier),
                    calendar: calendar
                )
            }
        let page = RemindersQuery.page(active, limit: 100, offset: 0)
        let records = try await completeRecords(page.items, limit: page.items.count)
        let value = Value.object([
            "list": .object([
                "id": .string(list.calendarIdentifier),
                "title": .string(list.title),
            ]),
            "items": .array(records.items),
            "total": .int(page.total),
        ])
        return String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private static func absoluteAlarms(_ reminder: EKReminder) -> [Date] {
        (reminder.alarms ?? []).compactMap(\.absoluteDate)
    }

    /// How many reminders `reminders_fetch` adds ReminderKit's fields to. Past it, reading each one costs too much.
    static let fetchEnrichLimit = 200
    /// How many reminders a view or a search page adds them to.
    static let enrichLimit = 500

    /// The complete record for each reminder: what EventKit says, plus what ReminderKit adds while
    /// Private Reminders features is on (tags, links, flag, urgent state, section, parent, subtask count,
    /// and with `withSubtasks` each subtask's own fields). Without ReminderKit the records are EventKit's alone
    /// and the note says why. Reminders past `limit` get EventKit's fields alone, which the note says.
    private func completeRecords(
        _ reminders: [EKReminder],
        withSubtasks: Bool = false,
        limit: Int = RemindersService.enrichLimit,
        base: ((EKReminder) throws -> Value)? = nil
    ) async throws -> (items: [Value], note: String?) {
        let build = base ?? { self.detail(for: $0) }
        let covered = Array(reminders.prefix(limit))
        let fetched = await RemindersPrivate.details(ids: covered.map(\.calendarItemIdentifier))
        var subtaskRecords: [String: Value] = [:]
        if withSubtasks, let rows = fetched.rows {
            let children = covered.flatMap { rows[$0.calendarItemIdentifier.lowercased()]?.subtaskIds ?? [] }
                .compactMap { eventStore.calendarItem(withIdentifier: $0) as? EKReminder }
                .filter { listRefusal(for: $0) == nil }
            let childDetails = await RemindersPrivate.details(ids: children.map(\.calendarItemIdentifier))
            for child in children {
                subtaskRecords[child.calendarItemIdentifier.lowercased()] = Self.merged(
                    detail(for: child),
                    with: childDetails.rows?[child.calendarItemIdentifier.lowercased()]
                )
            }
        }
        var items: [Value] = []
        for reminder in reminders {
            let record = try build(reminder)
            let key = reminder.calendarItemIdentifier.lowercased()
            guard let rows = fetched.rows, let details = rows[key] else {
                items.append(record)
                continue
            }
            let subtasks =
                withSubtasks ? (details.subtaskIds ?? []).compactMap { subtaskRecords[$0.lowercased()] } : nil
            items.append(Self.merged(record, with: details, subtasks: subtasks))
        }
        var note = fetched.note
        if note == nil, reminders.count > covered.count {
            note =
                "Tags, links, flag, urgent state, section, and subtasks cover the first \(covered.count) of \(reminders.count) reminders; the rest have EventKit's fields only."
        }
        return (items, note)
    }

    /// A record with ReminderKit's fields added. Empty tags and links are left out, as the engine leaves them out.
    static func merged(_ record: Value, with details: RemindersRecord.Details?, subtasks: [Value]? = nil) -> Value {
        guard case .object(var fields) = record, let details else { return record }
        if !details.tags.isEmpty { fields["tags"] = .array(details.tags.map { .string($0) }) }
        if !details.links.isEmpty { fields["links"] = .array(details.links.map { .string($0) }) }
        fields["flagged"] = .bool(details.flagged)
        fields["urgent"] = .bool(details.urgent)
        fields["isSubtask"] = .bool(details.parentId != nil)
        if let parent = details.parentId {
            fields["parentId"] = .string(parent)
            fields["parentDeepLink"] = .string(RemindersDeepLink.link(for: parent))
        }
        if let section = details.section {
            var row: [String: Value] = ["name": .string(section.name)]
            if let id = section.id { row["id"] = .string(id) }
            fields["section"] = .object(row)
        }
        if let ids = details.subtaskIds { fields["subtaskCount"] = .int(ids.count) }
        if let subtasks, !subtasks.isEmpty { fields["subtasks"] = .array(subtasks) }
        if let assignment = details.assignment {
            func person(_ who: RemindersRecord.Person) -> Value {
                var row: [String: Value] = ["id": .string(who.id), "name": .string(who.name)]
                if let address = who.address { row["address"] = .string(address) }
                return .object(row)
            }
            var row: [String: Value] = [
                "assignee": person(assignment.assignee),
                "originator": person(assignment.originator),
            ]
            if let status = assignment.status { row["status"] = .int(status) }
            fields["assignment"] = .object(row)
        }
        if let early = details.earlyReminders, !early.isEmpty {
            let rows: [Value] = early.map { item in
                .object([
                    "unitCode": .int(item.unitCode),
                    "count": .int(item.count),
                    "value": .int(item.value),
                    "unit": .string(item.unitName),
                    "direction": .string(item.direction),
                    "label": .string(item.label),
                ])
            }
            fields["earlyReminder"] = rows[0]
            fields["earlyReminders"] = .array(rows)
        }
        if let messaging = details.messagingContact {
            var row: [String: Value] = [:]
            if !messaging.phones.isEmpty { row["phones"] = .array(messaging.phones.map { .string($0) }) }
            if !messaging.emails.isEmpty { row["emails"] = .array(messaging.emails.map { .string($0) }) }
            if !row.isEmpty { fields["messagingContact"] = .object(row) }
        }
        if let attachments = details.attachments, !attachments.isEmpty {
            fields["attachments"] = .array(
                attachments.map { item in
                    var row: [String: Value] = ["filename": .string(item.filename), "type": .string(item.type)]
                    if let width = item.width { row["width"] = .int(width) }
                    if let height = item.height { row["height"] = .int(height) }
                    return Value.object(row)
                }
            )
        }
        return .object(fields)
    }

    /// A result with the reason that ReminderKit's fields are missing or partial, when there is one.
    static func withNote(_ result: Value, _ note: String?) -> Value {
        guard let note, case .object(var fields) = result else { return result }
        fields["privateNote"] = .string(note)
        return .object(fields)
    }

    /// Local wall-clock text for a due date: a bare date for an all-day
    /// reminder, date and time for a timed one.
    private static func dueString(_ components: DateComponents) -> String? {
        guard let year = components.year, let month = components.month, let day = components.day
        else { return nil }
        let date = String(format: "%04d-%02d-%02d", year, month, day)
        guard let hour = components.hour else { return date }
        return date + String(format: "T%02d:%02d:00", hour, components.minute ?? 0)
    }

    /// Every field the reminder tools expose, as plain JSON.
    private func detail(for reminder: EKReminder) -> Value {
        var fields: [String: Value] = [
            "identifier": .string(reminder.calendarItemIdentifier),
            "deepLink": .string(RemindersDeepLink.link(for: reminder.calendarItemIdentifier)),
            "title": .string(reminder.title ?? ""),
            "completed": .bool(reminder.isCompleted),
            "priority": .string(RemindersQuery.priorityName(for: reminder.priority)),
            "priorityValue": .int(reminder.priority),
        ]
        if let list = reminder.calendar {
            fields["list"] = .string(list.title)
            fields["listIdentifier"] = .string(list.calendarIdentifier)
        }
        if let notes = reminder.notes { fields["notes"] = .string(notes) }
        if let url = reminder.url { fields["url"] = .string(url.absoluteString) }
        if let due = reminder.dueDateComponents, let text = Self.dueString(due) {
            fields["dueDate"] = .string(text)
            fields["allDay"] = .bool(due.hour == nil)
        }
        if let start = reminder.startDateComponents, let text = Self.dueString(start) {
            fields["startDate"] = .string(text)
        }
        if let completionDate = reminder.completionDate {
            fields["completedAt"] = .string(Self.iso8601String(completionDate))
        }
        if let created = reminder.creationDate {
            fields["createdAt"] = .string(Self.iso8601String(created))
        }
        if let modified = reminder.lastModifiedDate {
            fields["modifiedAt"] = .string(Self.iso8601String(modified))
        }
        if let display = RemindersRecord.displayComponents(
            due: reminder.dueDateComponents,
            absoluteAlarms: Self.absoluteAlarms(reminder),
            calendar: Calendar.current
        ), let text = Self.dueString(display) {
            fields["displayDate"] = .string(text)
        }
        if let rule = reminder.recurrenceRules?.first {
            fields["recurrence"] = Self.value(for: rule)
        }
        if let rules = reminder.recurrenceRules, !rules.isEmpty {
            fields["recurrences"] = .array(rules.map { Self.value(for: $0) })
        }
        let alarms = (reminder.alarms ?? []).map { Self.value(for: $0) }
        if !alarms.isEmpty { fields["alarms"] = .array(alarms) }
        return .object(fields)
    }

    private static func value(for alarm: EKAlarm) -> Value {
        if let location = alarm.structuredLocation {
            var fields: [String: Value] = [
                "type": .string("location"),
                "proximity": .string(alarm.proximity == .leave ? "leave" : "enter"),
                "title": .string(location.title ?? ""),
                "radius": .double(location.radius),
            ]
            if let geo = location.geoLocation {
                fields["latitude"] = .double(geo.coordinate.latitude)
                fields["longitude"] = .double(geo.coordinate.longitude)
            }
            return .object(fields)
        }
        if let date = alarm.absoluteDate {
            return .object([
                "type": .string("absolute"),
                "datetime": .string(iso8601String(date)),
            ])
        }
        // A stored alarm can carry any offset. Convert without trapping: an
        // offset beyond the alarm limit is reported at the nearest bound.
        let minutes = RemindersQuery.relativeAlarmMinutes(alarm.relativeOffset)
        return .object([
            "type": .string("relative"),
            "minutes": .int(minutes),
            "label": .string(RemindersQuery.relativeAlarmLabel(minutes: minutes)),
        ])
    }

    /// What one write in a batch did.
    private enum BatchOutcome {
        case changed
        case unchanged
        case failed(String, String)
        case uncertain(String)
    }

    /// Runs one write per identifier, in order, never retrying. After an
    /// uncertain write the rest are skipped, because they would likely stall
    /// the same way and the first one needs checking.
    private func runBatch(
        operation: String,
        plan: (unique: [String], duplicatesIgnored: [String]),
        store: EKEventStore,
        _ write: (EKEventStore, String) -> BatchOutcome
    ) -> Value {
        var results: [Value] = []
        var statuses: [RemindersQuery.BatchStatus] = []
        var succeeded: [Value] = []
        var failed: [Value] = []
        var uncertain: [Value] = []
        var stop = false

        for identifier in plan.unique {
            var fields: [String: Value] = [
                "identifier": .string(identifier),
                "deepLink": .string(RemindersDeepLink.link(for: identifier)),
            ]
            let status: RemindersQuery.BatchStatus
            if stop {
                status = .skipped
                fields["status"] = .string("skipped")
                fields["code"] = .string("skipped_after_uncertain")
                fields["message"] = .string("Not attempted: an earlier write in this batch was uncertain.")
            } else {
                // The title and list of a reminder in a list that isn't shared stay out of the result.
                let existing = (store.calendarItem(withIdentifier: identifier) as? EKReminder)
                    .flatMap { listRefusal(for: $0) == nil ? $0 : nil }
                if let existing {
                    fields["title"] = .string(existing.title ?? "")
                    if let list = existing.calendar?.title { fields["list"] = .string(list) }
                }
                switch write(store, identifier) {
                case .changed:
                    status = .succeeded
                    fields["status"] = .string("succeeded")
                case .unchanged:
                    status = .succeeded
                    fields["status"] = .string("unchanged")
                case .failed(let code, let message):
                    status = .failed
                    fields["status"] = .string("failed")
                    fields["code"] = .string(code)
                    fields["message"] = .string(message)
                case .uncertain(let message):
                    status = .uncertain
                    stop = true
                    fields["status"] = .string("uncertain")
                    fields["code"] = .string("write_uncertain")
                    fields["message"] = .string(
                        "The write reported an error and may still have landed (\(message)). Check with reminders_get before trying again."
                    )
                }
            }
            statuses.append(status)
            switch status {
            case .succeeded: succeeded.append(.string(identifier))
            case .failed, .skipped: failed.append(.string(identifier))
            case .uncertain: uncertain.append(.string(identifier))
            }
            results.append(.object(fields))
        }

        return Value.object([
            "status": .string(RemindersQuery.batchOverallStatus(statuses)),
            "operation": .string(operation),
            "succeeded": .array(succeeded),
            "failed": .array(failed),
            "uncertain": .array(uncertain),
            "duplicatesIgnored": .array(plan.duplicatesIgnored.map { .string($0) }),
            "results": .array(results),
        ])
    }

    /// The color a `color` argument names, or nil when it is absent.
    private static func colorChange(_ value: Value?) throws -> CGColor? {
        switch value {
        case nil: return nil
        case .string(let text):
            let rgb = try RemindersQuery.parseListColor(text)
            return CGColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        default:
            throw RemindersInputError(code: "invalid_color", message: "color must be a string.")
        }
    }

    private static func hex(of list: EKCalendar) -> String? {
        guard let cgColor = list.cgColor,
            let srgb = cgColor.converted(
                to: CGColorSpace(name: CGColorSpace.sRGB)!,
                intent: .defaultIntent,
                options: nil
            ),
            let c = srgb.components, c.count >= 3
        else { return nil }
        return RemindersQuery.RGB(red: Double(c[0]), green: Double(c[1]), blue: Double(c[2])).hex
    }

    /// Applies optional properties from tool arguments to a reminder.
    /// A `null` value clears the corresponding property. Everything is
    /// parsed and validated before the reminder is touched: EventKit retains
    /// unsaved mutations in its shared store, so an error halfway through
    /// would otherwise be committed by the next successful save.
    private func apply(_ arguments: [String: Value], to reminder: EKReminder) async throws {
        let newTitle: PropertyChange<String>
        switch arguments["title"] {
        case nil: newTitle = .absent
        case .some(.string(let title)): newTitle = .set(title)
        case .some:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Title must be a string."]
            )
        }

        let newNotes = try Self.stringChange(arguments["notes"], description: "notes")
        let newURL = try Self.urlChange(arguments["url"])
        // Dates are read in local time, as the schema says. Date-only values
        // stay floating, and a timed due keeps its seconds.
        let calendar = Self.localCalendar
        let newStart = try Self.dateComponentsChange(
            arguments["start"],
            description: "start",
            calendar: calendar
        )
        let newDue = try Self.dueChange(arguments["due"], calendar: calendar)
        let newPriority = try Self.priorityChange(arguments["priority"])
        let newCompleted = try Self.boolChange(arguments["completed"], description: "completed")
        let newRecurrence: PropertyChange<EKRecurrenceRule>
        switch arguments["recurrence"] {
        case nil:
            newRecurrence = .absent
        case .object(let recurrence):
            newRecurrence = .set(try Self.recurrenceRule(from: recurrence))
        case .string(let spec):
            switch try RemindersQuery.parseRecurrence(spec) {
            case .clear: newRecurrence = .clear
            case .rule(let rule): newRecurrence = .set(Self.recurrenceRule(from: rule))
            }
        case .null:
            newRecurrence = .clear
        default:
            // inputSchema is advertised, not enforced: a recurrence value
            // of any other shape is an error, not a silently non-recurring
            // reminder.
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Recurrence must be a spec string, an object, or null."
                ]
            )
        }

        // inputSchema is advertised, not enforced: a present value with the
        // wrong shape is an error, not a silent no-op.
        var newAlarms: PropertyChange<[EKAlarm]>
        switch arguments["alarms"] {
        case .array(let alarmConfigs):
            // Parse every alarm before building any,
            // so that an invalid alarm fails
            // before a Maps search runs for another.
            let parsedAlarms = try alarmConfigs.map(Self.parsedAlarm(from:))
            var alarms: [EKAlarm] = []
            for parsedAlarm in parsedAlarms {
                alarms.append(try await Self.makeAlarm(from: parsedAlarm))
            }
            newAlarms = .set(alarms)
        case .null:
            newAlarms = .set([])
        case nil:
            newAlarms = .absent
        default:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Alarms must be an array of alarm configurations or null."
                ]
            )
        }

        // A location alarm edit replaces only the location alarms, so the time alarms stay.
        // The location is resolved here, with the rest of the parsing, before the reminder is touched.
        let locationEdit: PropertyChange<EKAlarm>
        switch arguments["location_alarm"] {
        case nil: locationEdit = .absent
        case .null: locationEdit = .clear
        case .object(let config):
            guard case .absent = newAlarms else {
                throw RemindersInputError(
                    code: "alarms_conflict",
                    message: "Pass alarms or location_alarm, not both. alarms replaces every alarm."
                )
            }
            let parsed = try Self.parsedAlarm(from: .object(config))
            guard case .proximity = parsed.trigger else {
                throw RemindersInputError(
                    code: "invalid_alarm",
                    message: "location_alarm must be a proximity alarm. Use alarms for other kinds."
                )
            }
            locationEdit = .set(try await Self.makeAlarm(from: parsed))
        default:
            throw RemindersInputError(
                code: "invalid_alarm",
                message: "location_alarm must be a proximity alarm object or null."
            )
        }
        if case .null = arguments["location_alarm"], case .set = newAlarms {
            throw RemindersInputError(
                code: "alarms_conflict",
                message: "Pass alarms or location_alarm, not both. alarms replaces every alarm."
            )
        }
        switch locationEdit {
        case .absent: break
        case .clear:
            newAlarms = .set((reminder.alarms ?? []).filter { $0.structuredLocation == nil })
        case .set(let alarm):
            newAlarms = .set((reminder.alarms ?? []).filter { $0.structuredLocation == nil } + [alarm])
        }

        let completionDate: Date?
        switch arguments["completion_date"] {
        case nil, .null: completionDate = nil
        case .string(let text): completionDate = try RemindersQuery.parseCompletionDate(text)
        default:
            throw RemindersInputError(
                code: "invalid_completion_date",
                message: "completion_date must be YYYY-MM-DD or YYYY-MM-DD HH:MM."
            )
        }

        // The final state must be one Reminders can hold: a repeating
        // reminder keeps its due date, and a relative alarm counts back from
        // one. Checked before the reminder is touched.
        let finalDue: DateComponents?
        switch newDue {
        case .set(let components): finalDue = components
        case .clear: finalDue = nil
        case .absent: finalDue = reminder.dueDateComponents
        }
        let finalHasRecurrence: Bool
        switch newRecurrence {
        case .set: finalHasRecurrence = true
        case .clear: finalHasRecurrence = false
        case .absent: finalHasRecurrence = !(reminder.recurrenceRules ?? []).isEmpty
        }
        if finalHasRecurrence, finalDue == nil {
            throw RemindersInputError(
                code: "repeating_reminder_requires_due_date",
                message: "A repeating reminder needs a due date. Nothing was changed."
            )
        }
        if case .set(let alarms) = newAlarms, finalDue == nil,
            alarms.contains(where: Self.isRelative)
        {
            throw RemindersInputError(
                code: "relative_alarm_requires_due_date",
                message:
                    "A relative alarm counts back from the due date, so the reminder needs one. Use an absolute alarm or set a due date."
            )
        }
        if case .absent = newAlarms, let carried = Self.carriedAlarms(of: reminder, newDue: newDue, calendar: calendar)
        {
            newAlarms = .set(carried)
        }
        if case .absent = newAlarms, finalDue == nil, case .clear = newDue {
            // Clearing the due date leaves no anchor for relative alarms.
            newAlarms = .set((reminder.alarms ?? []).filter { !Self.isRelative($0) })
        }
        if completionDate != nil {
            let willBeCompleted: Bool
            if case .set(let completed) = newCompleted {
                willBeCompleted = completed
            } else {
                willBeCompleted = reminder.isCompleted
            }
            guard willBeCompleted else {
                throw RemindersInputError(
                    code: "completion_date_requires_completed",
                    message: "completion_date applies to a completed reminder."
                )
            }
            guard !finalHasRecurrence else {
                throw RemindersInputError(
                    code: "completion_date_not_allowed_for_repeating",
                    message:
                        "A repeating reminder cannot take a completion date; completing it advances the series."
                )
            }
        }

        if case .set(let title) = newTitle { reminder.title = title }

        switch newNotes {
        case .set(let notes): reminder.notes = notes
        case .clear: reminder.notes = nil
        case .absent: break
        }

        switch newURL {
        case .set(let url): reminder.url = url
        case .clear: reminder.url = nil
        case .absent: break
        }

        switch newStart {
        case .set(let components): reminder.startDateComponents = components
        case .clear: reminder.startDateComponents = nil
        case .absent: break
        }

        switch newDue {
        case .set(let components): reminder.dueDateComponents = components
        case .clear: reminder.dueDateComponents = nil
        case .absent: break
        }

        if case .set(let priority) = newPriority {
            reminder.priority = priority
        }

        if case .set(let alarms) = newAlarms {
            reminder.alarms = alarms
        }

        switch newRecurrence {
        case .set(let rule): reminder.recurrenceRules = [rule]
        case .clear: reminder.recurrenceRules = nil
        case .absent: break
        }

        if case .set(let completed) = newCompleted {
            reminder.isCompleted = completed
        }
        if let completionDate {
            reminder.completionDate = completionDate
        }
    }

    /// The alarms a reminder should have after its due date changes, when its absolute alarms follow the due date,
    /// or `nil` when they stay as they are. The rule is `RemindersQuery.absoluteAlarmCarry`.
    private static func carriedAlarms(
        of reminder: EKReminder,
        newDue: PropertyChange<DateComponents>,
        calendar: Calendar
    ) -> [EKAlarm]? {
        let target: RemindersQuery.DueTarget
        switch newDue {
        case .absent: return nil
        case .clear: target = .cleared
        case .set(let components):
            guard components.hour != nil, let date = calendar.date(from: components) else {
                target = .dateOnly
                break
            }
            target = .timed(date)
        }
        var oldDue: Date?
        if var components = reminder.dueDateComponents, components.hour != nil {
            if components.calendar == nil { components.calendar = calendar }
            oldDue = components.date
        }
        let alarms = reminder.alarms ?? []
        switch RemindersQuery.absoluteAlarmCarry(
            alarmDates: alarms.map(\.absoluteDate),
            oldDue: oldDue,
            target: target
        ) {
        case .keep: return nil
        case .remove: return []
        case .move(let date):
            return alarms.map { old in
                let moved = EKAlarm(absoluteDate: date)
                #if os(macOS)
                    moved.soundName = old.soundName
                    moved.emailAddress = old.emailAddress
                #endif
                return moved
            }
        }
    }

    /// An alarm anchored to the due date rather than a time or place.
    private static func isRelative(_ alarm: EKAlarm) -> Bool {
        alarm.absoluteDate == nil && alarm.structuredLocation == nil
    }

    /// The calendar new dates are read in: Gregorian in the Mac's time
    /// zone, as the schema says. Reading them in a reminder's stored zone
    /// would move "09:00" to wherever the reminder was saved.
    private static var localCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    private static func dueChange(
        _ value: Value?,
        calendar: Calendar
    ) throws -> PropertyChange<DateComponents> {
        switch value {
        case nil: return .absent
        case .null: return .clear
        case .string(let text):
            return .set(try RemindersQuery.parseDue(text, calendar: calendar).components)
        default:
            throw RemindersInputError(
                code: "invalid_due_date",
                message: "Due must be a date string or null."
            )
        }
    }

    /// Builds an EventKit rule from a parsed recurrence string.
    private static func recurrenceRule(from spec: RemindersQuery.RecurrenceSpec) -> EKRecurrenceRule {
        let frequency: EKRecurrenceFrequency
        switch spec.frequency {
        case .daily: frequency = .daily
        case .weekly: frequency = .weekly
        case .monthly: frequency = .monthly
        case .yearly: frequency = .yearly
        }
        let days = spec.weekdays.compactMap { day -> EKRecurrenceDayOfWeek? in
            guard let weekday = EKWeekday(rawValue: day.weekday) else { return nil }
            return EKRecurrenceDayOfWeek(weekday, weekNumber: day.ordinal)
        }
        return EKRecurrenceRule(
            recurrenceWith: frequency,
            interval: spec.interval,
            daysOfTheWeek: days.isEmpty ? nil : days,
            daysOfTheMonth: spec.monthDays.isEmpty ? nil : spec.monthDays.map { NSNumber(value: $0) },
            monthsOfTheYear: nil,
            weeksOfTheYear: nil,
            daysOfTheYear: nil,
            setPositions: nil,
            end: nil
        )
    }

    /// A property as the update tools see it: untouched, changed, or cleared.
    private enum PropertyChange<Value> {
        case absent
        case set(Value)
        case clear
    }

    /// inputSchema is advertised, not enforced and the schemas declare
    /// `additionalProperties: false`, so an unexpected key is an error rather
    /// than an ignored one that silently narrows the requested change.
    private static func rejectUnknownKeys(
        _ arguments: [String: Value],
        allowed: Set<String>
    ) throws {
        if let unknown = arguments.keys.filter({ !allowed.contains($0) }).sorted().first {
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Unknown property \"\(unknown)\"."
                ]
            )
        }
    }

    private static func stringChange(
        _ value: Value?,
        description: String
    ) throws -> PropertyChange<String> {
        switch value {
        case nil: return .absent
        case .string(let string): return .set(string)
        case .null: return .clear
        default:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "\(description.capitalized) must be a string or null."
                ]
            )
        }
    }

    private static func urlChange(_ value: Value?) throws -> PropertyChange<URL> {
        switch value {
        case nil: return .absent
        case .string(let urlString):
            // .uri is absolute by definition; URL(string:) alone would
            // accept relative references like an empty string.
            guard let url = URL(string: urlString), url.scheme != nil else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "URL \"\(urlString)\" must be absolute (carry a scheme)."
                    ]
                )
            }
            return .set(url)
        case .null: return .clear
        default:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "URL must be a string or null."]
            )
        }
    }

    private static func dateComponentsChange(
        _ value: Value?,
        description: String,
        calendar: Calendar
    ) throws -> PropertyChange<DateComponents> {
        switch value {
        case nil: return .absent
        case .string(let dateString):
            return .set(
                try Self.dateComponents(
                    fromDateString: dateString,
                    description: description,
                    calendar: calendar
                )
            )
        case .null: return .clear
        default:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "\(description.capitalized) must be an ISO 8601 date string or null."
                ]
            )
        }
    }

    /// A priority by name (high, medium, low, none) or Apple number (0 to 9).
    /// A typo is an error, not a silently cleared priority.
    private static func priorityChange(_ value: Value?) throws -> PropertyChange<Int> {
        switch value {
        case nil: return .absent
        case .string(let string):
            guard let priority = RemindersQuery.priorityNumber(name: string) else {
                throw RemindersInputError(
                    code: "invalid_priority",
                    message:
                        "Priority must be high, medium, low, none, or an Apple number from 0 to 9."
                )
            }
            return .set(priority)
        case .int(let number):
            guard let priority = RemindersQuery.priorityNumber(apple: number) else {
                throw RemindersInputError(
                    code: "invalid_priority",
                    message: "Priority numbers run 0 to 9."
                )
            }
            return .set(priority)
        default:
            throw RemindersInputError(
                code: "invalid_priority",
                message: "Priority must be a name or an Apple number from 0 to 9."
            )
        }
    }

    private static func boolChange(
        _ value: Value?,
        description: String
    ) throws -> PropertyChange<Bool> {
        switch value {
        case nil: return .absent
        case .bool(let bool): return .set(bool)
        default:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "\(description.capitalized) must be a boolean."
                ]
            )
        }
    }

    /// Encodes a reminder as a PlanAction, layering on recurrence and completion
    /// details that the schema.org representation does not carry.
    ///
    /// A list item is encoded as an array element, without the `@context` of a root value,
    /// so that the list can give the context once.
    private func payload(for reminder: EKReminder, isListItem: Bool = false) throws -> Value {
        let encoder = JSONEncoder()
        encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] = TimeZone.current
        encoder.userInfo[JSONLD.omitsNestedTypesKey] = true
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let base =
            isListItem
            ? try JSONDecoder().decode([Value].self, from: encoder.encode([PlanAction(reminder)]))[0]
            : try JSONDecoder().decode(Value.self, from: encoder.encode(PlanAction(reminder)))
        guard case .object(var fields) = base else { return base }

        fields["deepLink"] = .string(RemindersDeepLink.link(for: reminder.calendarItemIdentifier))

        if let completionDate = reminder.completionDate {
            fields["completedAt"] = .string(Self.iso8601String(completionDate))
        }

        if let recurrenceRule = reminder.recurrenceRules?.first {
            fields["recurrence"] = Self.value(for: recurrenceRule)
        }
        if let rules = reminder.recurrenceRules, !rules.isEmpty {
            fields["recurrences"] = .array(rules.map { Self.value(for: $0) })
        }

        return .object(fields)
    }

    /// Builds a recurrence rule from a recurrence configuration object.
    private static func recurrenceRule(from config: [String: Value]) throws -> EKRecurrenceRule {
        // inputSchema is advertised, not enforced, and the object declares
        // `additionalProperties: false`: a typo like `interva` must not
        // parse as its absent sibling and silently build a different rule.
        let recurrenceKeys: Set<String> = [
            "frequency", "interval", "daysOfTheWeek", "daysOfTheMonth",
            "monthsOfTheYear", "weeksOfTheYear", "daysOfTheYear", "setPositions",
            "end",
        ]
        if let unknownKey = config.keys.filter({ !recurrenceKeys.contains($0) }).sorted().first {
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Unknown recurrence property \"\(unknownKey)\"."
                ]
            )
        }

        guard let frequencyValue = config["frequency"] else {
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Recurrence frequency is required"]
            )
        }
        guard case .string(let frequencyString) = frequencyValue else {
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Recurrence frequency must be a string."]
            )
        }
        let frequency: EKRecurrenceFrequency
        switch frequencyString {
        case "daily": frequency = .daily
        case "weekly": frequency = .weekly
        case "monthly": frequency = .monthly
        case "yearly": frequency = .yearly
        default:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Unknown recurrence frequency \"\(frequencyString)\". Expected daily, weekly, monthly, or yearly."
                ]
            )
        }

        var interval = 1
        if let intervalValue = config["interval"] {
            interval = try Self.integerValue(intervalValue, description: "Recurrence interval")
            guard interval >= 1 else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Recurrence interval must be at least 1."
                    ]
                )
            }
        }

        var daysOfTheWeek: [EKRecurrenceDayOfWeek]?
        if let dayValues = try Self.arrayValue(config["daysOfTheWeek"], named: "daysOfTheWeek") {
            daysOfTheWeek = try dayValues.map { dayValue in
                guard case .string(let dayName) = dayValue,
                    let day = EKRecurrenceDayOfWeek.day(named: dayName)
                else {
                    throw NSError(
                        domain: "RemindersError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Unknown day of the week. Expected sunday through saturday, optionally prefixed with first through fifth, last, or second-to-last through fifth-to-last."
                        ]
                    )
                }
                return day
            }
        }

        let daysOfTheMonth = try Self.integers(
            config["daysOfTheMonth"],
            named: "days of the month",
            in: -31 ... 31
        )
        var monthsOfTheYear: [NSNumber]? = nil
        if let monthValues = try Self.arrayValue(
            config["monthsOfTheYear"],
            named: "monthsOfTheYear"
        ) {
            monthsOfTheYear = try monthValues.map { monthValue in
                guard case .string(let monthName) = monthValue,
                    let index = monthNames.firstIndex(of: monthName.lowercased())
                else {
                    throw NSError(
                        domain: "RemindersError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Unknown month. Expected january through december."
                        ]
                    )
                }
                return NSNumber(value: index + 1)
            }
        }
        let weeksOfTheYear = try Self.integers(
            config["weeksOfTheYear"],
            named: "weeks of the year",
            in: -53 ... 53
        )
        let daysOfTheYear = try Self.integers(
            config["daysOfTheYear"],
            named: "days of the year",
            in: -366 ... 366
        )
        let setPositions = try Self.integers(
            config["setPositions"],
            named: "set positions",
            in: -366 ... 366
        )

        var end: EKRecurrenceEnd?
        if let endValue = config["end"] {
            guard case .object(let endConfig) = endValue else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Recurrence end must be an object."]
                )
            }
            // The end object also declares additionalProperties: false.
            if let unknownEndKey = endConfig.keys
                .filter({ !["date", "count"].contains($0) })
                .sorted()
                .first
            {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Unknown recurrence end property \"\(unknownEndKey)\"."
                    ]
                )
            }
            let hasDate = endConfig["date"] != nil
            let hasCount = endConfig["count"] != nil
            guard hasDate != hasCount else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Recurrence end requires either date or count; passing both is ambiguous."
                    ]
                )
            }
            if hasDate {
                guard case .string(let dateString)? = endConfig["date"],
                    let parsedDate = ISO8601DateFormatter.parsedLenientISO8601Date(
                        fromISO8601String: dateString
                    )
                else {
                    throw NSError(
                        domain: "RemindersError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Recurrence end date is not a valid ISO 8601 date."
                        ]
                    )
                }
                // EKRecurrenceEnd's date is the last instant a recurrence may
                // start on (inclusive, like RFC 5545 UNTIL), so a date-only
                // value covers that whole day instead of stopping at midnight.
                let endDate: Date
                if parsedDate.isDateOnly {
                    endDate =
                        Calendar.current.date(
                            byAdding: DateComponents(day: 1, second: -1),
                            to: Calendar.current.startOfDay(for: parsedDate.date)
                        ) ?? parsedDate.date
                } else {
                    endDate = parsedDate.date
                }
                end = EKRecurrenceEnd(end: endDate)
            } else {
                let count = try Self.integerValue(
                    endConfig["count"] ?? .null,
                    description: "Recurrence end count"
                )
                guard count >= 1 else {
                    throw NSError(
                        domain: "RemindersError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Recurrence end count must be an integer of at least 1."
                        ]
                    )
                }
                end = EKRecurrenceEnd(occurrenceCount: count)
            }
        }

        return EKRecurrenceRule(
            recurrenceWith: frequency,
            interval: interval,
            daysOfTheWeek: daysOfTheWeek,
            daysOfTheMonth: daysOfTheMonth,
            monthsOfTheYear: monthsOfTheYear,
            weeksOfTheYear: weeksOfTheYear,
            daysOfTheYear: daysOfTheYear,
            setPositions: setPositions,
            end: end
        )
    }

    /// The integer a JSON Schema "integer" accepts: an Int, or a double with
    /// a zero fraction (2.0). Throws for anything else.
    private static func integerValue(_ value: Value, description: String) throws -> Int {
        switch value {
        case .int(let int):
            return int
        case .double(let double) where double.rounded() == double:
            // Int(exactly:) instead of Int(_: an out-of-range integral
            // double is a recoverable error, not a trap.
            guard let int = Int(exactly: double) else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: "\(description) \(double) is out of range."
                    ]
                )
            }
            return int
        default:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "\(description) must be an integer."]
            )
        }
    }

    /// The nonzero integers of an array parameter, rejecting anything else.
    /// EventKit silently ignores out-of-range recurrence values, so the
    /// bounds the schema advertises are enforced here too.
    private static func integers(
        _ value: Value?,
        named description: String,
        in bounds: ClosedRange<Int>
    ) throws -> [NSNumber]? {
        let values = try Self.arrayValue(value, named: description)
        guard let values else { return nil }
        return try values.map { item in
            let number = try Self.integerValue(item, description: "Recurrence \(description)")
            guard number != 0, bounds.contains(number) else {
                throw NSError(
                    domain: "RemindersError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Recurrence \(description) takes nonzero integers from \(bounds.lowerBound) to \(bounds.upperBound); \(number) is not allowed."
                    ]
                )
            }
            return NSNumber(value: number)
        }
    }

    /// The array a present recurrence parameter must carry: nil when the
    /// parameter is absent, the values when it is an array, an error when it
    /// is anything else.
    private static func arrayValue(_ value: Value?, named description: String) throws -> [Value]? {
        guard let value else { return nil }
        guard case .array(let values) = value else {
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Recurrence \(description) must be an array."
                ]
            )
        }
        return values
    }

    /// Maps a recurrence rule onto the shape accepted by the recurrence parameter.
    /// The result round-trips back into a reminder unchanged
    /// when the parameter can represent every value in the rule.
    /// A value outside the parameter's vocabulary,
    /// such as a month outside 1-12 or a weekday ordinal beyond ±5,
    /// comes out as "unknown", which `recurrenceRule(from:)` rejects.
    private static func value(for rule: EKRecurrenceRule) -> Value {
        var fields: [String: Value] = [
            "frequency": .string(rule.frequency.stringValue),
            "interval": .int(rule.interval),
        ]

        if let end = rule.recurrenceEnd {
            if let endDate = end.endDate {
                fields["end"] = .object(["date": .string(iso8601String(endDate))])
            } else if end.occurrenceCount > 0 {
                fields["end"] = .object(["count": .int(end.occurrenceCount)])
            }
        }

        if let daysOfTheWeek = rule.daysOfTheWeek, !daysOfTheWeek.isEmpty {
            fields["daysOfTheWeek"] = .array(
                daysOfTheWeek.map { .string($0.namedValue) }
            )
        }
        if let daysOfTheMonth = rule.daysOfTheMonth, !daysOfTheMonth.isEmpty {
            fields["daysOfTheMonth"] = .array(daysOfTheMonth.map { .int($0.intValue) })
        }
        if let monthsOfTheYear = rule.monthsOfTheYear, !monthsOfTheYear.isEmpty {
            fields["monthsOfTheYear"] = .array(
                monthsOfTheYear.map { month in
                    // Rules synced from foreign calendars can carry values
                    // outside 1-12; degrade instead of trapping the service.
                    guard (1 ... 12).contains(month.intValue) else { return .string("unknown") }
                    return .string(monthNames[month.intValue - 1])
                }
            )
        }
        if let weeksOfTheYear = rule.weeksOfTheYear, !weeksOfTheYear.isEmpty {
            fields["weeksOfTheYear"] = .array(weeksOfTheYear.map { .int($0.intValue) })
        }
        if let daysOfTheYear = rule.daysOfTheYear, !daysOfTheYear.isEmpty {
            fields["daysOfTheYear"] = .array(daysOfTheYear.map { .int($0.intValue) })
        }
        if let setPositions = rule.setPositions, !setPositions.isEmpty {
            fields["setPositions"] = .array(setPositions.map { .int($0.intValue) })
        }

        return .object(fields)
    }

    /// A bare ISO 8601 string, as the reminders tools accept: the ontology
    /// encoder writes a JSON-LD wrapper for root-level DateTime values.
    private static func iso8601String(_ date: Date) -> String {
        date.formatted(
            Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current)
        )
    }

    /// Parses an ISO 8601 date string into `start` date components.
    /// A date-only value keeps only the year, month, and day,
    /// with no time zone.
    private static func dateComponents(
        fromDateString dateString: String,
        description: String,
        calendar: Calendar
    ) throws -> DateComponents {
        guard
            let parsedDate = ISO8601DateFormatter.parsedLenientISO8601Date(
                fromISO8601String: dateString
            )
        else {
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Invalid \(description) date format. Expected ISO 8601 format."
                ]
            )
        }

        let date = calendar.normalizedStartDate(
            from: parsedDate.date,
            isDateOnly: parsedDate.isDateOnly
        )
        // Date-only values become all-day reminders: leave out the time
        // components, or EventKit stores them as timed reminders at 12:00 AM.
        let units: Set<Calendar.Component> =
            parsedDate.isDateOnly
            ? [.year, .month, .day]
            : [.year, .month, .day, .hour, .minute, .second]
        var components = calendar.dateComponents(units, from: date)
        components.calendar = calendar
        // A nil time zone keeps a date-only value floating, per EKReminder.h.
        components.timeZone = parsedDate.isDateOnly ? nil : calendar.timeZone
        return components
    }

    /// An alarm configuration that has passed validation.
    /// Parsing and building are separate steps
    /// so that every check runs before a proximity alarm's location
    /// goes to Maps.
    private struct ParsedAlarm {
        enum Trigger {
            case relative(minutes: Int)
            case absolute(Date)
            case proximity(Place, EKAlarmProximity, radius: Double)
        }

        enum Place {
            case query(String)
            case coordinate(title: String, CLLocationCoordinate2D)
            /// A street address resolved with the strict geocoder.
            case address(String, title: String?)
        }

        var trigger: Trigger
        var soundName: String?
        var emailAddress: String?
    }

    /// Parses and validates an alarm configuration object without I/O.
    /// Bare integers are minutes before the due date,
    /// the shape accepted before alarms grew structured configurations.
    private static func parsedAlarm(from value: Value) throws -> ParsedAlarm {
        // JSON Schema counts 30.0 as a valid integer for the bare form too.
        switch value {
        case .int(let minutes):
            return ParsedAlarm(trigger: .relative(minutes: minutes))
        case .double(let value) where value.rounded() == value:
            // Int(exactly:) instead of Int(_: an out-of-range integral
            // double is a recoverable error, not a trap.
            guard let minutes = Int(exactly: value) else {
                throw NSError(
                    domain: "RemindersError",
                    code: 4,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Alarm minutes \(value) is out of range."
                    ]
                )
            }
            return ParsedAlarm(trigger: .relative(minutes: minutes))
        case .string(let text):
            switch try RemindersQuery.parseAlarm(text) {
            case .relative(let minutes):
                return ParsedAlarm(trigger: .relative(minutes: minutes))
            case .absolute(let date):
                return ParsedAlarm(trigger: .absolute(date))
            case .clear:
                throw RemindersInputError(
                    code: "invalid_alarm",
                    message: "To remove alarms, pass null for alarms instead of an alarm string."
                )
            }
        default: break
        }
        guard case .object(let config) = value else {
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Invalid alarm configuration. Pass a number of minutes or an object with type relative, absolute, or proximity."
                ]
            )
        }

        // inputSchema is advertised, not enforced: a present `type` of the
        // wrong shape is the caller's choice failing, not the relative
        // default, and the advertised `additionalProperties: false` means
        // unknown keys are errors instead of silently ignored fields.
        let alarmType: String
        switch config["type"] {
        case nil: alarmType = "relative"
        case .string(let type): alarmType = type
        default:
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Alarm type must be a string; expected relative, absolute, or proximity."
                ]
            )
        }

        let allowedKeys: Set<String>
        switch alarmType {
        case "relative":
            allowedKeys = ["type", "minutes", "sound", "emailAddress"]
        case "absolute":
            allowedKeys = ["type", "datetime", "sound", "emailAddress"]
        case "proximity":
            allowedKeys = [
                "type", "proximity", "location", "address", "locationTitle", "latitude",
                "longitude", "radius", "sound", "emailAddress",
            ]
        default:
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Unknown alarm type \(alarmType). Expected relative, absolute, or proximity."
                ]
            )
        }
        if let unknownKey = config.keys.filter({ !allowedKeys.contains($0) }).sorted().first {
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Unknown \(alarmType) alarm property \"\(unknownKey)\"."
                ]
            )
        }

        let trigger: ParsedAlarm.Trigger
        switch alarmType {
        case "relative":
            // JSON Schema counts 30.0 as a valid integer, so bridge an
            // integral double like number() does for radius and coordinates.
            let minutes: Int
            switch config["minutes"] {
            case .some(.int(let value)): minutes = value
            case .some(.double(let value)) where value.rounded() == value:
                guard let asInt = Int(exactly: value) else {
                    throw NSError(
                        domain: "RemindersError",
                        code: 4,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Alarm minutes \(value) is out of range."
                        ]
                    )
                }
                minutes = asInt
            default:
                throw NSError(
                    domain: "RemindersError",
                    code: 4,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Relative alarm requires integer minutes."
                    ]
                )
            }
            trigger = .relative(minutes: minutes)

        case "absolute":
            guard case .string(let datetimeString) = config["datetime"] else {
                throw NSError(
                    domain: "RemindersError",
                    code: 4,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Absolute alarm requires an ISO 8601 datetime string."
                    ]
                )
            }
            // A date-only alarm fires at local midnight.
            guard
                let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(
                    fromISO8601String: datetimeString
                )
            else {
                throw NSError(
                    domain: "RemindersError",
                    code: 4,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Absolute alarm datetime is not a valid ISO 8601 datetime."
                    ]
                )
            }
            trigger = .absolute(
                Calendar.current.normalizedStartDate(
                    from: parsed.date,
                    isDateOnly: parsed.isDateOnly
                )
            )

        case "proximity":
            let place: ParsedAlarm.Place
            if let addressValue = config["address"] {
                guard case .string(let address) = addressValue, !address.isEmpty,
                    config["location"] == nil, config["latitude"] == nil,
                    config["longitude"] == nil
                else {
                    throw RemindersInputError(
                        code: "location_address_conflict",
                        message:
                            "A proximity alarm takes address alone (with an optional locationTitle), not together with location or coordinates."
                    )
                }
                var title: String?
                switch config["locationTitle"] {
                case nil: break
                case .string(let text): title = text
                default:
                    throw RemindersInputError(
                        code: "invalid_location_title",
                        message: "locationTitle must be a string."
                    )
                }
                let radius = try RemindersQuery.validatedGeofenceRadius(
                    Self.number(config["radius"])
                )
                if config["radius"] != nil, Self.number(config["radius"]) == nil {
                    throw RemindersInputError(
                        code: "invalid_location_radius",
                        message: "Proximity alarm radius must be a number of meters."
                    )
                }
                trigger = .proximity(
                    .address(address, title: title),
                    try Self.proximity(config["proximity"]),
                    radius: radius
                )
                return try Self.finishAlarm(ParsedAlarm(trigger: trigger), config: config)
            }
            switch config["location"] {
            case .some(.string(let query)):
                // The two advertised object shapes are alternatives: a
                // query or explicit coordinates, never a mix.
                if config["locationTitle"] != nil
                    || config["latitude"] != nil || config["longitude"] != nil
                {
                    throw NSError(
                        domain: "RemindersError",
                        code: 4,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Proximity alarm takes either location or locationTitle with coordinates, not both."
                        ]
                    )
                }
                // The query is only recorded here;
                // makeAlarm(from:) runs its Maps search.
                place = .query(query)
            case nil:
                guard case .string(let locationTitle) = config["locationTitle"] else {
                    throw NSError(
                        domain: "RemindersError",
                        code: 4,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Proximity alarm requires a location query or a locationTitle with coordinates."
                        ]
                    )
                }
                guard
                    let latitude = Self.number(config["latitude"]),
                    let longitude = Self.number(config["longitude"])
                else {
                    throw NSError(
                        domain: "RemindersError",
                        code: 4,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Proximity alarm requires numeric latitude and longitude alongside locationTitle."
                        ]
                    )
                }
                guard (-90.0 ... 90.0).contains(latitude) else {
                    throw NSError(
                        domain: "RemindersError",
                        code: 4,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Latitude \(latitude) is outside the geographic range of -90 to 90 degrees."
                        ]
                    )
                }
                guard (-180.0 ... 180.0).contains(longitude) else {
                    throw NSError(
                        domain: "RemindersError",
                        code: 4,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Longitude \(longitude) is outside the geographic range of -180 to 180 degrees."
                        ]
                    )
                }
                place = .coordinate(
                    title: locationTitle,
                    CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
                )
            default:
                throw NSError(
                    domain: "RemindersError",
                    code: 4,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Proximity alarm location must be a string."
                    ]
                )
            }
            // EventKit reads a radius of 0 as a request for the system default,
            // so an absent radius stays 0.
            let radius: Double
            switch config["radius"] {
            case nil: radius = 0
            case .int(let value): radius = Double(value)
            case .double(let value): radius = value
            default:
                throw NSError(
                    domain: "RemindersError",
                    code: 4,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Proximity alarm radius must be a number of meters."
                    ]
                )
            }
            guard radius >= 0 else {
                throw NSError(
                    domain: "RemindersError",
                    code: 4,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Radius \(radius) is negative; a geofence radius is zero or more meters."
                    ]
                )
            }

            let alarmProximity = try Self.proximity(config["proximity"])
            trigger = .proximity(place, alarmProximity, radius: radius)

        default:
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Unknown alarm type \(alarmType). Expected relative, absolute, or proximity."
                ]
            )
        }

        return try Self.finishAlarm(ParsedAlarm(trigger: trigger), config: config)
    }

    /// An unsupported proximity string must not fold into .enter;
    /// the geofence would trigger on the wrong side.
    private static func proximity(_ value: Value?) throws -> EKAlarmProximity {
        switch value {
        case nil: return .enter
        case .string("enter"), .string("arriving"): return .enter
        case .string("leave"), .string("leaving"): return .leave
        case .string(let proximity):
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Unknown proximity \"\(proximity)\". Expected enter, leave, arriving, or leaving."
                ]
            )
        default:
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Proximity alarm proximity must be a string: enter or leave."
                ]
            )
        }
    }

    /// Applies the sound and email options every alarm type shares.
    private static func finishAlarm(
        _ alarm: ParsedAlarm,
        config: [String: Value]
    ) throws -> ParsedAlarm {
        var parsedAlarm = alarm

        switch config["sound"] {
        case nil: break
        case .string(let soundName):
            guard Sound(rawValue: soundName) != nil else {
                throw NSError(
                    domain: "RemindersError",
                    code: 4,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Unknown alarm sound \"\(soundName)\"."
                    ]
                )
            }
            parsedAlarm.soundName = soundName
        default:
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Alarm sound must be a string."
                ]
            )
        }

        switch config["emailAddress"] {
        case nil: break
        case .string(let email) where !email.isEmpty:
            parsedAlarm.emailAddress = email
        case .string:
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Alarm emailAddress cannot be empty; omit it to use the default sound alarm."
                ]
            )
        default:
            throw NSError(
                domain: "RemindersError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Alarm emailAddress must be a string."
                ]
            )
        }

        return parsedAlarm
    }

    /// Builds an alarm from a parsed configuration.
    /// A proximity alarm with a location query
    /// resolves it here with a Maps search.
    private static func makeAlarm(from parsedAlarm: ParsedAlarm) async throws -> EKAlarm {
        let alarm: EKAlarm
        switch parsedAlarm.trigger {
        case .relative(let minutes):
            alarm = EKAlarm(relativeOffset: -Double(minutes) * 60)

        case .absolute(let date):
            alarm = EKAlarm(absoluteDate: date)

        case .proximity(let place, let proximity, let radius):
            let title: String
            let coordinate: CLLocationCoordinate2D
            switch place {
            case .query(let query):
                let mapItem = try await Self.searchLocation(query)
                title = mapItem.name ?? query
                #if os(iOS)
                    coordinate = mapItem.location.coordinate
                #else
                    coordinate = mapItem.placemark.coordinate
                #endif
            case .coordinate(let locationTitle, let locationCoordinate):
                title = locationTitle
                coordinate = locationCoordinate
            case .address(let address, let customTitle):
                let match = try await Self.resolveAddress(address)
                title = customTitle ?? match.name ?? match.summary
                coordinate = CLLocationCoordinate2D(
                    latitude: match.latitude,
                    longitude: match.longitude
                )
            }
            let structuredLocation = EKStructuredLocation(title: title)
            structuredLocation.geoLocation = CLLocation(
                latitude: coordinate.latitude,
                longitude: coordinate.longitude
            )
            structuredLocation.radius = radius

            alarm = EKAlarm()
            alarm.proximity = proximity
            alarm.structuredLocation = structuredLocation
        }

        #if os(macOS)
            if let soundName = parsedAlarm.soundName {
                alarm.soundName = soundName
            }

            if let emailAddress = parsedAlarm.emailAddress {
                alarm.emailAddress = emailAddress
            }
        #endif

        return alarm
    }

    /// Geocodes a street address and accepts the result only when it is
    /// unambiguous, precise, and tied to what was typed.
    static func resolveAddress(_ address: String) async throws -> RemindersQuery.GeocodeCandidate {
        let candidates = try await geocode(address)
        do {
            return try RemindersQuery.judgeAddress(query: address, candidates: candidates)
        } catch let rejection as RemindersQuery.GeocodeRejection {
            var message = "\(rejection.message) (\(rejection.code))"
            if rejection.candidates.count > 1 {
                message +=
                    " Candidates: "
                    + rejection.candidates.map { "\($0.summary) [\($0.latitude), \($0.longitude)]" }
                    .joined(separator: "; ")
            }
            throw RemindersInputError(code: rejection.code, message: message)
        }
    }

    #if os(iOS)
        /// MapKit geocoding on iOS, where CLGeocoder is deprecated.
        /// Candidates carry fewer address components than CLPlacemark did, so the street and postal
        /// code come from the full address representation, as in Location.swift.
        @available(iOS 26.0, *)
        private static func geocodeMapKit(
            _ address: String
        ) async throws -> [RemindersQuery.GeocodeCandidate] {
            guard let request = MKGeocodingRequest(addressString: address) else { return [] }
            let items: [MKMapItem]
            do {
                items = try await request.mapItems
            } catch let error as CLError {
                switch error.code {
                case .geocodeFoundNoResult: return []
                case .denied:
                    throw RemindersInputError(
                        code: "location_lookup_denied",
                        message: "The geocoder refused the lookup (location_lookup_denied)."
                    )
                default:
                    throw RemindersInputError(
                        code: "location_lookup_failed",
                        message:
                            "The geocoder failed: \(error.localizedDescription) (location_lookup_failed)."
                    )
                }
            }
            return items.map { item in
                let representations = item.addressRepresentations
                let lines =
                    representations?.fullAddress(includingRegion: true, singleLine: false)?
                    .components(separatedBy: "\n") ?? []
                var region: String?
                if let city = representations?.cityName,
                    let withContext = representations?.cityWithContext,
                    withContext.hasPrefix(city + ",")
                {
                    let rest = String(withContext.dropFirst(city.count + 1))
                        .trimmingCharacters(in: .whitespaces)
                    if !rest.isEmpty { region = rest }
                }
                return RemindersQuery.GeocodeCandidate(
                    name: item.name,
                    thoroughfare: lines.first.flatMap { $0.isEmpty ? nil : $0 },
                    subThoroughfare: nil,
                    locality: representations?.cityName,
                    postalCode: lines.count > 1 ? lines[1].split(separator: " ").last.map(String.init) : nil,
                    administrativeArea: region,
                    country: representations?.regionName,
                    latitude: item.location.coordinate.latitude,
                    longitude: item.location.coordinate.longitude,
                    radiusMeters: nil
                )
            }
        }
    #endif

    /// Apple's geocoder, with a 10-second limit.
    private static func geocode(
        _ address: String
    ) async throws -> [RemindersQuery.GeocodeCandidate] {
        #if os(iOS)
            return try await Self.geocodeMapKit(address)
        #else
            let geocoder = CLGeocoder()
            return try await withThrowingTaskGroup(of: [RemindersQuery.GeocodeCandidate].self) { group in
                group.addTask {
                    do {
                        let placemarks = try await geocoder.geocodeAddressString(address)
                        return placemarks.compactMap { placemark in
                            guard let location = placemark.location else { return nil }
                            return RemindersQuery.GeocodeCandidate(
                                name: placemark.name,
                                thoroughfare: placemark.thoroughfare,
                                subThoroughfare: placemark.subThoroughfare,
                                locality: placemark.locality,
                                postalCode: placemark.postalCode,
                                administrativeArea: placemark.administrativeArea,
                                country: placemark.country,
                                latitude: location.coordinate.latitude,
                                longitude: location.coordinate.longitude,
                                radiusMeters: (placemark.region as? CLCircularRegion)?.radius
                            )
                        }
                    } catch let error as CLError {
                        switch error.code {
                        case .geocodeFoundNoResult: return []
                        case .denied:
                            throw RemindersInputError(
                                code: "location_lookup_denied",
                                message: "The geocoder refused the lookup (location_lookup_denied)."
                            )
                        default:
                            throw RemindersInputError(
                                code: "location_lookup_failed",
                                message:
                                    "The geocoder failed: \(error.localizedDescription) (location_lookup_failed)."
                            )
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(10))
                    geocoder.cancelGeocode()
                    throw RemindersInputError(
                        code: "location_lookup_timeout",
                        message: "The geocoder did not answer within 10 seconds (location_lookup_timeout)."
                    )
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { return [] }
                return result
            }
        #endif
    }

    /// Resolves a free-text location query to a place, the way the Maps
    /// service does, so callers can name a place instead of knowing its
    /// coordinates.
    private static func searchLocation(_ query: String) async throws -> MKMapItem {
        try Task.checkCancellation()
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        let search = MKLocalSearch(request: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                search.start { response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let mapItem = response?.mapItems.first else {
                        continuation.resume(
                            throwing: NSError(
                                domain: "RemindersError",
                                code: 4,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "No location found for \"\(query)\""
                                ]
                            )
                        )
                        return
                    }
                    continuation.resume(returning: mapItem)
                }
            }
        } onCancel: {
            search.cancel()
        }
    }

    /// JSON numbers arrive as `.int` or `.double` depending on whether they
    /// carry a fractional part, so both spell a number here.
    private static func number(_ value: Value?) -> Double? {
        switch value {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    /// Resolves a reminder list by identifier, falling back to a case-insensitive name match.
    private func list(_ arguments: [String: Value]) throws -> EKCalendar {
        let lists = eventStore.calendars(for: .reminder)

        // inputSchema is advertised, not enforced: a present identifier of the
        // wrong shape is the preferred selector failing, not permission to
        // fall through to the name.
        switch arguments["identifier"] {
        case .string(let identifier) where !identifier.isEmpty:
            guard
                let matchingList = lists.first(where: {
                    $0.calendarIdentifier == identifier
                })
            else {
                throw NSError(
                    domain: "RemindersError",
                    code: 3,
                    userInfo: [
                        NSLocalizedDescriptionKey: "No reminder list found with identifier \(identifier)"
                    ]
                )
            }
            try listSelectionStore.selection.require(matchingList)
            return matchingList
        case .string:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Reminder list identifier cannot be empty."
                ]
            )
        case nil:
            break
        default:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Reminder list identifier must be a string."
                ]
            )
        }

        switch arguments["name"] {
        case .string(let name) where !name.isEmpty:
            return try list(named: name)
        case .string:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Reminder list name cannot be empty."
                ]
            )
        case nil:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Reminder list identifier or name is required"
                ]
            )
        default:
            throw NSError(
                domain: "RemindersError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Reminder list name must be a string."
                ]
            )
        }
    }

    /// Resolves a reminder list by identifier or name. Case-insensitive on
    /// names, but ambiguous names are an error rather than a guess, because
    /// several lists can share a name across sources; an identifier from
    /// reminders_lists names exactly one.
    private func list(named name: String) throws -> EKCalendar {
        guard let matchingList = try listIfPresent(named: name) else {
            throw NSError(
                domain: "RemindersError",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey: "No reminder list named \"\(name)\""
                ]
            )
        }
        return matchingList
    }

    /// Resolves a reminder list by identifier or name, or nil when nothing
    /// matches, so callers that fall back to a default can keep doing so.
    /// Ambiguous names still throw; the identifier resolves them.
    private func listIfPresent(named name: String) throws -> EKCalendar? {
        // An identifier is unambiguous even where several lists share a
        // name across sources.
        let allLists = eventStore.calendars(for: .reminder)
        let selection = listSelectionStore.selection
        if let byIdentifier = allLists.first(where: { $0.calendarIdentifier == name }) {
            try selection.require(byIdentifier)
            return byIdentifier
        }
        // A name that matches only lists that aren't shared is an error,
        // not a reason to fall back to another list.
        // Lists that aren't shared don't count when deciding whether a name is ambiguous.
        let matchingLists = try selection.resolve(names: [name], in: allLists)
        switch matchingLists.count {
        case 0:
            return nil
        case 1:
            return matchingLists[0]
        default:
            throw NSError(
                domain: "RemindersError",
                code: 5,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "\(matchingLists.count) reminder lists are named \"\(name)\". Pass the identifier of the one you mean, as returned by reminders_lists."
                ]
            )
        }
    }
}
