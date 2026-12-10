import Foundation
import JSONSchema
import MCP

/// Handles calls to the mobile tools.
///
/// The iOS app implements it with HealthKit and AlarmKit.
/// The Mac app implements it by forwarding calls to the phone
/// or answering from its cache when the phone isn't connected.
protocol MobileBackend: Sendable {
    func call(_ tool: String, _ input: [String: Value]) async throws -> Value
}

struct MobileError: LocalizedError, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    var description: String { message }
}

/// Tool definitions shared by the Mac app and the iOS app.
enum MobileTools {
    static let statusTool = "mobile_status"
    /// The device's error when iOS protects HealthKit data because the device is locked.
    /// The Mac answers such reads from its cache.
    static let lockedMessage = "HealthKit data is protected while the iPhone or iPad is locked."

    static let clinicalTypes = [
        "allergyRecord", "clinicalNoteRecord", "conditionRecord", "coverageRecord", "immunizationRecord",
        "labResultRecord", "medicationRecord", "procedureRecord", "vitalSignRecord",
    ]
    static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    static let statisticsIntervals = ["hour", "day", "week", "month"]
    /// How far back health_statistics looks when the call gives no start.
    static let defaultStatisticsWindow: TimeInterval = 30 * 86_400

    private static let sync =
        "Results include synced_at and stale. When the iPhone or iPad isn't connected, answers come from the Mac's copy of the data it last sent."
    private static let start = JSONSchema.string(
        description: "Start of the date range, as an ISO 8601 timestamp or a YYYY-MM-DD day in the Mac's time zone.",
        format: .dateTime
    )
    private static let end = JSONSchema.string(
        description: "End of the date range, as an ISO 8601 timestamp or a YYYY-MM-DD day. Defaults to now.",
        format: .dateTime
    )
    private static let limit = JSONSchema.integer(
        description: "Maximum number of results. Defaults to 100.",
        minimum: 1,
        maximum: 1000
    )
    private static let identifier = JSONSchema.string(description: "UUID")

    static func all(backend: any MobileBackend) -> [Tool] {
        var seen = Set<String>()
        return MobileDomain.allCases.flatMap { tools(for: $0, backend: backend) }
            .filter { seen.insert($0.name).inserted }
    }

    /// The tools of one service, followed by `mobile_status`,
    /// which every mobile service includes.
    static func tools(for domain: MobileDomain, backend: any MobileBackend) -> [Tool] {
        func tool(
            _ name: String,
            _ description: String,
            _ properties: [String: JSONSchema] = [:],
            required: [String] = [],
            read: Bool = false,
            idempotent: Bool = false,
            destructive: Bool = false,
            loose: Bool = false
        ) -> Tool {
            Tool(
                name: name,
                description: description,
                inputSchema: .object(
                    properties: .init(uniqueKeysWithValues: properties.sorted { $0.key < $1.key }),
                    required: required,
                    additionalProperties: loose ? true : false
                ),
                annotations: annotations(read: read, idempotent: idempotent, destructive: destructive)
            ) { input in
                try await backend.call(name, input)
            }
        }
        let healthType = JSONSchema.string(
            description:
                "HealthKit type, such as stepCount, heartRate, or sleepAnalysis. HKQuantityTypeIdentifier and HKCategoryTypeIdentifier names also work."
        )

        var tools: [Tool]
        switch domain {
        case .health:
            tools = [
                tool(
                    "health_fetch",
                    "Fetch HealthKit samples of one type, newest first. HealthKit doesn't tell apps when read access is denied, so an empty result means no samples or denied access. Raw quantity samples, such as heart rate, need iMCP+ on the iPhone or iPad to be reachable; use health_statistics for daily totals at other times. \(sync)",
                    [
                        "type": healthType, "start": start, "end": end, "limit": limit,
                        "ascending": .boolean(description: "Return the oldest samples first.", default: false),
                    ],
                    required: ["type"],
                    read: true
                ),
                tool(
                    "health_statistics",
                    "Summarize a HealthKit quantity type by hour, day, week, or month: sums for cumulative types such as steps, and average, minimum, and maximum for discrete types such as heart rate. Daily values for the last two years are available when the iPhone or iPad isn't connected. \(sync)",
                    [
                        "type": healthType, "start": start, "end": end,
                        "interval": .string(
                            description: "Bucket size. Defaults to day.",
                            enum: statisticsIntervals.map { .string($0) }
                        ),
                    ],
                    required: ["type"],
                    read: true
                ),
                tool(
                    "workouts_fetch",
                    "Fetch workouts with activity type, duration, energy, and distance, newest first. \(sync)",
                    [
                        "activity_type": .string(
                            description: "HKWorkoutActivityType name, such as running or cycling."
                        ),
                        "start": start, "end": end, "limit": limit,
                    ],
                    read: true
                ),
                tool(
                    "clinical_records_fetch",
                    "Fetch health records from connected health institutions as FHIR JSON. \(sync)",
                    [
                        "type": .string(
                            description: "Clinical record type. Omit for all types.",
                            enum: clinicalTypes.map { .string($0) }
                        ),
                        "start": start, "end": end, "limit": limit,
                    ],
                    read: true
                ),
            ]
        case .alarms:
            let id = JSONSchema.string(
                description:
                    "Optional UUID for the new alarm. A retried call with the same ID returns the existing alarm instead of creating another."
            )
            let title = JSONSchema.string(description: "Text that the alarm shows.")
            tools = [
                tool(
                    "alarms_list",
                    "List the alarms and timers that iMCP+ created on the user's iPhone or iPad. AlarmKit doesn't give apps access to Clock app alarms. When the iPhone or iPad isn't connected, the list is the last state it sent. Results include synced_at and stale.",
                    read: true
                ),
                // Clients reject the whole tool list if a schema's root isn't an object,
                // so `checkAlarmSchedule` enforces the two forms instead of an `anyOf` here.
                tool(
                    "alarms_create",
                    "Schedule an alarm on the user's iPhone or iPad. It sounds even in silent mode and Focus, and the user can cancel it in iMCP+ on that device. Give fire_at for a one-time alarm on a date, or hour and minute for the next occurrence of a time, with optional weekdays to repeat weekly. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    [
                        "id": id, "title": title,
                        "fire_at": .string(
                            description:
                                "Future ISO 8601 timestamp with a time zone. Don't combine it with hour, minute, or weekdays.",
                            format: .dateTime
                        ),
                        "hour": .integer(description: "Needs minute.", minimum: 0, maximum: 23),
                        "minute": .integer(description: "Needs hour.", minimum: 0, maximum: 59),
                        "weekdays": .array(
                            description: "Days to repeat weekly. Needs hour and minute.",
                            items: .string(enum: weekdays.map { .string($0) }),
                            minItems: 1,
                            uniqueItems: true
                        ),
                    ],
                    required: ["title"]
                ),
                tool(
                    "timers_create",
                    "Start a countdown timer on the user's iPhone or iPad that alerts when it ends, even in silent mode and Focus. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    [
                        "id": id, "title": title,
                        "duration_seconds": .integer(description: "Length of the timer.", minimum: 1, maximum: 86_400),
                    ],
                    required: ["title", "duration_seconds"]
                ),
                tool(
                    "alarms_cancel",
                    "Cancel an alarm or timer that iMCP+ on the iPhone or iPad created. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    ["id": identifier],
                    required: ["id"],
                    idempotent: true,
                    destructive: true
                ),
            ]
        case .contacts:
            // The same tools the Mac's Contacts service offers, answered by the phone's Contacts store.
            // `contacts_me` stays Mac-only: iOS has no My Card lookup.
            let contactProperties: [String: JSONSchema] = [
                "givenName": .string(), "familyName": .string(), "organizationName": .string(),
                "jobTitle": .string(), "phoneNumbers": .object(properties: [:], additionalProperties: true),
                "emailAddresses": .object(properties: [:], additionalProperties: true),
                "postalAddresses": .object(properties: [:], additionalProperties: true),
                "birthday": .object(properties: [:], additionalProperties: true),
            ]
            tools = [
                tool(
                    "contacts_search",
                    "Search contacts on the iPhone or iPad by name, phone number, and/or email. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    [
                        "name": .string(description: "Name to search for"),
                        "phone": .string(description: "Phone number to search for"),
                        "email": .string(description: "Email address to search for"),
                        "limit": .integer(description: "Maximum number of contacts to return.", minimum: 1),
                    ],
                    read: true
                ),
                tool(
                    "contacts_list",
                    "List contacts on the iPhone or iPad in a stable order, with limit and offset to page. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    [
                        "limit": .integer(description: "Maximum number of contacts to return.", minimum: 1),
                        "offset": .integer(description: "Number of contacts to skip.", minimum: 0),
                    ],
                    read: true
                ),
                tool(
                    "contacts_update",
                    "Update a contact on the iPhone or iPad. Only provide values for properties that need to be changed. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    contactProperties.merging([
                        "identifier": .string(description: "Unique identifier of the contact to update")
                    ]) { _, new in new },
                    required: ["identifier"],
                    destructive: true
                ),
                tool(
                    "contacts_create",
                    "Create a new contact on the iPhone or iPad with the specified information. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    contactProperties,
                    required: ["givenName"]
                ),
            ]
        case .location:
            tools = [
                tool(
                    "location_current",
                    "Get the iPhone or iPad's current location. When it isn't connected, the last fix it sent is used. Needs iMCP+ on the iPhone or iPad to have been reachable at least once for a cached fix.",
                    read: true
                ),
                tool(
                    "location_geocode",
                    "Convert a postal address to geographic coordinates, using the iPhone or iPad.",
                    ["address": .string(description: "Postal address to geocode")],
                    required: ["address"],
                    read: true
                ),
                tool(
                    "location_reverse-geocode",
                    "Convert geographic coordinates to an address, using the iPhone or iPad.",
                    [
                        "latitude": .number(description: "Latitude"),
                        "longitude": .number(description: "Longitude"),
                    ],
                    required: ["latitude", "longitude"],
                    read: true,
                    loose: true
                ),
            ]
        case .calendar:
            tools = [
                tool(
                    "calendars_list",
                    "List the calendars available on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true
                ),
                tool(
                    "events_fetch",
                    "Get events from the calendars on the iPhone or iPad, with flexible filtering by date range, calendar, and text. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    [
                        "start": start, "end": end,
                        "calendars": .array(description: "Names of calendars to fetch from.", items: .string()),
                        "query": .string(description: "Text to search for in event titles and locations."),
                        "includeAllDay": .boolean(description: "Include all-day events.", default: true),
                        "hasAlarms": .boolean(), "isRecurring": .boolean(),
                    ],
                    read: true,
                    loose: true
                ),
                tool(
                    "events_create",
                    "Create a new calendar event on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    [
                        "title": .string(), "start": start, "end": end,
                        "calendar": .string(description: "Calendar to use."),
                        "location": .string(), "notes": .string(), "url": .string(format: .uri),
                        "isAllDay": .boolean(default: false),
                        "alarms": .array(
                            description: "Alarm configurations for the event.",
                            items: .object(properties: [:], additionalProperties: true)
                        ),
                    ],
                    required: ["title", "start", "end"],
                    loose: true
                ),
                tool(
                    "events_delete",
                    "Delete a calendar event on the iPhone or iPad by identifier. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    [
                        "identifier": .string(description: "The event identifier"),
                        "start": .string(description: "Start date of the occurrence to delete, for recurring events."),
                        "span": .string(description: "thisEvent or futureEvents, for recurring events."),
                    ],
                    required: ["identifier"],
                    idempotent: true,
                    destructive: true
                ),
                tool(
                    "events_update",
                    "Update a calendar event on the iPhone or iPad. Only provide values for properties that need to be changed; pass null to clear title, location, notes, url, or alarms. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    [
                        "identifier": .string(description: "The event identifier"),
                        "occurrence": .string(
                            description: "Start date of the occurrence to update, for recurring events."
                        ),
                        "calendar": .string(description: "Calendar to move the event to."),
                        "span": .string(description: "thisEvent or futureEvents, for recurring events."),
                    ],
                    required: ["identifier"],
                    destructive: true,
                    loose: true
                ),
            ]
        case .reminders:
            // The public EventKit tools only. Private ReminderKit tools, `reminders_show`, and
            // `reminders_status` stay on the Mac, so they are not routed to the phone.
            // Schemas are deliberately loose here: the Mac lists the exact schema and validates
            // against it before forwarding, and the phone's own tool validates again.
            tools = [
                tool(
                    "reminders_lists",
                    "List reminder lists on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_list_icons",
                    "List the icons a reminder list on the iPhone or iPad can use. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_fetch",
                    "Fetch reminders on the iPhone or iPad, optionally from one list. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_today",
                    "List reminders due today on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_upcoming",
                    "List upcoming reminders on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_overdue",
                    "List overdue reminders on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_search",
                    "Search reminders on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_get",
                    "Get one reminder on the iPhone or iPad by identifier. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_lists_get",
                    "Get one reminder list on the iPhone or iPad by identifier. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_resolve_location",
                    "Resolve a reminder location on the iPhone or iPad to coordinates. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "reminders_create",
                    "Create a reminder on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
                tool(
                    "reminders_update",
                    "Update a reminder on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
                tool(
                    "reminders_complete",
                    "Mark a reminder on the iPhone or iPad complete or incomplete. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
                tool(
                    "reminders_delete",
                    "Delete a reminder on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    destructive: true,
                    loose: true
                ),
                tool(
                    "reminders_delete_batch",
                    "Delete several reminders on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    destructive: true,
                    loose: true
                ),
                tool(
                    "reminders_lists_create",
                    "Create a reminder list on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
                tool(
                    "reminders_lists_rename",
                    "Rename a reminder list on the iPhone or iPad, and optionally change its color. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
                tool(
                    "reminders_lists_delete",
                    "Delete a reminder list on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    destructive: true,
                    loose: true
                ),
                tool(
                    "reminders_lists_update",
                    "Update a reminder list on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
            ]
        case .home:
            tools = [
                tool(
                    "homes_list",
                    "List homes, counts, primary home, and authorization status on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "home_export",
                    "Export rooms, zones, accessories, services, scenes, and automations from a home on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "rooms_list",
                    "List rooms in a home on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "zones_list",
                    "List zones in a home on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "accessories_list",
                    "List accessories in a home on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "accessories_get",
                    "Inspect an accessory on the iPhone or iPad and its characteristics. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "characteristics_read",
                    "Read live characteristic values on the iPhone or iPad, one result per UUID. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "scenes_list",
                    "List scenes in a home on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "automations_list",
                    "List automations exposed by HomeKit on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    read: true,
                    loose: true
                ),
                tool(
                    "accessories_identify",
                    "Ask an accessory to identify itself. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    idempotent: true,
                    loose: true
                ),
                tool(
                    "accessories_rename",
                    "Rename an accessory on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    idempotent: true,
                    loose: true
                ),
                tool(
                    "services_rename",
                    "Rename a service within an accessory on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    idempotent: true,
                    loose: true
                ),
                tool(
                    "accessories_assign_room",
                    "Move accessories to a room on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    idempotent: true,
                    loose: true
                ),
                tool(
                    "accessories_remove",
                    "Remove an accessory from its home on the iPhone or iPad. Pairing is required to add it again. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    destructive: true,
                    loose: true
                ),
                tool(
                    "rooms_create",
                    "Create a room on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
                tool(
                    "rooms_rename",
                    "Rename a room on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    idempotent: true,
                    loose: true
                ),
                tool(
                    "rooms_remove",
                    "Remove a room on the iPhone or iPad; its accessories return to the Default Room. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    destructive: true,
                    loose: true
                ),
                tool(
                    "zones_create",
                    "Create a zone on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
                tool(
                    "zones_update",
                    "Rename a zone or change its rooms on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    idempotent: true,
                    loose: true
                ),
                tool(
                    "zones_remove",
                    "Remove a zone on the iPhone or iPad without removing its rooms. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    destructive: true,
                    loose: true
                ),
                tool(
                    "characteristics_write",
                    "Write a characteristic value on the iPhone or iPad after checking its format and limits. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    idempotent: true,
                    loose: true
                ),
                tool(
                    "scenes_create",
                    "Create a scene on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
                tool(
                    "scenes_update",
                    "Rename a scene or set characteristic actions on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    idempotent: true,
                    loose: true
                ),
                tool(
                    "scenes_execute",
                    "Execute a scene on the iPhone or iPad and change its devices. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
                tool(
                    "scenes_remove",
                    "Remove a scene from a home on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    destructive: true,
                    loose: true
                ),
                tool(
                    "automations_update",
                    "Rename an automation or change whether it is enabled on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    idempotent: true,
                    loose: true
                ),
                tool(
                    "automations_remove",
                    "Remove an automation on the iPhone or iPad. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    destructive: true,
                    loose: true
                ),
                tool(
                    "automations_create",
                    "Create an automation on the iPhone or iPad for a timer, characteristic value, sunrise, or sunset. Needs iMCP+ on the iPhone or iPad to be reachable.",
                    loose: true
                ),
            ]
        case .device:
            tools = [
                tool(
                    "device_status",
                    "Read the paired iPhone or iPad's battery level and charging state, whether Low Power Mode is on, and whether Focus is on. Battery level is null while the device reports no level. Focus needs the Focus Status entitlement, which this build doesn't carry, so focus is null with a note until that entitlement is added. \(sync)",
                    read: true
                ),
                tool(
                    "device_motion_activity",
                    "Fetch motion activity intervals (stationary, walking, running, cycling, automotive) from the paired iPhone or iPad for a date range, newest first. Core Motion keeps only the last seven days. \(sync)",
                    ["start": start, "end": end, "limit": limit],
                    read: true
                ),
                tool(
                    "device_location",
                    "Get the paired iPhone or iPad's most recent location fix. A live fix needs iMCP+ open on that device and Location permission (When In Use) turned on; continuous background location isn't tracked. \(sync)",
                    read: true
                ),
            ]
        }
        tools.append(
            tool(
                statusTool,
                "Report whether an iPhone or iPad is paired and connected, and when each service last synced.",
                read: true
            )
        )
        return tools
    }

    /// The service that owns a tool, or nil for `mobile_status`, which all of them share.
    static func domain(of tool: String) -> MobileDomain? {
        switch tool {
        case "health_fetch", "health_statistics", "workouts_fetch", "clinical_records_fetch": return .health
        case "alarms_list", "alarms_create", "timers_create", "alarms_cancel": return .alarms
        case "contacts_search", "contacts_list", "contacts_update", "contacts_create": return .contacts
        case "location_current", "location_geocode", "location_reverse-geocode": return .location
        case "calendars_list", "events_fetch", "events_create", "events_delete", "events_update": return .calendar
        case "reminders_lists", "reminders_list_icons", "reminders_fetch", "reminders_today",
            "reminders_upcoming", "reminders_overdue", "reminders_search", "reminders_get", "reminders_lists_get",
            "reminders_resolve_location", "reminders_create", "reminders_update", "reminders_complete",
            "reminders_delete", "reminders_delete_batch", "reminders_lists_create", "reminders_lists_rename",
            "reminders_lists_delete", "reminders_lists_update":
            return .reminders
        case "homes_list", "home_export", "rooms_list", "rooms_create", "rooms_rename", "rooms_remove",
            "zones_list", "zones_create", "zones_update", "zones_remove", "accessories_list", "accessories_get",
            "accessories_identify", "accessories_rename", "accessories_remove", "accessories_assign_room",
            "characteristics_read", "characteristics_write", "services_rename", "scenes_list", "scenes_create",
            "scenes_update", "scenes_execute", "scenes_remove", "automations_list", "automations_create",
            "automations_update", "automations_remove":
            return .home
        case "device_status", "device_motion_activity", "device_location": return .device
        default: return nil
        }
    }

    /// Domains the phone can answer instead of the Mac, for tools the Mac also lists.
    /// The Mac routes a call to the phone only while the phone reports the domain on.
    static let routedDomains: [MobileDomain] = [.contacts, .location, .calendar, .reminders, .home]

    /// Whether `tool` is one the Mac may route to the phone (see `routedDomains`).
    static func isRouted(_ tool: String) -> Bool {
        guard let domain = domain(of: tool) else { return false }
        return routedDomains.contains(domain)
    }

    /// The short name of a HealthKit type, such as `stepCount`,
    /// from either that name or the framework identifier.
    static func healthTypeName(_ name: String) -> String {
        var name = name
        for prefix in [
            "HKQuantityTypeIdentifier", "HKCategoryTypeIdentifier", "HKClinicalTypeIdentifier",
            "HKCorrelationTypeIdentifier", "HKWorkoutActivityType",
        ] where name.hasPrefix(prefix) {
            name.removeFirst(prefix.count)
        }
        guard let first = name.first else { return name }
        return first.lowercased() + name.dropFirst()
    }

    private static func annotations(read: Bool, idempotent: Bool, destructive: Bool) -> MCP.Tool.Annotations {
        .init(
            readOnlyHint: read,
            destructiveHint: destructive,
            idempotentHint: read || idempotent,
            openWorldHint: false
        )
    }
}

extension MobileTools {
    /// Requires an `alarms_create` call to give either `fire_at`, or `hour` and `minute`.
    static func checkAlarmSchedule(_ input: [String: Value]) throws {
        let hasTime = input["hour"] != nil && input["minute"] != nil
        let hasTimeField = ["hour", "minute", "weekdays"].contains { input[$0] != nil }
        guard input["fire_at"] != nil ? !hasTimeField : hasTime else {
            throw MobileError("Give either fire_at, or hour and minute with optional weekdays.")
        }
    }
}

/// Typed access to validated tool arguments.
struct MobileArguments: Sendable {
    let values: [String: Value]
    init(_ values: [String: Value]) { self.values = values }

    func string(_ key: String) -> String? { values[key]?.stringValue }

    func required(_ key: String) throws -> String {
        guard let value = string(key), !value.isEmpty else { throw MobileError("Missing argument: \(key)") }
        return value
    }

    func int(_ key: String) -> Int? { values[key]?.intValue }

    func bool(_ key: String) -> Bool? { values[key]?.boolValue }

    func strings(_ key: String) -> [String]? { values[key]?.arrayValue?.compactMap(\.stringValue) }

    func limit(default fallback: Int = 100) -> Int { int("limit") ?? fallback }

    /// A timestamp, or the start of a day in the current time zone.
    func date(_ key: String) throws -> Date? {
        guard let text = string(key) else { return nil }
        if let date = Self.parse(text) { return date }
        throw MobileError("\(key) must be an ISO 8601 timestamp or a YYYY-MM-DD day.")
    }

    func uuid(_ key: String) throws -> UUID? {
        guard let text = string(key) else { return nil }
        guard let uuid = UUID(uuidString: text) else { throw MobileError("\(key) must be a UUID.") }
        return uuid
    }

    static func parse(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        if let date = ISO8601DateFormatter().date(from: text) { return date }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.calendar = Calendar(identifier: .gregorian)
        day.timeZone = .current
        day.dateFormat = "yyyy-MM-dd"
        day.isLenient = false
        return day.date(from: text)
    }

    static func format(_ date: Date) -> String { MobileCoding.format(date) }
}

/// The shape of every mobile read result:
/// where the answer came from, when the phone collected it, and whether it is stale.
enum MobileEnvelope {
    enum Source: String { case live, cache }

    /// How old cached data can be before answers mark it stale.
    /// HealthKit wakes the app at most hourly for common types.
    static let staleAfter: [MobileDomain: TimeInterval] = [
        .health: 4 * 3_600,
        .alarms: 3_600,
        .contacts: 86_400,
        .location: 3_600,
        .calendar: 3_600,
        .reminders: 3_600,
        .home: 3_600,
        .device: 3_600,
    ]

    static let emptyHealthNote =
        "No samples were found. HealthKit doesn't tell apps whether read access was denied, so this can also mean that access to this type is off in the Health app or in iMCP+ on the iPhone or iPad."

    static func isStale(_ domain: MobileDomain, syncedAt: Date?, now: Date) -> Bool {
        guard let syncedAt else { return true }
        return now.timeIntervalSince(syncedAt) > staleAfter[domain, default: 3_600]
    }

    static func make(
        domain: MobileDomain,
        source: Source,
        syncedAt: Date?,
        now: Date = Date(),
        results: [Value],
        note: String? = nil
    ) -> Value {
        var object: [String: Value] = [
            "source": .string(source.rawValue),
            "synced_at": syncedAt.map { .string(MobileArguments.format($0)) } ?? .null,
            "stale": .bool(source == .cache && isStale(domain, syncedAt: syncedAt, now: now)),
            "results": .array(results),
        ]
        var notes: [String] = []
        if source == .cache {
            notes.append(
                syncedAt == nil
                    ? "The iPhone or iPad hasn't sent this data to the Mac yet."
                    : "The iPhone or iPad isn't connected, so this is the data it last sent."
            )
        }
        if let note { notes.append(note) }
        if !notes.isEmpty { object["note"] = .string(notes.joined(separator: " ")) }
        return .object(object)
    }
}
