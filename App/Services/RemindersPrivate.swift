import Contacts
import EventKit
import Foundation
import MCP

/// The pure half of the private Reminders tools: the setting that gates them, argument
/// validation, request building, and response parsing. It has no ReminderKit calls.
/// Those live in `ReminderKitBridge.m`, which this file reaches by class name, so
/// everything here is unit tested without Apple's private framework.
///
/// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec.
/// See THIRD-PARTY-NOTICES.md. They are the checks on list options (icon names, Groceries locale), the
/// shape of the list, group, pin, and sharee requests, and the messaging-contact classification and
/// resolution. Everything else follows RemCTL's documented behavior.
enum RemindersPrivate {
    /// The setting that turns the private tools on. On until the person turns it off (Oliver, 2026-12-02).
    ///
    /// The private tools carry their own switch, in addition to the per-service "Allow tools that make changes"
    /// and the per-tool switches (see `governingSwitch`). It covers their reads too,
    /// because every one of them goes through the unsupported ReminderKit API.
    /// A person who turned it off keeps it off; only an unset value counts as on.
    static let settingKey = "remindersPrivateEnabled"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: settingKey) as? Bool ?? true
    }

    /// The names of the private tools, which every build lists whether or not the setting is on.
    static let toolNames: Set<String> = [
        "reminders_tags", "reminders_add_link", "reminders_flag", "reminders_get_private",
        "reminders_sections", "reminders_subtasks", "reminders_list_appearance", "reminders_groups",
        "reminders_smart_lists", "reminders_templates", "reminders_restore", "reminders_list_pin",
        "reminders_sharees", "reminders_list_sharing", "reminders_recently_deleted",
        "reminders_flagged", "reminders_urgent", "reminders_assign", "reminders_early_reminder",
        "reminders_messaging_contact", "reminders_attachments", "reminders_attachment_add", "reminders_move",
        "reminders_smart_list_items", "reminders_smart_filter_preview", "reminders_export",
        "reminders_import", "reminders_stats",
    ]

    /// Which of the tools offered to a client count as covering an engine tool.
    ///
    /// The private tools are always listed but refuse every call while the setting is off,
    /// so they cover an engine tool only while it is on.
    /// A tool that the person switches off one by one isn't offered at all, so it covers nothing either:
    /// the engine tool it replaced comes back (see `EngineCatalog.coveredTools`).
    static func coveringTools(among offered: Set<String>, defaults: UserDefaults = .standard) -> Set<String> {
        isEnabled(defaults: defaults) ? offered : offered.subtracting(toolNames)
    }

    static let disabledMessage =
        "Private Reminders features are off. Turn on \"Private Reminders features\" in iMCP+ Settings under Reminders. They use Apple's unsupported ReminderKit framework, which can change in any macOS update."

    /// One call into the bridge.
    struct Request {
        let action: String
        let args: [String: Any]

        var json: String {
            let object: [String: Any] = ["action": action, "args": args]
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: - Argument helpers

    private static func fail(_ code: String, _ message: String) -> RemindersInputError {
        RemindersInputError(code: code, message: message)
    }

    private static func reject(_ args: [String: Any], allowed: Set<String>) throws {
        if let unknown = args.keys.filter({ !allowed.contains($0) }).sorted().first {
            throw fail("unknown_property", "Unknown property \"\(unknown)\".")
        }
    }

    private static func string(_ args: [String: Any], _ key: String, required: Bool = false) throws -> String? {
        guard let raw = args[key], !(raw is NSNull) else {
            if required { throw fail("missing_\(key)", "\(key) is required.") }
            return nil
        }
        guard let value = raw as? String else { throw fail("invalid_\(key)", "\(key) must be a string.") }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if required { throw fail("missing_\(key)", "\(key) is required.") }
            throw fail("invalid_\(key)", "\(key) must not be empty.")
        }
        return trimmed
    }

    /// A whole number in `range`, or nil when it isn't passed. A boolean doesn't count as a number.
    private static func integer(_ args: [String: Any], _ key: String, in range: ClosedRange<Int>) throws -> Int? {
        guard let raw = args[key], !(raw is NSNull) else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.doubleValue.rounded() == number.doubleValue, let value = Int(exactly: number.doubleValue),
            range.contains(value)
        else {
            throw fail(
                "invalid_\(key)",
                "\(key) must be a whole number from \(range.lowerBound) to \(range.upperBound)."
            )
        }
        return value
    }

    private static func bool(_ args: [String: Any], _ key: String) throws -> Bool? {
        guard let raw = args[key], !(raw is NSNull) else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw fail("invalid_\(key)", "\(key) must be true or false.")
        }
        return number.boolValue
    }

    /// An identifier as ReminderKit uses it: a UUID.
    static func identifier(_ args: [String: Any], _ key: String, required: Bool = true) throws -> String? {
        guard let value = try string(args, key, required: required) else { return nil }
        guard UUID(uuidString: value) != nil else {
            throw fail(
                "invalid_\(key)",
                "\(key) must be a reminder or list identifier (a UUID) as the other Reminders tools return it."
            )
        }
        return value
    }

    /// Pass a list by `list` (name) or `list_id`, never both and not neither.
    private static func listSelector(_ args: [String: Any]) throws -> [String: Any] {
        let name = try string(args, "list")
        let id = try identifier(args, "list_id", required: false)
        if name != nil && id != nil { throw fail("conflicting_list", "Pass list or list_id, not both.") }
        guard name != nil || id != nil else { throw fail("missing_list", "Pass list (a name) or list_id.") }
        var out: [String: Any] = [:]
        if let name { out["list"] = name }
        if let id { out["list_id"] = id }
        return out
    }

    private static func oneOf(_ args: [String: Any], _ key: String, _ allowed: [String]) throws -> String {
        guard let value = try string(args, key, required: true)?.lowercased(), allowed.contains(value) else {
            throw fail("invalid_\(key)", "\(key) must be one of: \(allowed.joined(separator: ", ")).")
        }
        return value
    }

    // MARK: - Tags

    static let maxTagLength = 64

    /// A tag as Reminders stores it: no leading `#`, no whitespace.
    static func cleanTag(_ raw: Any) throws -> String {
        guard let text = raw as? String else { throw fail("invalid_tags", "Each tag must be a string.") }
        var tag = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while tag.hasPrefix("#") { tag.removeFirst() }
        guard !tag.isEmpty else { throw fail("invalid_tags", "A tag must not be empty.") }
        guard tag.count <= maxTagLength else {
            throw fail("invalid_tags", "A tag can be at most \(maxTagLength) characters.")
        }
        guard tag.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw fail("invalid_tags", "A tag cannot contain spaces: \"\(tag)\". Reminders tags are single words.")
        }
        return tag
    }

    private static func tagList(_ args: [String: Any], allowEmpty: Bool) throws -> [String] {
        guard let raw = args["tags"], !(raw is NSNull) else {
            throw fail("missing_tags", "tags is required for this action.")
        }
        guard let list = raw as? [Any] else { throw fail("invalid_tags", "tags must be an array of strings.") }
        if list.isEmpty && !allowEmpty { throw fail("invalid_tags", "tags must not be empty.") }
        guard list.count <= 50 else { throw fail("invalid_tags", "At most 50 tags per call.") }
        var seen = Set<String>()
        var out: [String] = []
        for item in list {
            let tag = try cleanTag(item)
            if seen.insert(tag.lowercased()).inserted { out.append(tag) }
        }
        return out
    }

    // MARK: - Request builders, one per tool

    /// Turns one tool call into a bridge request, or throws a clear input error.
    static func request(tool: String, arguments args: [String: Any]) throws -> Request {
        switch tool {
        case "reminders_tags": return try tags(args)
        case "reminders_add_link": return try addLink(args)
        case "reminders_flag": return try flag(args)
        case "reminders_get_private":
            try reject(args, allowed: ["id"])
            return Request(action: "reminder.info", args: ["id": try identifier(args, "id")!])
        case "reminders_flagged", "reminders_urgent":
            try reject(args, allowed: [])
            return Request(action: flaggedAction, args: ["kind": tool == "reminders_urgent" ? "urgent" : "flagged"])
        case recordsTool:
            try reject(args, allowed: ["ids", "fields"])
            return Request(action: recordsAction, args: args)
        case linksTool:
            try reject(args, allowed: ["list_ids"])
            return Request(action: linksAction, args: args)
        case fieldsTool:
            try reject(
                args,
                allowed: [
                    "id", "tagsSet", "linksSet", "linksAdd", "flagged", "urgent", "sectionMode", "sectionName",
                    "sectionID", "newSectionName", "smartListID", "existingSectionIDs", "assign", "unassign", "early",
                    "earlyClear", "messaging",
                ]
            )
            _ = try identifier(args, "id")
            return Request(action: "reminder.fields", args: args)
        case subtaskCreateTool:
            try reject(args, allowed: ["parent_id", "titles"])
            _ = try identifier(args, "parent_id")
            return Request(action: "subtasks.create_many", args: args)
        case cloneTool:
            try reject(args, allowed: ["id", "list_id"])
            _ = try identifier(args, "id")
            _ = try identifier(args, "list_id")
            return Request(action: "reminder.clone", args: args)
        case "reminders_move": return try moveOrder(args)
        case "reminders_assign": return try assign(args)
        case "reminders_early_reminder": return try earlyReminder(args)
        case "reminders_messaging_contact": return try messagingContact(args)
        case "reminders_attachments": return try attachments(args)
        case "reminders_attachment_add": return try attachmentAdd(args)
        case "reminders_sections": return try sections(args)
        case "reminders_subtasks": return try subtasks(args)
        case "reminders_list_appearance": return try appearance(args)
        case "reminders_groups": return try groups(args)
        case "reminders_smart_lists": return try smartLists(args)
        case "reminders_templates": return try templates(args)
        case "reminders_list_pin": return try listPin(args)
        case "reminders_list_sharing": return try sharing(args)
        case "reminders_sharees":
            try reject(args, allowed: ["list", "list_id"])
            return Request(action: "sharees", args: try listSelector(args))
        case "reminders_lists":
            try reject(args, allowed: [])
            return Request(action: "lists.info", args: [:])
        case "reminders_lists_get":
            try reject(args, allowed: ["list_id"])
            return Request(action: "lists.info", args: ["list_id": try identifier(args, "list_id")!])
        case "reminders_lists_create", "reminders_lists_update": return try configureList(tool: tool, args)
        case "reminders_restore":
            try reject(args, allowed: ["id", "list", "list_id"])
            var out: [String: Any] = ["id": try identifier(args, "id")!]
            if args["list"] != nil || args["list_id"] != nil { out.merge(try listSelector(args)) { $1 } }
            return Request(action: "restore", args: out)
        case "reminders_recently_deleted":
            try reject(args, allowed: ["limit", "offset"])
            let limit = try integer(args, "limit", in: 1 ... maxDeletedPage) ?? defaultDeletedPage
            let offset = try integer(args, "offset", in: 0 ... Int(Int32.max)) ?? 0
            return Request(action: deletedAction, args: ["limit": limit, "offset": offset])
        default:
            throw fail("unknown_tool", "Unknown private Reminders tool \(tool).")
        }
    }

    private static func tags(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["action", "id", "tags", "list", "list_id"])
        let action = try oneOf(args, "action", ["list", "add", "set", "remove", "clear"])
        if action == "list" {
            // Without a list, the tags in use across the account.
            if args["list"] == nil && args["list_id"] == nil { return Request(action: accountTagsAction, args: [:]) }
            return Request(action: "tags.list", args: try listSelector(args))
        }
        if args["list"] != nil || args["list_id"] != nil {
            throw fail("invalid_arguments", "list and list_id only apply to action list.")
        }
        var out: [String: Any] = ["mode": action, "id": try identifier(args, "id")!]
        switch action {
        case "clear":
            if args["tags"] != nil { throw fail("invalid_arguments", "clear takes no tags.") }
        case "set": out["tags"] = try tagList(args, allowEmpty: true)
        default: out["tags"] = try tagList(args, allowEmpty: false)
        }
        return Request(action: "tags", args: out)
    }

    /// Schemes Reminders cannot open as a rich link: local files, script, remote shells,
    /// file servers, and sockets. Any other scheme is an app link, which Reminders opens in that app.
    static let blockedLinkSchemes: Set<String> = [
        "about", "afp", "blob", "data", "file", "ftp", "ftps", "javascript", "nfs", "sftp", "smb", "ssh",
        "telnet", "vbscript", "vnc", "ws", "wss",
    ]

    private static func isPrivateIPv4(_ addr: in_addr) -> Bool {
        let ip = UInt32(bigEndian: addr.s_addr)
        let a = Int((ip >> 24) & 0xFF)
        let b = Int((ip >> 16) & 0xFF)
        if a == 0 || a == 10 || a == 127 || a >= 224 { return true }
        if a == 169 && b == 254 { return true }
        if a == 172 && (16 ... 31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 100 && (64 ... 127).contains(b) { return true }
        if a == 198 && (b == 18 || b == 19) { return true }
        return false
    }

    private static func isPrivateIPv6(_ addr: in6_addr) -> Bool {
        let bytes = withUnsafeBytes(of: addr) { Array($0) }
        guard bytes.count == 16 else { return true }
        // Unspecified (::), loopback (::1), and deprecated IPv4-compatible (::a.b.c.d).
        if bytes[0 ..< 12].allSatisfy({ $0 == 0 }) { return true }
        // IPv4-mapped IPv6 (::ffff:0:0/96).
        if bytes[0 ..< 10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            return true
        }
        // NAT64 well-known prefix (64:ff9b::/96) embedding a private IPv4 address.
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b
            && bytes[4 ..< 12].allSatisfy({ $0 == 0 })
        {
            var mapped = in_addr()
            mapped.s_addr =
                (UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15]))
                .bigEndian
            if isPrivateIPv4(mapped) { return true }
        }
        // Link-local (fe80::/10) and deprecated site-local (fec0::/10).
        if bytes[0] == 0xfe && (bytes[1] & 0x80) == 0x80 { return true }
        // Unique local addresses (fc00::/7).
        if (bytes[0] & 0xfe) == 0xfc { return true }
        // Multicast (ff00::/8).
        if bytes[0] == 0xff { return true }
        return false
    }

    private static func isCanonicalIPAddress(_ host: String) -> Bool {
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 { return true }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 { return true }
        return false
    }

    /// Whether a host name or literal is one that must not become a rich link:
    /// loopback, `.local`, or a private or reserved address literal.
    static func isPrivateHost(_ host: String) -> Bool {
        var h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // An IPv6 zone identifier (such as fe80::1%en0) only applies to scoped local addresses.
        if let percent = h.firstIndex(of: "%") {
            let prefix = String(h[..<percent])
            var addr6 = in6_addr()
            if inet_pton(AF_INET6, prefix, &addr6) == 1 { return true }
            h = prefix
        }
        // "localhost." is the same host.
        while h.hasSuffix(".") { h.removeLast() }
        if h.isEmpty || h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local")
            || h.hasSuffix(".internal") || h.hasSuffix(".lan")
        {
            return true
        }
        // inet_pton reads a leading-zero octet as decimal (0177 is 177), while inet_aton
        // readers (resolvers, browsers) read it as octal (0177 is 127). Any inet_aton form
        // whose canonical spelling differs from the input is a disguised address: refuse it.
        var atonAddr = in_addr()
        if inet_aton(h, &atonAddr) == 1 {
            var canonicalBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let canonical =
                inet_ntop(AF_INET, &atonAddr, &canonicalBuffer, socklen_t(canonicalBuffer.count))
                .map { String(cString: $0) }
            if canonical != h { return true }
        }
        var addr4 = in_addr()
        if inet_pton(AF_INET, h, &addr4) == 1 {
            return isPrivateIPv4(addr4)
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, h, &addr6) == 1 {
            return isPrivateIPv6(addr6)
        }
        if h.contains(":") {
            return true
        }
        return false
    }

    /// Validates a rich link: a public http or https address, or an app link with a safe scheme.
    /// This checks the text only. A public-looking name that resolves to a private address
    /// is caught by `verifyResolution`, which `run` calls before the bridge.
    static func validatedLink(_ text: String) throws -> String {
        guard text.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0) && $0.value >= 32 })
        else {
            throw fail("invalid_url", "url must not contain spaces or control characters.")
        }
        guard let components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
            !scheme.isEmpty
        else {
            throw fail("invalid_url", "url must be an absolute URL such as https://example.com.")
        }
        if blockedLinkSchemes.contains(scheme) {
            throw fail("invalid_url", "Reminders cannot show \(scheme): links.")
        }
        if scheme == "http" || scheme == "https" {
            guard let host = components.host, !host.isEmpty else { throw fail("invalid_url", "The URL has no host.") }
            if components.user != nil || components.password != nil {
                throw fail("invalid_url", "Web links must not carry a user name or password.")
            }
            if isPrivateHost(host) {
                throw fail(
                    "invalid_url",
                    "Web links must point at a public host. \(host) is local, private, or reserved."
                )
            }
        }
        guard URL(string: text) != nil else { throw fail("invalid_url", "url is not a valid URL.") }
        return text
    }

    /// The address literals that a host name resolves to, or `nil` when it doesn't resolve.
    static func resolveAddresses(_ host: String) async -> [String]? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_socktype = SOCK_STREAM
                var results: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, &hints, &results) == 0, let first = results else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { freeaddrinfo(first) }
                var addresses: [String] = []
                var entry: UnsafeMutablePointer<addrinfo>? = first
                while let current = entry {
                    var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        current.pointee.ai_addr,
                        current.pointee.ai_addrlen,
                        &buffer,
                        socklen_t(buffer.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        addresses.append(String(cString: buffer))
                    }
                    entry = current.pointee.ai_next
                }
                continuation.resume(returning: addresses)
            }
        }
    }

    /// Refuses a web link whose host name resolves to nothing, or to a local, private, or reserved address.
    /// A link to an address literal, and an app link, need no lookup: `validatedLink` judged them.
    static func verifyResolution(
        of link: String,
        resolver: (String) async -> [String]? = { await RemindersPrivate.resolveAddresses($0) }
    ) async throws {
        guard let components = URLComponents(string: link), let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https", let host = components.host
        else { return }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if isCanonicalIPAddress(bare) {
            if isPrivateHost(bare) {
                throw fail(
                    "invalid_url",
                    "Web links must point at a public host. \(host) is local, private, or reserved."
                )
            }
            return
        }
        guard let addresses = await resolver(bare), !addresses.isEmpty else {
            throw fail("invalid_url", "Web links must point at a public host. \(host) does not resolve.")
        }
        if let blocked = addresses.first(where: { isPrivateHost($0) }) {
            throw fail(
                "invalid_url",
                "Web links must point at a public host. \(host) resolves to \(blocked), which is local, private, or reserved."
            )
        }
    }

    private static func addLink(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["id", "url"])
        let url = try validatedLink(try string(args, "url", required: true)!)
        return Request(action: "link.add", args: ["id": try identifier(args, "id")!, "url": url])
    }

    private static func flag(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["id", "flagged", "urgent"])
        var out: [String: Any] = ["id": try identifier(args, "id")!]
        if let f = try bool(args, "flagged") { out["flagged"] = f }
        if let u = try bool(args, "urgent") { out["urgent"] = u }
        guard out["flagged"] != nil || out["urgent"] != nil else {
            throw fail("missing_change", "Pass flagged, urgent, or both.")
        }
        return Request(action: "flags", args: out)
    }

    private static func sections(_ args: [String: Any]) throws -> Request {
        try reject(
            args,
            allowed: [
                "action", "list", "list_id", "section", "section_id", "name", "id", "smart_list", "smart_list_id",
            ]
        )
        let action = try oneOf(args, "action", ["list", "create", "rename", "delete", "assign", "unassign"])
        var out: [String: Any] = ["mode": action]
        // A smart list target (list action only for now): sections of a custom smart list.
        let smartName = try string(args, "smart_list")
        let smartID = try identifier(args, "smart_list_id", required: false)
        if smartName != nil || smartID != nil {
            if smartName != nil && smartID != nil {
                throw fail("conflicting_smart_list", "Pass smart_list or smart_list_id, not both.")
            }
            guard action == "list" else {
                throw fail(
                    "invalid_arguments",
                    "Smart list sections can be listed here; create one with new_section on reminders_create or reminders_update."
                )
            }
            guard args["list"] == nil, args["list_id"] == nil else {
                throw fail("invalid_arguments", "Pass a smart list or a list, not both.")
            }
            var smartArgs: [String: Any] = [:]
            if let smartName { smartArgs["smart_list"] = smartName }
            if let smartID { smartArgs["smart_list_id"] = smartID }
            return Request(action: "smart_sections.list", args: smartArgs)
        }
        func sectionSelector() throws {
            let name = try string(args, "section")
            let id = try identifier(args, "section_id", required: false)
            if name != nil && id != nil { throw fail("conflicting_section", "Pass section or section_id, not both.") }
            guard name != nil || id != nil else {
                throw fail("missing_section", "Pass section (a name) or section_id.")
            }
            if let name { out["section"] = name }
            if let id { out["section_id"] = id }
        }
        switch action {
        case "list":
            out.merge(try listSelector(args)) { $1 }
        case "create":
            out.merge(try listSelector(args)) { $1 }
            out["name"] = try string(args, "name", required: true)!
        case "rename":
            out.merge(try listSelector(args)) { $1 }
            try sectionSelector()
            out["name"] = try string(args, "name", required: true)!
        case "delete":
            out.merge(try listSelector(args)) { $1 }
            try sectionSelector()
        case "unassign":
            // The reminder's own section is the one it leaves, so no section is named.
            if args["section"] != nil || args["section_id"] != nil || args["list"] != nil || args["list_id"] != nil {
                throw fail("invalid_arguments", "unassign takes only id: the reminder leaves the section it is in.")
            }
            out["id"] = try identifier(args, "id")!
        default:  // assign
            out["id"] = try identifier(args, "id")!
            try sectionSelector()
        }
        return Request(action: "sections", args: out)
    }

    private static func subtasks(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["action", "id", "parent_id", "title", "top_level"])
        let action = try oneOf(args, "action", ["create", "list", "move"])
        switch action {
        case "create":
            return Request(
                action: "subtasks",
                args: [
                    "mode": "create", "parent_id": try identifier(args, "parent_id")!,
                    "title": try string(args, "title", required: true)!,
                ]
            )
        case "list":
            return Request(action: "subtasks", args: ["mode": "list", "parent_id": try identifier(args, "parent_id")!])
        default:
            let top = try bool(args, "top_level") ?? false
            let parent = try identifier(args, "parent_id", required: false)
            if top == (parent != nil) {
                throw fail(
                    "invalid_arguments",
                    "Pass parent_id to nest the reminder, or top_level true to make it a top-level reminder."
                )
            }
            var out: [String: Any] = ["mode": "move", "id": try identifier(args, "id")!, "top_level": top]
            if let parent { out["parent_id"] = parent }
            return Request(action: "subtasks", args: out)
        }
    }

    // MARK: - Assignment, early reminders, messaging contacts, attachments

    private static func moveOrder(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["action", "id", "target_id", "smart_list", "smart_list_id"])
        let action = try oneOf(args, "action", ["first", "last", "before", "after"])
        var out: [String: Any] = ["mode": action, "id": try identifier(args, "id")!]
        if action == "before" || action == "after" {
            out["target_id"] = try identifier(args, "target_id")!
        } else if args["target_id"] != nil {
            throw fail("invalid_arguments", "target_id only applies to before and after.")
        }
        if let smartID = try string(args, "smart_list_id") {
            guard args["smart_list"] == nil else {
                throw fail("invalid_arguments", "Pass smart_list or smart_list_id, not both.")
            }
            _ = try identifier(args, "smart_list_id")
            out["smart_list_id"] = smartID
        } else if args["smart_list"] != nil {
            // Names are resolved to identifiers in `run` before this builder sees the call.
            throw fail(
                "unresolved_smart_list",
                "Pass smart_list_id from reminders_smart_lists."
            )
        }
        return Request(action: "reminder.move_order", args: out)
    }

    /// Resolves a move's smart_list name to its identifier with a read-only bridge call.
    private static func resolvedMoveArguments(
        _ args: [String: Any],
        performer: (Request) async throws -> [String: Any]
    ) async throws -> [String: Any] {
        guard let name = args["smart_list"] as? String else { return args }
        let reply = try await performer(Request(action: "smart_lists", args: ["mode": "list"]))
        let rows =
            (reply["smartLists"] as? [[String: Any]])
            ?? (reply["lists"] as? [[String: Any]])
            ?? (reply["items"] as? [[String: Any]])
            ?? []
        let named = rows.filter {
            (($0["name"] as? String) ?? "").caseInsensitiveCompare(name) == .orderedSame
        }
        guard let only = named.first, named.count == 1, let found = only["id"] as? String else {
            throw fail(
                named.isEmpty ? "not_found" : "ambiguous_smart_list",
                named.isEmpty
                    ? "No custom smart list named \"\(name)\". reminders_smart_lists lists them."
                    : "More than one custom smart list is named \"\(name)\". Pass smart_list_id."
            )
        }
        var out = args
        out.removeValue(forKey: "smart_list")
        out["smart_list_id"] = found
        return out
    }

    private static func assign(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["action", "id", "sharee_id", "address", "name"])
        let action = try oneOf(args, "action", ["set", "clear"])
        var out: [String: Any] = ["mode": action, "id": try identifier(args, "id")!]
        let shareeID = try identifier(args, "sharee_id", required: false)
        let address = try string(args, "address").map(shareAddress)
        let name = try string(args, "name")
        if action == "set" {
            let given = [shareeID != nil, address != nil, name != nil].filter { $0 }.count
            guard given == 1 else {
                throw fail(
                    "invalid_arguments",
                    "set takes exactly one of sharee_id, address, or name. reminders_sharees lists the people on the list."
                )
            }
            if let shareeID { out["sharee_id"] = shareeID }
            if let address { out["address"] = address }
            if let name {
                guard name.count <= 512 else { throw fail("invalid_name", "name must be at most 512 characters.") }
                out["name"] = name
            }
        } else if shareeID != nil || address != nil || name != nil {
            throw fail("invalid_arguments", "clear takes only action and id.")
        }
        return Request(action: "assignment", args: out)
    }

    private static func earlyReminder(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["id", "early_reminder"])
        let id = try identifier(args, "id")!
        let raw = try string(args, "early_reminder", required: true)!
        guard raw.count <= 64 else {
            throw fail("invalid_early_reminder", "early_reminder must be like 15m, 1h, 2d, 1w, 1mo, or clear.")
        }
        switch RemindersRecord.parseEarly(raw) {
        case .clear:
            return Request(action: "early", args: ["id": id, "mode": "clear"])
        case .set(let unitCode, let count):
            return Request(action: "early", args: ["id": id, "mode": "set", "unit": unitCode, "count": count])
        case nil:
            throw fail("invalid_early_reminder", "early_reminder must be like 15m, 1h, 2d, 1w, 1mo, or clear.")
        }
    }

    /// Strings from an array argument, each trimmed, or a clear error. Empty entries are dropped.
    private static func messagingStrings(_ args: [String: Any], _ key: String, maxCount: Int) throws -> [String] {
        guard let raw = args[key], !(raw is NSNull) else { return [] }
        guard let list = raw as? [Any] else { throw fail("invalid_\(key)", "\(key) must be an array of strings.") }
        guard list.count <= maxCount else {
            throw fail("invalid_\(key)", "\(key) takes at most \(maxCount) entries.")
        }
        var out: [String] = []
        for item in list {
            guard let text = item as? String else {
                throw fail("invalid_\(key)", "\(key) must be an array of strings.")
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { out.append(trimmed) }
        }
        return out
    }

    /// Phone numbers and email addresses as handles: at most 50 each, none empty or overlong.
    private static func handleList(_ args: [String: Any], _ key: String) throws -> [String] {
        var out: [String] = []
        for text in try messagingStrings(args, key, maxCount: 50) {
            guard text.count <= 254 else {
                throw fail("invalid_\(key)", "Each entry in \(key) is too long to be a phone number or email address.")
            }
            if !out.contains(text) { out.append(text) }
        }
        return out
    }

    private static func messagingContact(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["action", "id", "messaging_contact", "phones", "emails"])
        let action = try oneOf(args, "action", ["set", "clear"])
        let id = try identifier(args, "id")!
        if action == "clear" {
            guard args["messaging_contact"] == nil, args["phones"] == nil, args["emails"] == nil else {
                throw fail("invalid_arguments", "clear takes only action and id.")
            }
            return Request(action: "messaging", args: ["id": id, "mode": "clear", "phones": [], "emails": []])
        }
        // Names in messaging_contact are resolved to handles in `run` before this builder sees the call.
        let phones = try handleList(args, "phones")
        let emails = try handleList(args, "emails")
        guard !phones.isEmpty || !emails.isEmpty else {
            throw fail(
                "invalid_messaging_contact",
                "Pass messaging_contact (names, phone numbers, or email addresses), or phones and emails."
            )
        }
        return Request(action: "messaging", args: ["id": id, "mode": "set", "phones": phones, "emails": emails])
    }

    /// A contact found by name, with every phone number and email address it carries.
    struct MessagingCandidate: Equatable {
        var identifier: String
        var name: String
        var phones: [String]
        var emails: [String]
    }

    /// Looks contacts up by name. The live one reads the Contacts store; tests replace it.
    typealias MessagingLookup = (String) throws -> [MessagingCandidate]

    private static let messagingEmailPattern = "^[^@\\s,]+@[^@\\s,]+\\.[^@\\s,]+$"
    private static let messagingPhonePattern = "^\\+[0-9 ()./-]+$|^[0-9 ()./-]+$"

    /// Whether the text is an email address or a phone number (at least three digits), as RemCTL judges it.
    static func messagingHandleKind(_ text: String) -> String? {
        if text.range(of: messagingEmailPattern, options: .regularExpression) != nil { return "email" }
        let digits = text.filter(\.isNumber).count
        if digits >= 3, text.range(of: messagingPhonePattern, options: .regularExpression) != nil { return "phone" }
        return nil
    }

    /// Splits messaging_contact values into the phone numbers and email addresses they carry and the
    /// names left to look up. A comma joins handles only when every piece is one; otherwise the whole
    /// value is a name, so "Voorhees, John" stays one lookup.
    static func classifyMessaging(_ values: [String]) throws -> (phones: [String], emails: [String], names: [String]) {
        var phones: [String] = []
        var emails: [String] = []
        var names: [String] = []
        var seenPhones = Set<String>()
        var seenEmails = Set<String>()
        func addHandle(_ text: String) {
            guard let kind = messagingHandleKind(text) else {
                if !names.contains(text) { names.append(text) }
                return
            }
            if kind == "email" {
                if seenEmails.insert(text.lowercased()).inserted { emails.append(text) }
            } else if seenPhones.insert(text).inserted {
                phones.append(text)
            }
        }
        for raw in values {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.count <= 512 else {
                throw fail(
                    "invalid_messaging_contact",
                    "Each messaging contact must be a name, phone number, or email address of at most 512 characters."
                )
            }
            let pieces = value.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if pieces.count > 1, pieces.allSatisfy({ messagingHandleKind($0) != nil }) {
                pieces.forEach(addHandle)
            } else {
                addHandle(value)
            }
        }
        return (phones, emails, names)
    }

    /// The handles for each name: the contact whose name matches exactly, or the only contact found.
    /// A contact with no phone number or email address can't be used. Pure apart from the lookup.
    static func resolveMessaging(names: [String], lookup: MessagingLookup) throws -> (
        phones: [String], emails: [String]
    ) {
        var phones: [String] = []
        var emails: [String] = []
        for name in names {
            let found: [MessagingCandidate]
            do {
                found = try lookup(name)
            } catch let error as RemindersInputError {
                throw error
            } catch {
                throw fail("contacts_lookup_failed", "Contacts could not be looked up for \"\(name)\".")
            }
            let usable = found.filter { !$0.phones.isEmpty || !$0.emails.isEmpty }
            let chosen =
                usable.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                ?? (usable.count == 1 ? usable.first : nil)
            guard let chosen else {
                if usable.isEmpty {
                    throw fail(
                        "contact_not_found",
                        "No contact named \"\(name)\" with a phone number or email address."
                    )
                }
                let candidates = usable.prefix(10).map(\.name).joined(separator: ", ")
                throw fail(
                    "contact_ambiguous",
                    "\"\(name)\" matches several contacts: \(candidates). Pass a phone number or email address instead."
                )
            }
            for phone in chosen.phones where !phones.contains(phone) { phones.append(phone) }
            for email in chosen.emails
            where !emails.contains(where: { $0.caseInsensitiveCompare(email) == .orderedSame }) {
                emails.append(email)
            }
        }
        return (phones, emails)
    }

    /// Resolves the names in a messaging_contact call to handles before the request is built.
    /// Calls without messaging_contact, and clear calls, pass through to the builder's own checks.
    private static func resolvedMessagingArguments(_ args: [String: Any], lookup: MessagingLookup) throws -> [String:
        Any]
    {
        guard (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "set",
            args["messaging_contact"] != nil
        else { return args }
        let values = try messagingStrings(args, "messaging_contact", maxCount: 10)
        let classified = try classifyMessaging(values)
        let resolved = try resolveMessaging(names: classified.names, lookup: lookup)
        var phones = try handleList(args, "phones")
        var emails = try handleList(args, "emails")
        for phone in classified.phones + resolved.phones where !phones.contains(phone) { phones.append(phone) }
        for email in classified.emails + resolved.emails
        where !emails.contains(where: { $0.caseInsensitiveCompare(email) == .orderedSame }) { emails.append(email) }
        guard !phones.isEmpty || !emails.isEmpty else {
            throw fail(
                "invalid_messaging_contact",
                "Messaging contacts need at least one phone number or email address."
            )
        }
        var out = args
        out["phones"] = phones
        out["emails"] = emails
        out.removeValue(forKey: "messaging_contact")
        return out
    }

    private static let sharedContactStore = CNContactStore()

    /// Contacts by name from the Contacts store. It never asks for access: without permission it
    /// refuses, and the caller passes a phone number or email address instead.
    static func defaultMessagingLookup(_ name: String) throws -> [MessagingCandidate] {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        // The limited-access case has no name on macOS; it is authorization status 4.
        guard status == .authorized || status.rawValue == 4 else {
            throw fail(
                "contacts_access_required",
                "iMCP+ needs Contacts access to look up \"\(name)\". Allow Contacts for iMCP+ in System Settings > Privacy & Security > Contacts, or pass a phone number or email address instead."
            )
        }
        let store = sharedContactStore
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as CNKeyDescriptor, CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor, CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
        ]
        let contacts: [CNContact]
        if let byIdentifier = try? store.unifiedContact(withIdentifier: name, keysToFetch: keys) {
            contacts = [byIdentifier]
        } else if let byName = try? store.unifiedContacts(
            matching: CNContact.predicateForContacts(matchingName: name),
            keysToFetch: keys
        ) {
            contacts = byName
        } else {
            throw fail("contacts_lookup_failed", "Contacts could not be searched for \"\(name)\".")
        }
        return contacts.prefix(20).map { contact in
            let display = [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            return MessagingCandidate(
                identifier: contact.identifier,
                name: display.isEmpty ? name : display,
                phones: contact.phoneNumbers.map { $0.value.stringValue },
                emails: contact.emailAddresses.map { String($0.value) }
            )
        }
    }

    private static func attachments(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["action", "id", "index"])
        let action = try oneOf(args, "action", ["list", "get"])
        let id = try identifier(args, "id")!
        if action == "list" {
            guard args["index"] == nil else {
                throw fail("invalid_arguments", "index only applies to action get.")
            }
            return Request(action: "attachments.list", args: ["id": id])
        }
        guard let index = try integer(args, "index", in: 0 ... 500) else {
            throw fail(
                "missing_index",
                "index is required for action get. reminders_attachments with action list shows the order."
            )
        }
        return Request(action: "attachments.data", args: ["id": id, "index": index])
    }

    /// The largest image `reminders_attachment_add` accepts, in decoded bytes.
    static let maxImageBytes = 8 * 1024 * 1024

    private static func attachmentAdd(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["id", "mimeType", "data"])
        let id = try identifier(args, "id")!
        let mime = try oneOf(args, "mimeType", ["image/png", "image/jpeg", "image/webp", "image/heic"])
        let raw = try string(args, "data", required: true)!
        guard raw.count <= 12 * 1024 * 1024 else {
            throw fail("image_too_large", "Images can be at most 8 MB after decoding; this data is too long.")
        }
        guard let decoded = Data(base64Encoded: raw) else {
            throw fail("invalid_image_data", "data is not valid base64.")
        }
        guard !decoded.isEmpty else { throw fail("invalid_image_data", "data is empty.") }
        guard decoded.count <= maxImageBytes else {
            throw fail("image_too_large", "Images can be at most 8 MB; this one is \(decoded.count) bytes.")
        }
        let ext = ["image/png": "png", "image/jpeg": "jpg", "image/webp": "webp", "image/heic": "heic"][mime]!
        return Request(
            action: "attachments.add",
            args: ["id": id, "filename": "image.\(ext)", "dataBase64": decoded.base64EncodedString()]
        )
    }

    /// An emblem name as Reminders' own picker writes it, such as `education3`.
    static func isEmblemName(_ text: String) -> Bool {
        guard text.count <= 40, let first = text.unicodeScalars.first, first.properties.isLowercase else {
            return false
        }
        return text.unicodeScalars.allSatisfy {
            ($0.value < 128) && ($0.properties.isLowercase || ("0" ... "9").contains($0) || $0 == "_")
        }
    }

    /// One emoji: a single character whose first scalar is an emoji presentation or emoji symbol.
    static func isSingleEmoji(_ text: String) -> Bool {
        guard text.count == 1, let first = text.unicodeScalars.first else { return false }
        return first.properties.isEmojiPresentation || (first.properties.isEmoji && first.value > 0x238C)
            || text.unicodeScalars.contains { $0.value == 0xFE0F }
    }

    private static func appearance(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["list", "list_id", "icon", "emoji"])
        var out = try listSelector(args)
        let icon = try string(args, "icon")
        let emoji = try string(args, "emoji")
        guard (icon == nil) != (emoji == nil) else {
            throw fail("invalid_arguments", "Pass exactly one of icon or emoji.")
        }
        if let icon {
            guard isEmblemName(icon) else {
                throw fail(
                    "invalid_icon",
                    "icon must be one of Reminders' own emblem names, lowercase letters and digits such as education3. SF Symbol names do not work."
                )
            }
            out["icon"] = icon
        }
        if let emoji {
            guard isSingleEmoji(emoji) else { throw fail("invalid_emoji", "emoji must be a single emoji character.") }
            out["emoji"] = emoji
        }
        return Request(action: "appearance", args: out)
    }

    private static func groups(_ args: [String: Any]) throws -> Request {
        try reject(
            args,
            allowed: [
                "action", "group", "group_id", "name", "add_lists", "list", "list_id", "counts", "position", "sibling",
                "sibling_id",
            ]
        )
        let action = try oneOf(
            args,
            "action",
            ["list", "get", "create", "rename", "delete", "add_list", "remove_list", "move_list"]
        )
        if action != "list", args["counts"] != nil {
            throw fail("invalid_arguments", "counts only applies to action list. get always includes counts.")
        }
        if action != "move_list", args["position"] != nil || args["sibling"] != nil || args["sibling_id"] != nil {
            throw fail("invalid_arguments", "position, sibling, and sibling_id only apply to action move_list.")
        }
        var out: [String: Any] = ["mode": action]
        func groupSelector() throws {
            let name = try string(args, "group")
            let id = try identifier(args, "group_id", required: false)
            if name != nil && id != nil { throw fail("conflicting_group", "Pass group or group_id, not both.") }
            guard name != nil || id != nil else { throw fail("missing_group", "Pass group (a name) or group_id.") }
            if let name { out["group"] = name }
            if let id { out["group_id"] = id }
        }
        switch action {
        case "list":
            if try bool(args, "counts") == true { out["counts"] = true }
        case "get":
            try groupSelector()
        case "move_list":
            try groupSelector()
            out.merge(try listSelector(args)) { $1 }
            let position = try oneOf(args, "position", ["first", "last", "before", "after"])
            out["position"] = position
            let sibling = try string(args, "sibling")
            let siblingID = try identifier(args, "sibling_id", required: false)
            if position == "first" || position == "last" {
                if sibling != nil || siblingID != nil {
                    throw fail("invalid_arguments", "\(position) takes no sibling.")
                }
            } else {
                if sibling != nil && siblingID != nil {
                    throw fail("conflicting_sibling", "Pass sibling or sibling_id, not both.")
                }
                guard sibling != nil || siblingID != nil else {
                    throw fail("missing_sibling", "\(position) needs sibling (a list name) or sibling_id.")
                }
                if let sibling { out["sibling"] = sibling }
                if let siblingID { out["sibling_id"] = siblingID }
            }
        case "create":
            out["name"] = try string(args, "name", required: true)!
            if let raw = args["add_lists"], !(raw is NSNull) {
                guard let names = raw as? [String], !names.isEmpty, names.count <= 50,
                    names.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                else {
                    throw fail("invalid_add_lists", "add_lists must be a non-empty array of list names.")
                }
                out["add_lists"] = names
            }
        case "rename":
            try groupSelector()
            out["name"] = try string(args, "name", required: true)!
        case "delete":
            try groupSelector()
        default:  // add_list, remove_list
            try groupSelector()
            out.merge(try listSelector(args)) { $1 }
        }
        return Request(action: "groups", args: out)
    }

    private static func listPin(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["list", "list_id", "smart_list", "smart_list_id", "pinned"])
        let wantsList = args["list"] != nil || args["list_id"] != nil
        let wantsSmart = args["smart_list"] != nil || args["smart_list_id"] != nil
        if wantsList == wantsSmart {
            throw fail(
                "invalid_arguments",
                "Pass a list (list or list_id) or a custom smart list (smart_list or smart_list_id)."
            )
        }
        var out: [String: Any] = ["pinned": try bool(args, "pinned") ?? true]
        if wantsList {
            out.merge(try listSelector(args)) { $1 }
        } else {
            let name = try string(args, "smart_list")
            let id = try identifier(args, "smart_list_id", required: false)
            if name != nil && id != nil {
                throw fail("conflicting_smart_list", "Pass smart_list or smart_list_id, not both.")
            }
            if let name { out["smart_list"] = name }
            if let id { out["smart_list_id"] = id }
        }
        return Request(action: "list.pin", args: out)
    }

    // MARK: - Recently Deleted

    /// The bridge action that lists Recently Deleted, and the size of a page of it.
    static let deletedAction = "deleted"
    static let defaultDeletedPage = 100
    static let maxDeletedPage = 500

    /// One page of the Recently Deleted rows that the list gate kept, with how many there are in all
    /// and how many the gate left out (their list is hidden, or ReminderKit can't name it while a list is hidden).
    static func pageOfDeleted(_ result: [String: Any], limit: Int, offset: Int) -> [String: Any] {
        let rows = (result["deleted"] as? [[String: Any]]) ?? []
        let page = offset < rows.count ? Array(rows[offset ..< min(offset + limit, rows.count)]) : []
        let next = offset + page.count
        var out = result
        out["deleted"] = page
        out["count"] = page.count
        out["total"] = rows.count
        out["offset"] = offset
        out["limit"] = limit
        out["hasMore"] = next < rows.count
        out["nextOffset"] = next < rows.count ? next as Any : NSNull()
        if out["leftOut"] == nil { out["leftOut"] = 0 }
        return out
    }

    // MARK: - Sharing a list

    /// The bridge action that invites or removes a person, and the one that only checks such a call.
    static let sharingAction = "sharing"
    static let sharingPreviewAction = "sharing.preview"

    /// An email address or phone number to invite, trimmed, or a clear error.
    /// iCloud finds the person by it, so it must look like one or the other.
    static func shareAddress(_ text: String) throws -> String {
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.lowercased().hasPrefix("mailto:") { address.removeFirst(7) }
        guard address.count <= 254, address.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else {
            throw fail("invalid_address", "address must be an email address or a phone number.")
        }
        if address.contains("@") {
            let parts = address.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."),
                !parts[1].hasSuffix("."), address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
            else {
                throw fail("invalid_address", "\"\(address)\" isn't an email address.")
            }
            return address
        }
        let allowed = CharacterSet(charactersIn: "0123456789+-(). ")
        let digits = address.filter(\.isNumber).count
        guard address.unicodeScalars.allSatisfy({ allowed.contains($0) }), (7 ... 15).contains(digits) else {
            throw fail("invalid_address", "address must be an email address or a phone number.")
        }
        return address
    }

    private static func sharing(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["action", "list", "list_id", "address", "sharee_id"])
        let action = try oneOf(args, "action", ["invite", "remove"])
        var out: [String: Any] = ["mode": action]
        out.merge(try listSelector(args)) { $1 }
        let address = try string(args, "address").map(shareAddress)
        if action == "invite" {
            if args["sharee_id"] != nil {
                throw fail("invalid_arguments", "invite takes an address, not sharee_id.")
            }
            guard let address else { throw fail("missing_address", "Pass the address (email or phone) to invite.") }
            out["address"] = address
        } else {
            let shareeID = try identifier(args, "sharee_id", required: false)
            if (address == nil) == (shareeID == nil) {
                throw fail(
                    "invalid_arguments",
                    "Pass sharee_id (from reminders_sharees) or the person's address, not both."
                )
            }
            if let address { out["address"] = address }
            if let shareeID { out["sharee_id"] = shareeID }
        }
        return Request(action: sharingAction, args: out)
    }

    /// What the person sees on the Mac before a list is shared with someone or someone is removed.
    /// `preview` is the bridge's check of the same call, which names the list and the person.
    static func sharingConfirmation(
        _ request: Request,
        preview: [String: Any],
        clientName: String?
    ) -> OutboundConfirmationRequest {
        let invite = request.args["mode"] as? String == "invite"
        let list = preview["list"] as? [String: Any]
        let listName = (list?["name"] as? String) ?? (request.args["list"] as? String) ?? ""
        let listID = (list?["id"] as? String) ?? (request.args["list_id"] as? String)
        let address = (preview["address"] as? String) ?? (request.args["address"] as? String) ?? ""
        var details: [OutboundConfirmationRequest.Detail] = [.init(label: "List", value: listName)]
        if let listID { details.append(.init(label: "List ID", value: listID, isIdentifier: true)) }
        if let name = preview["name"] as? String, !name.isEmpty { details.append(.init(label: "Person", value: name)) }
        details.append(.init(label: invite ? "Invite" : "Remove", value: address))
        details.append(
            .init(
                label: "What happens",
                value: invite
                    ? "They are added to the list's iCloud share and can see and change its reminders."
                    : "They are taken out of the list's iCloud share and lose access to its reminders."
            )
        )
        return OutboundConfirmationRequest(
            action: invite ? "Invite to List" : "Remove from List",
            clientName: clientName,
            details: details
        )
    }

    /// Checks a sharing call with the bridge, asks the person on the Mac, and only then makes the change.
    /// A person who is already in the share is reported without asking, since nothing would change.
    static func shareWithApproval(
        _ request: Request,
        performer: (Request) async throws -> [String: Any],
        confirmer: any OutboundConfirming,
        clientName: String?
    ) async throws -> [String: Any] {
        let preview = try await performer(Request(action: sharingPreviewAction, args: request.args))
        if preview["alreadyDone"] as? Bool == true { return preview }
        let confirmation = sharingConfirmation(request, preview: preview, clientName: clientName)
        return try await confirmer.approve(confirmation) { try await performer(request) }
    }

    /// The list options that `reminders_lists_create` and `reminders_lists_update` pass on to ReminderKit.
    static let listOptionKeys: Set<String> = [
        "symbol", "emoji", "group", "group_id", "groceries", "standard", "grocery_locale", "ungroup",
    ]

    /// Whether a call to `reminders_lists_create` or `reminders_lists_update` asks for anything that needs ReminderKit.
    static func usesPrivateListOptions(_ args: [String: Any]) -> Bool {
        args.contains { listOptionKeys.contains($0.key) && !($0.value is NSNull) }
    }

    /// The bridge's arguments for the list options in a call, without the list: icon or emoji, Groceries settings,
    /// and group. `standard` and `ungroup` only apply to an update.
    static func listOptions(_ args: [String: Any], isUpdate: Bool) throws -> [String: Any] {
        var out: [String: Any] = [:]
        let symbol = try string(args, "symbol")
        let emoji = try string(args, "emoji")
        if symbol != nil && emoji != nil { throw fail("invalid_arguments", "Pass symbol or emoji, not both.") }
        if let symbol {
            guard RemindersLists.iconNameSet.contains(symbol) else {
                throw fail(
                    "invalid_symbol",
                    "symbol must be one of Reminders' list icon names, such as education3. Run reminders_list_icons for the list. Use emoji for an emoji badge."
                )
            }
            out["icon"] = symbol
        }
        if let emoji {
            guard isSingleEmoji(emoji) else { throw fail("invalid_emoji", "emoji must be a single emoji character.") }
            out["emoji"] = emoji
        }
        let groceries = try bool(args, "groceries")
        let standard = try bool(args, "standard")
        let localeText = try string(args, "grocery_locale")
        if !isUpdate, standard != nil {
            throw fail("invalid_arguments", "standard only applies to reminders_lists_update.")
        }
        if groceries == true && standard == true {
            throw fail("invalid_arguments", "Pass groceries or standard, not both.")
        }
        if standard == true && localeText != nil {
            throw fail("invalid_arguments", "grocery_locale can't be combined with standard.")
        }
        if groceries == false || standard == false {
            throw fail(
                "invalid_arguments",
                "groceries and standard take true. To leave Groceries mode, pass standard true on an update."
            )
        }
        var locale: String?
        if let localeText {
            guard let normalized = RemindersLists.normalizedGroceryLocale(localeText) else {
                throw fail("invalid_grocery_locale", "grocery_locale must look like en_US or it_IT.")
            }
            locale = normalized
        }
        if groceries == true {
            out["groceries"] = true
            out["grocery_locale"] = locale ?? RemindersLists.defaultGroceryLocale
        } else if standard == true {
            out["groceries"] = false
        } else if let locale {
            out["grocery_locale"] = locale
        }
        let group = try string(args, "group")
        let groupID = try identifier(args, "group_id", required: false)
        let ungroup = try bool(args, "ungroup")
        if group != nil && groupID != nil { throw fail("conflicting_group", "Pass group or group_id, not both.") }
        if !isUpdate, ungroup != nil {
            throw fail("invalid_arguments", "ungroup only applies to reminders_lists_update.")
        }
        if ungroup == true && (group != nil || groupID != nil) {
            throw fail("invalid_arguments", "Pass a group or ungroup, not both.")
        }
        if ungroup == false { throw fail("invalid_arguments", "ungroup takes true.") }
        if let group { out["group"] = group }
        if let groupID { out["group_id"] = groupID }
        if ungroup == true { out["ungroup"] = true }
        return out
    }

    private static func configureList(tool: String, _ args: [String: Any]) throws -> Request {
        try reject(args, allowed: listOptionKeys.union(["list_id"]))
        var out = try listOptions(args, isUpdate: tool == "reminders_lists_update")
        guard !out.isEmpty else { throw fail("nothing_to_change", "Pass at least one list option.") }
        out["list_id"] = try identifier(args, "list_id")!
        return Request(action: "list.configure", args: out)
    }

    /// The filter payload Reminders stores for a custom smart list.
    static func tagFilter(_ tags: [String]) -> [String: Any] {
        ["hashtags": ["hashtags": ["operation": "or", "include": tags, "exclude": [String]()]]]
    }

    private static func smartLists(_ args: [String: Any]) throws -> Request {
        try reject(args, allowed: ["action", "name", "tags", "filter", "smart_list", "smart_list_id"])
        let action = try oneOf(args, "action", ["list", "get", "create", "edit", "delete"])
        var out: [String: Any] = ["mode": action]
        func validatedFilter() throws -> [String: Any] {
            guard let filter = args["filter"] as? [String: Any] else {
                throw fail(
                    "invalid_filter",
                    "filter must be a JSON object in Reminders' smart-list filter format."
                )
            }
            try RemindersSmartFilter.validate(filter)
            return filter
        }
        func selector() throws {
            let name = try string(args, "smart_list")
            let id = try identifier(args, "smart_list_id", required: false)
            if name != nil && id != nil {
                throw fail("conflicting_smart_list", "Pass smart_list or smart_list_id, not both.")
            }
            guard name != nil || id != nil else {
                throw fail("missing_smart_list", "Pass smart_list (a name) or smart_list_id.")
            }
            if let name { out["smart_list"] = name }
            if let id { out["smart_list_id"] = id }
        }
        switch action {
        case "list":
            guard args["smart_list"] == nil, args["smart_list_id"] == nil, args["name"] == nil,
                args["filter"] == nil, args["tags"] == nil
            else {
                throw fail("invalid_arguments", "list takes no other properties.")
            }
        case "create":
            out["name"] = try string(args, "name", required: true)!
            let hasFilter = args["filter"] != nil && !(args["filter"] is NSNull)
            let hasTags = args["tags"] != nil && !(args["tags"] is NSNull)
            guard hasFilter != hasTags else { throw fail("invalid_arguments", "Pass exactly one of tags or filter.") }
            if hasTags {
                out["filter"] = tagFilter(try tagList(args, allowEmpty: false))
            } else {
                out["filter"] = try validatedFilter()
            }
        case "edit":
            try selector()
            out["filter"] = try validatedFilter()
        default:  // get, delete
            try selector()
        }
        return Request(action: "smart_lists", args: out)
    }

    private static func templates(_ args: [String: Any]) throws -> Request {
        try reject(
            args,
            allowed: ["action", "name", "list", "list_id", "include_completed", "template", "template_id"]
        )
        let action = try oneOf(args, "action", ["list", "get", "create", "apply", "delete"])
        var out: [String: Any] = ["mode": action]
        switch action {
        case "list": break
        case "create":
            out["name"] = try string(args, "name", required: true)!
            out.merge(try listSelector(args)) { $1 }
            out["include_completed"] = try bool(args, "include_completed") ?? false
        default:
            let name = try string(args, "template")
            let id = try identifier(args, "template_id", required: false)
            if name != nil && id != nil {
                throw fail("conflicting_template", "Pass template or template_id, not both.")
            }
            guard name != nil || id != nil else {
                throw fail("missing_template", "Pass template (a name) or template_id.")
            }
            if let name { out["template"] = name }
            if let id { out["template_id"] = id }
        }
        return Request(action: "templates", args: out)
    }

    // MARK: - Responses

    /// Reads the bridge's JSON reply: the result object, or a thrown error that carries ReminderKit's code.
    static func parse(response text: String) throws -> [String: Any] {
        guard let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let ok = object["ok"] as? Bool
        else {
            throw fail("bridge_failed", "The ReminderKit bridge returned something unreadable.")
        }
        if ok { return object["result"] as? [String: Any] ?? [:] }
        let error = object["error"] as? [String: Any]
        throw fail(
            error?["code"] as? String ?? "bridge_failed",
            error?["message"] as? String ?? "The ReminderKit bridge failed."
        )
    }

    /// Whether a write read back as intended. A result without `verified` counts as unverified.
    static func isVerified(_ result: [String: Any]) -> Bool {
        (result["verified"] as? Bool) == true
    }

    /// The result as clients see it: the bridge's fields, `verified` always present, and a
    /// warning when the readback did not confirm the change.
    static func shape(_ result: [String: Any], isWrite: Bool) -> [String: Any] {
        var out = result
        guard isWrite else { return out }
        let verified = isVerified(result)
        out["verified"] = verified
        if !verified {
            out["warning"] =
                "Reminders accepted the change, but reading it back did not confirm it. Check the reminder in Reminders before relying on it."
        }
        return out
    }

    /// The actions that only read, for each private tool that also changes things.
    /// They stay available while "Allow tools that make changes" is off.
    static let readActions: [String: [String]] = [
        "reminders_tags": ["list"],
        "reminders_sections": ["list"],
        "reminders_subtasks": ["list"],
        "reminders_groups": ["list", "get"],
        "reminders_smart_lists": ["list", "get"],
        "reminders_templates": ["list", "get"],
    ]

    /// The tools that only read, whatever they are called with.
    static let readOnlyTools: Set<String> = [
        "reminders_get_private", "reminders_sharees", "reminders_lists", "reminders_lists_get",
        "reminders_recently_deleted", "reminders_flagged", "reminders_urgent", "reminders_records", "reminders_links",
        "reminders_attachments", "reminders_smart_list_items", "reminders_smart_filter_preview",
        "reminders_export", "reminders_stats",
    ]

    /// Which tool calls write. `list` and `get` style calls only read.
    /// Anything else writes, so a missing or unknown action counts as a write.
    static func isWrite(tool: String, arguments args: [String: Any]) -> Bool {
        if readOnlyTools.contains(tool) { return false }
        guard let reads = readActions[tool], let action = normalizedAction(args) else { return true }
        return !reads.contains(action)
    }

    /// Whether "Allow tools that make changes" is on for Reminders, which it is until the person turns it off.
    static func writesEnabled(in defaults: UserDefaults) -> Bool {
        ServiceWrites.isEnabled(serviceID: "RemindersService", defaultValue: true, defaults: defaults)
    }

    /// The action the way validation reads it: trimmed and lowercased.
    /// The gate and the write check must see the same value the bridge acts on.
    static func normalizedAction(_ args: [String: Any]) -> String? {
        (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: - Calling the bridge

    /// Concurrent queue: `IMCPReminderKitBridge` serializes ReminderKit access under `bridgeLock()`
    /// and temporarily releases it during the 60s `saveShare` wait via `rkBridgeWithoutLock`.
    private static let queue = DispatchQueue(
        label: "com.amesconsulting.imcp.reminderkit",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Runs one request on the bridge queue and returns the parsed result.
    /// The caller can cancel, and a bridge that never answers times out:
    /// the caller is freed with an honest error instead of hanging forever.
    static func perform(_ request: Request) async throws -> [String: Any] {
        guard let bridge = NSClassFromString("IMCPReminderKitBridge") as AnyObject? else {
            throw fail("bridge_missing", "This build of iMCP+ does not include the ReminderKit bridge.")
        }
        let json = request.json
        let holder = BridgeResumeHolder()
        return try await withTaskCancellationHandler {
            let reply: String = try await withCheckedThrowingContinuation { continuation in
                let box = BridgeResumeBox(continuation)
                guard holder.store(box) else {
                    box.resume(throwing: CancellationError())
                    return
                }
                let watchdog = Task {
                    try? await Task.sleep(for: .seconds(120))
                    box.resume(
                        throwing: fail(
                            "bridge_timeout",
                            "ReminderKit did not answer within 120 seconds. iMCP+ may have wedged against Reminders; restart iMCP+ and Reminders, then try again."
                        )
                    )
                }
                box.setWatchdog(watchdog)
                queue.async {
                    // perform: returns an alloc-init string which the Swift
                    // perform wrapper autoreleases into the active pool:
                    // drain promptly and copy the bytes out while the NSString
                    // is still alive. A bridged Swift string can share the
                    // NSString buffer, so using it after drain is a UAF.
                    let reply: String = autoreleasepool {
                        let unmanaged = bridge.perform(Selector(("perform:")), with: json)
                        return (unmanaged?.takeUnretainedValue() as? NSString)
                            .flatMap { $0.utf8String }
                            .map { String(cString: $0) } ?? ""
                    }
                    box.resume(returning: reply)
                }
            }
            return try parse(response: reply)
        } onCancel: {
            holder.cancel()?.resume(throwing: CancellationError())
        }
    }

    /// One bridge continuation, resumed exactly once by whichever of the
    /// result, the cancellation, or the watchdog gets there first.
    private final class BridgeResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Error>?
        private var watchdog: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<String, Error>) {
            self.continuation = continuation
        }

        func setWatchdog(_ task: Task<Void, Never>) {
            lock.lock()
            let alreadyResumed = continuation == nil
            if !alreadyResumed { watchdog = task }
            lock.unlock()
            if alreadyResumed { task.cancel() }
        }

        func resume(returning value: String) { take()?.resume(returning: value) }

        func resume(throwing error: Error) { take()?.resume(throwing: error) }

        private func take() -> CheckedContinuation<String, Error>? {
            lock.lock()
            let taken = continuation
            continuation = nil
            let task = watchdog
            watchdog = nil
            lock.unlock()
            task?.cancel()
            return taken
        }
    }

    /// Hands the resume box to the cancellation handler, which is registered
    /// before the continuation exists.
    private final class BridgeResumeHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: BridgeResumeBox?
        private var cancelled = false

        /// Returns `false` if cancellation already fired before `box` was stored.
        func store(_ box: BridgeResumeBox) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            stored = box
            return true
        }

        func cancel() -> BridgeResumeBox? {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            return stored
        }
    }

    /// The per-tool Settings switch that governs a private tool call, or nil for a read.
    ///
    /// A private write that changes the same thing as a public tool is gated by that
    /// tool's switch, as `reminders_complete` is by `reminders_update`. Turning off
    /// `reminders_update` therefore also turns off flagging, tagging, linking, nesting, and
    /// assigning a reminder to a section.
    static func governingSwitch(tool: String, arguments args: [String: Any]) -> String? {
        let action = normalizedAction(args)
        switch tool {
        case "reminders_flag", "reminders_add_link", "reminders_assign", "reminders_early_reminder",
            "reminders_messaging_contact", "reminders_attachment_add", "reminders_move":
            return "reminders_update"
        case "reminders_import":
            return "reminders_create"
        case "reminders_tags":
            return action == "list" ? nil : "reminders_update"
        case "reminders_subtasks":
            switch action {
            case "list": return nil
            case "create": return "reminders_create"
            default: return "reminders_update"
            }
        case "reminders_sections":
            // Assigning moves a reminder; the other actions reshape a list.
            switch action {
            case "list": return nil
            case "assign", "unassign": return "reminders_update"
            default: return "reminders_lists_update"
            }
        case "reminders_restore": return "reminders_create"
        case "reminders_list_appearance", "reminders_list_pin", "reminders_list_sharing":
            return "reminders_lists_update"
        case "reminders_lists_create": return "reminders_lists_create"
        case "reminders_lists_update": return "reminders_lists_update"
        case "reminders_groups":
            switch action {
            case "create": return "reminders_lists_create"
            case "rename": return "reminders_lists_rename"
            case "delete": return "reminders_lists_delete"
            case "list", "get": return nil
            default: return "reminders_lists_update"
            }
        case "reminders_smart_lists", "reminders_templates":
            switch action {
            case "list", "get": return nil
            case "delete": return "reminders_lists_delete"
            default: return "reminders_lists_create"
            }
        default: return nil
        }
    }

    /// Validates a tool call, runs it, and shapes the result. The setting is checked first,
    /// then the arguments, then the per-tool switch, all before any ReminderKit call.
    /// `performer` is the bridge call and `confirmer` asks the person at the Mac; tests replace both.
    static func run(
        tool: String,
        arguments: [String: Any],
        defaults: UserDefaults = .standard,
        confirmer: any OutboundConfirming = MacOutboundConfirmer(),
        performer: (Request) async throws -> [String: Any] = { try await RemindersPrivate.perform($0) },
        resolver: (String) async -> [String]? = { await RemindersPrivate.resolveAddresses($0) },
        messagingLookup: MessagingLookup = defaultMessagingLookup,
        listGate: ReminderListGate? = nil
    ) async throws -> [String: Any] {
        // An operation_id makes the call at-most-once: the same call replays its first result,
        // a started-but-unfinished one refuses, and one reused for different arguments refuses.
        var journalArgs = arguments
        var journal: (operationID: String, digest: String)?
        if let raw = arguments["operation_id"] {
            guard let operationID = raw as? String, RemindersJournal.operationIDValid(operationID) else {
                throw fail(
                    "invalid_operation_id",
                    "operation_id must be 12 to 128 letters, digits, hyphens, or underscores."
                )
            }
            let digest = RemindersJournal.digest(tool: tool, arguments: arguments)
            switch try RemindersJournal.lookup(operationID: operationID, digest: digest) {
            case .miss:
                journal = (operationID, digest)
            case .replay(let result):
                return result
            case .uncertain:
                throw fail(
                    "operation_uncertain",
                    "This change was already started with the same operation_id. Read the result back, for example with reminders_get, before making another change."
                )
            case .conflict:
                throw fail(
                    "operation_conflict",
                    "operation_id has already been used for a different change. Use a new operation_id."
                )
            }
            journalArgs.removeValue(forKey: "operation_id")
        }
        // Check the setting and per-tool switch before any Contacts or ReminderKit lookup.
        try checkEnabledAndSwitch(tool: tool, arguments: journalArgs, defaults: defaults)
        // Names in a messaging contact are resolved to phone numbers and email addresses first.
        var arguments =
            tool == "reminders_messaging_contact"
            ? try resolvedMessagingArguments(journalArgs, lookup: messagingLookup) : journalArgs
        if tool == "reminders_move" {
            arguments = try await resolvedMoveArguments(arguments, performer: performer)
        }
        let request = try preflight(tool: tool, arguments: arguments, defaults: defaults)
        if tool == "reminders_add_link", let link = request.args["url"] as? String {
            try await verifyResolution(of: link, resolver: resolver)
        }
        // The reminder lists that the person chose not to share stay out of reach here too.
        let gate = listGate ?? .live(defaults: defaults)
        try await gate.check(request, performer: performer)
        // The journal entry is reserved atomically before the change runs, so a concurrent caller
        // with the same operation_id cannot slip through and a crash mid-write replays as uncertain.
        if let journal {
            switch try RemindersJournal.reserveIfAbsent(operationID: journal.operationID, digest: journal.digest) {
            case .miss:
                break
            case .replay(let result):
                return result
            case .uncertain:
                throw fail(
                    "operation_uncertain",
                    "This change was already started with the same operation_id. Read the result back, for example with reminders_get, before making another change."
                )
            case .conflict:
                throw fail(
                    "operation_conflict",
                    "operation_id has already been used for a different change. Use a new operation_id."
                )
            }
        }
        // Inviting someone reaches another person, so it waits for the person at the Mac, every time.
        let reply: [String: Any]
        if request.action == sharingAction {
            reply = try await shareWithApproval(
                request,
                performer: performer,
                confirmer: confirmer,
                clientName: ToolCallContext.clientName
            )
        } else {
            reply = try await performer(request)
        }
        var result = RemindersLists.addingGroupTotals(gate.filter(reply))
        if request.action == accountTagsAction { result = RemindersRecord.accountTags(result) }
        if request.action == deletedAction {
            result = pageOfDeleted(
                result,
                limit: request.args["limit"] as? Int ?? defaultDeletedPage,
                offset: request.args["offset"] as? Int ?? 0
            )
        }
        let shaped = shape(result, isWrite: isWrite(tool: tool, arguments: arguments))
        if let journal {
            try? RemindersJournal.store(operationID: journal.operationID, result: shaped)
        }
        return shaped
    }

    private static func checkEnabledAndSwitch(
        tool: String,
        arguments: [String: Any],
        defaults: UserDefaults
    ) throws {
        guard isEnabled(defaults: defaults) else { throw fail("private_disabled", disabledMessage) }
        if let gate = governingSwitch(tool: tool, arguments: arguments),
            RemindersQuery.isToolDisabled(gate, defaults: defaults)
        {
            throw fail("tool_disabled", "\(tool) is unavailable while \(gate) is disabled.")
        }
    }

    /// What a call needs before it may reach ReminderKit: the setting, valid arguments, and the per-tool switch.
    /// A public tool that also writes through ReminderKit calls this first, so it can refuse before it changes anything.
    static func preflight(
        tool: String,
        arguments: [String: Any],
        defaults: UserDefaults = .standard
    ) throws -> Request {
        guard isEnabled(defaults: defaults) else { throw fail("private_disabled", disabledMessage) }
        let request = try request(tool: tool, arguments: arguments)
        if let gate = governingSwitch(tool: tool, arguments: arguments),
            RemindersQuery.isToolDisabled(gate, defaults: defaults)
        {
            throw fail("tool_disabled", "\(tool) is unavailable while \(gate) is disabled.")
        }
        return request
    }
}

/// Keeps the private Reminders tools to the reminder lists that the person chose to share
/// (Settings, Reminders, "Reminder Lists"), as the public Reminders tools are kept.
///
/// A call that names a reminder or a list outside them is refused before ReminderKit changes anything.
/// A reminder that EventKit can't find, such as a deleted one, is checked by the list that ReminderKit
/// records for it, and refused when ReminderKit can't name one. A smart list whose filter names a hidden list
/// and a template saved from one are refused too, and replies leave out what belongs to hidden lists.
/// While every list is shared, which is the default, nothing here runs.
/// While any is hidden and EventKit can't say which lists exist, every call is refused rather than guessed at.
struct ReminderListGate {
    struct List: CalendarSelectable {
        var identifier: String
        var title: String
        var selectionIdentifier: String { identifier }
        var selectionTitle: String { title }
        var selectionKind: SelectionKind { .reminderList }
    }

    var selection: CalendarSelection
    /// Whether EventKit can say which lists there are.
    var canCheck: Bool
    var lists: () -> [List]
    var listOfReminder: (String) -> List?

    /// The gate for this Mac, with the selection from `defaults`.
    static func live(defaults: UserDefaults) -> ReminderListGate {
        var store = CalendarSelectionStore.reminderLists
        store.defaults = defaults
        let selection = store.selection
        // EventKit is left alone while there is nothing to hide.
        guard selection.hidesAnything else {
            return ReminderListGate(selection: selection, canCheck: true, lists: { [] }, listOfReminder: { _ in nil })
        }
        let eventStore = EKEventStore()
        func list(_ calendar: EKCalendar) -> List {
            List(identifier: calendar.calendarIdentifier, title: calendar.title)
        }
        return ReminderListGate(
            selection: selection,
            canCheck: EKEventStore.authorizationStatus(for: .reminder) == .fullAccess,
            lists: { eventStore.calendars(for: .reminder).map(list) },
            listOfReminder: { (eventStore.calendarItem(withIdentifier: $0) as? EKReminder)?.calendar.map(list) }
        )
    }

    /// Throws unless every reminder and list that the request names is shared.
    func check(
        _ request: RemindersPrivate.Request,
        performer: (RemindersPrivate.Request) async throws -> [String: Any]
    ) async throws {
        guard selection.hidesAnything else { return }
        guard canCheck else {
            throw RemindersInputError(
                code: "lists_unchecked",
                message:
                    "Some reminder lists aren't shared with iMCP+, and iMCP+ can't check which they are "
                    + "until it has full access to Reminders. Allow it in System Settings, under Privacy & Security."
            )
        }
        let args = request.args
        let all = lists()
        for key in ["id", "parent_id", "target_id"] {
            guard let id = args[key] as? String else { continue }
            if let list = listOfReminder(id) {
                try selection.require(list)
            } else {
                // EventKit can't find a deleted reminder, among others, so ReminderKit says which list it is in.
                try await requireSharedList(ofReminder: id, lists: all, performer: performer)
            }
        }
        for key in ["list_id", "sibling_id"] {
            if let id = args[key] as? String,
                let list = all.first(where: { $0.identifier.lowercased() == id.lowercased() })
            {
                try selection.require(list)
            }
        }
        // Lists can share a name, and ReminderKit may pick any of them, so one hidden list refuses the name.
        let names =
            [args["list"] as? String, args["sibling"] as? String].compactMap { $0 }
            + ((args["add_lists"] as? [String]) ?? [])
        for name in names {
            for list in all where list.title.lowercased() == name.lowercased() { try selection.require(list) }
        }
        if request.action == "groups", args["mode"] as? String == "delete" {
            try await requireSharedMembers(of: request, performer: performer)
        }
        try await checkSmartListsAndTemplates(request, lists: all, performer: performer)
    }

    /// The bridge action that reads which list a reminder is in, deleted reminders included. It changes nothing.
    static let reminderListAction = "reminder.list"

    /// Throws unless ReminderKit records the reminder in a shared list.
    /// A reminder whose list ReminderKit can't name is refused, since it could be in a hidden list.
    private func requireSharedList(
        ofReminder id: String,
        lists all: [List],
        performer: (RemindersPrivate.Request) async throws -> [String: Any]
    ) async throws {
        let reply = try await performer(RemindersPrivate.Request(action: Self.reminderListAction, args: ["id": id]))
        guard let listID = reply["listId"] as? String else {
            throw RemindersInputError(
                code: "list_unknown",
                message:
                    "iMCP+ can't tell which reminder list that reminder is in, and some lists aren't shared with iMCP+, "
                    + "so it was left alone. The person using iMCP+ can choose reminder lists in Settings, under Reminders."
            )
        }
        if let list = all.first(where: { $0.identifier.lowercased() == listID.lowercased() }) {
            try selection.require(list)
        } else if !isShared(listID: listID, in: all) {
            throw Self.unsharedList
        }
    }

    static let unsharedList = RemindersInputError(
        code: "list_not_shared",
        message:
            "That belongs to a reminder list that isn't shared with iMCP+. "
            + "The person using iMCP+ can choose reminder lists in Settings, under Reminders."
    )

    /// Whether the list with this identifier is shared. A list that EventKit doesn't know follows the selection.
    func isShared(listID: String, in all: [List]) -> Bool {
        if let list = all.first(where: { $0.identifier.lowercased() == listID.lowercased() }) {
            return selection.isSelected(list.identifier)
        }
        return selection.isSelected(listID)
    }

    /// Whether a smart list's filter names a list that isn't shared, by its identifier or its title anywhere in it.
    /// A tag that has a hidden list's name counts too, so such a filter is refused rather than guessed at.
    func namesHiddenList(_ value: Any, in all: [List]) -> Bool {
        if let text = value as? String {
            let key = text.lowercased()
            if selection.deselected.contains(where: { $0.lowercased() == key }) { return true }
            return all.contains {
                ($0.identifier.lowercased() == key || $0.title.lowercased() == key)
                    && !selection.isSelected($0.identifier)
            }
        }
        if let array = value as? [Any] { return array.contains { namesHiddenList($0, in: all) } }
        if let object = value as? [String: Any] { return object.values.contains { namesHiddenList($0, in: all) } }
        return false
    }

    /// Whether a template was saved from a shared list. One whose list ReminderKit doesn't name isn't.
    func isShared(template: [String: Any], in all: [List]) -> Bool {
        guard let listID = template["sourceListId"] as? String else { return false }
        return isShared(listID: listID, in: all)
    }

    /// Refuses a smart list whose filter names a hidden list, and a template saved from one,
    /// when a call creates, pins, applies, or deletes it.
    private func checkSmartListsAndTemplates(
        _ request: RemindersPrivate.Request,
        lists all: [List],
        performer: (RemindersPrivate.Request) async throws -> [String: Any]
    ) async throws {
        let args = request.args
        let mode = args["mode"] as? String
        if request.action == "smart_lists", (mode == "create" || mode == "edit"), let filter = args["filter"],
            namesHiddenList(filter, in: all)
        {
            throw Self.unsharedList
        }
        let namesSmartList = args["smart_list"] != nil || args["smart_list_id"] != nil
        if namesSmartList,
            request.action == "list.pin"
                || (request.action == "smart_lists" && (mode == "get" || mode == "edit" || mode == "delete"))
        {
            let reply = try await performer(RemindersPrivate.Request(action: "smart_lists", args: ["mode": "list"]))
            let matches = Self.matching((reply["smartLists"] as? [[String: Any]]) ?? [], args, key: "smart_list")
            if matches.contains(where: { namesHiddenList($0["filter"] ?? NSNull(), in: all) }) {
                throw Self.unsharedList
            }
        }
        if request.action == "templates", mode == "apply" || mode == "delete" {
            let reply = try await performer(RemindersPrivate.Request(action: "templates", args: ["mode": "list"]))
            let matches = Self.matching((reply["templates"] as? [[String: Any]]) ?? [], args, key: "template")
            if matches.contains(where: { !isShared(template: $0, in: all) }) { throw Self.unsharedList }
        }
    }

    /// The entries that a call names by `<key>_id`, or by `<key>`, a name matched without regard to case.
    private static func matching(_ entries: [[String: Any]], _ args: [String: Any], key: String)
        -> [[String: Any]]
    {
        if let id = (args[key + "_id"] as? String)?.lowercased() {
            return entries.filter { ($0["id"] as? String)?.lowercased() == id }
        }
        guard let name = (args[key] as? String)?.lowercased() else { return [] }
        return entries.filter { ($0["name"] as? String)?.lowercased() == name }
    }

    /// Deleting a group moves its lists out of it, which changes them, so every one must be shared.
    private func requireSharedMembers(
        of request: RemindersPrivate.Request,
        performer: (RemindersPrivate.Request) async throws -> [String: Any]
    ) async throws {
        let reply = try await performer(RemindersPrivate.Request(action: "groups", args: ["mode": "list"]))
        let name = (request.args["group"] as? String)?.lowercased()
        let id = request.args["group_id"] as? String
        for group in (reply["groups"] as? [[String: Any]]) ?? [] {
            guard (group["id"] as? String) == id || (group["name"] as? String)?.lowercased() == name else { continue }
            let members = (group["lists"] as? [[String: Any]]) ?? []
            if members.contains(where: { !selection.isSelected(($0["id"] as? String) ?? "") }) {
                throw RemindersInputError(
                    code: "group_holds_unshared_lists",
                    message:
                        "The group holds reminder lists that aren't shared with iMCP+, and deleting a group moves its lists out. "
                        + "The person using iMCP+ can choose reminder lists in Settings, under Reminders."
                )
            }
        }
    }

    /// The reply without what belongs to lists that aren't shared: lists, the lists in a group, a reminder,
    /// smart lists whose filter names a hidden list, and templates saved from one or from a list ReminderKit doesn't name.
    func filter(_ result: [String: Any]) -> [String: Any] {
        guard selection.hidesAnything else { return result }
        let all = lists()
        func shared(_ group: [String: Any]) -> [String: Any] {
            var group = group
            if let members = group["lists"] as? [[String: Any]] {
                group["lists"] = members.filter { selection.isSelected(($0["id"] as? String) ?? "") }
            }
            return group
        }
        var out = result
        if let lists = out["lists"] as? [[String: Any]] {
            out["lists"] = lists.filter { selection.isSelected(($0["id"] as? String) ?? "") }
        }
        if let groups = out["groups"] as? [[String: Any]] { out["groups"] = groups.map(shared) }
        if let group = out["group"] as? [String: Any] { out["group"] = shared(group) }
        if let created = out["createdLists"] as? [[String: Any]] {
            out["createdLists"] = created.filter { isShared(listID: ($0["id"] as? String) ?? "", in: all) }
        }
        // A reminder, such as a restored one, is reported only from a shared list.
        if let reminder = out["reminder"] as? [String: Any] {
            let listID = reminder["listId"] as? String
            if listID.map({ !isShared(listID: $0, in: all) }) ?? true { out["reminder"] = NSNull() }
        }
        if let smartLists = out["smartLists"] as? [[String: Any]] {
            out["smartLists"] = smartLists.filter { !namesHiddenList($0["filter"] ?? NSNull(), in: all) }
        }
        if let smartList = out["smartList"] as? [String: Any], namesHiddenList(smartList["filter"] ?? NSNull(), in: all)
        {
            out["smartList"] = NSNull()
            out.removeValue(forKey: "sections")
            out.removeValue(forKey: "manualOrder")
        }
        // Recently Deleted keeps a reminder only when ReminderKit names its list and that list is shared.
        if let deleted = out["deleted"] as? [[String: Any]] {
            let kept = deleted.filter { row in
                guard let listID = row["listId"] as? String else { return false }
                return isShared(listID: listID, in: all)
            }
            out["deleted"] = kept
            out["leftOut"] = deleted.count - kept.count
            if kept.count < deleted.count {
                out["leftOutNote"] =
                    "Some reminder lists aren't shared with iMCP+, so deleted reminders from them, "
                    + "and ones whose list ReminderKit can't name, were left out."
            }
        }
        if let templates = out["templates"] as? [[String: Any]] {
            out["templates"] = templates.filter { isShared(template: $0, in: all) }
        }
        if let template = out["template"] as? [String: Any], let listID = template["sourceListId"] as? String,
            !isShared(listID: listID, in: all)
        {
            out["template"] = NSNull()
        }
        return out
    }
}

/// What `reminders_status` reports: the state of the Reminders tools, built without reading any reminder.
enum RemindersStatus {
    /// How the check of ReminderKit's classes and selectors turned out.
    enum Probe {
        /// It didn't run, for this reason.
        case skipped(String)
        /// The bridge answered with this result.
        case answered([String: Any])
        /// The bridge failed with this error.
        case failed(code: String, message: String)
    }

    /// The reminder lists on this Mac: all of them, and those that the person shares with clients.
    struct ListCounts: Equatable {
        var total: Int
        var shared: Int
    }

    struct Inputs {
        var access: String
        var os: String
        var changesAllowed: Bool
        var privateEnabled: Bool
        /// How many reminder lists this Mac has and how many of them clients may use,
        /// or `nil` when Reminders access doesn't let iMCP+ count them.
        var lists: ListCounts?
        var probe: Probe
        /// Reminders tools that the person switched off.
        var switchedOff: [String]
        var engineBundled: Bool
        var engineTools: Int
        var covered: [EngineCoverage]
        var retired: [EngineRetirement]
    }

    /// The Reminders tools that the person switched off, iMCP's own and the engine's, which share the `reminders_` prefix.
    static func switchedOff(among names: [String], isDisabled: (String) -> Bool) -> [String] {
        names.filter { $0.hasPrefix("reminders_") && isDisabled($0) }
    }

    /// The name that `reminders_status` shows for each EventKit authorization state.
    static func accessName(_ raw: Int) -> String {
        switch raw {
        case 0: "notDetermined"
        case 1: "restricted"
        case 2: "denied"
        case 3: "fullAccess"
        case 4: "writeOnly"
        default: "unknown"
        }
    }

    static func report(_ inputs: Inputs) -> Value {
        let check: Value
        switch inputs.probe {
        case .skipped(let reason):
            check = ["ran": false, "reason": .string(reason)]
        case .failed(let code, let message):
            check = ["ran": false, "error": .string(code), "message": .string(message)]
        case .answered(let result):
            let missingClasses = (result["missingClasses"] as? [String]) ?? []
            let missingSelectors = (result["missingSelectors"] as? [String]) ?? []
            let loaded = result["loaded"] as? Bool ?? false
            check = [
                "ran": true,
                "ok": .bool(loaded && missingClasses.isEmpty && missingSelectors.isEmpty),
                "loaded": .bool(loaded),
                "checked": .int(result["checked"] as? Int ?? 0),
                "missingClasses": .array(missingClasses.map { .string($0) }),
                "missingSelectors": .array(missingSelectors.map { .string($0) }),
            ]
        }
        return [
            "service": "reminders",
            "macOS": .string(inputs.os),
            "access": .string(inputs.access),
            "changesAllowed": .bool(inputs.changesAllowed),
            "lists": inputs.lists.map {
                ["total": .int($0.total), "shared": .int($0.shared), "hidden": .int($0.total - $0.shared)]
            }
                ?? [
                    "total": .null, "shared": .null, "hidden": .null,
                    "note": "Reminders access is needed to count lists.",
                ],
            "privateFeatures": [
                "enabled": .bool(inputs.privateEnabled),
                "reminderKit": check,
            ],
            "switchedOffTools": .array(inputs.switchedOff.sorted().map { .string($0) }),
            "engine": [
                "bundled": .bool(inputs.engineBundled),
                "tools": .int(inputs.engineTools),
                "covered": .array(
                    inputs.covered.sorted { $0.tool < $1.tool }.map {
                        ["tool": .string($0.tool), "by": .array($0.by.map { .string($0) })]
                    }
                ),
                "retired": .array(
                    inputs.retired.sorted { $0.tool < $1.tool }.map {
                        ["tool": .string($0.tool), "replacement": .array($0.replacement.map { .string($0) })]
                    }
                ),
            ],
        ]
    }

    /// The check of ReminderKit's classes and selectors, which looks nothing up in the Reminders store.
    /// It runs only while "Private Reminders features" is on, because loading ReminderKit is part of using it.
    static func probe(
        defaults: UserDefaults = .standard,
        performer: (RemindersPrivate.Request) async throws -> [String: Any] = { try await RemindersPrivate.perform($0) }
    ) async -> Probe {
        guard RemindersPrivate.isEnabled(defaults: defaults) else {
            return .skipped("Turn on Private Reminders features in iMCP+ Settings to check ReminderKit.")
        }
        do {
            return .answered(try await performer(RemindersPrivate.Request(action: "probe", args: [:])))
        } catch let error as RemindersInputError {
            return .failed(code: error.code, message: error.message)
        } catch {
            return .failed(code: "probe_failed", message: "\(error)")
        }
    }
}

// MARK: - Reading many reminders at once

extension RemindersPrivate {
    static let flaggedAction = "reminders.flagged"
    static let recordsAction = "reminders.records"
    static let linksAction = "reminders.links"
    static let accountTagsAction = "tags.all"
    /// The internal tools that the complete record reads through, so a read passes the same checks as any private call.
    /// They are never listed.
    static let recordsTool = "reminders_records"
    static let linksTool = "reminders_links"
    /// Internal tools the create and update writes go through, never listed.
    static let fieldsTool = "reminders_fields"
    static let subtaskCreateTool = "reminders_subtask_create"
    static let cloneTool = "reminders_clone"
    /// The reminders that the bridge reads in one call.
    static let recordBatch = 100

    /// What ReminderKit adds to these reminders, by lowercased identifier, or `nil` and why not.
    /// It never throws: the reminders are still returned from EventKit alone.
    static func details(
        ids: [String],
        fields: [String] = [],
        defaults: UserDefaults = .standard,
        performer: (Request) async throws -> [String: Any] = { try await RemindersPrivate.perform($0) }
    ) async -> (rows: [String: RemindersRecord.Details]?, note: String?) {
        guard isEnabled(defaults: defaults) else { return (nil, RemindersRecord.privateOffNote) }
        var rows: [String: RemindersRecord.Details] = [:]
        var start = 0
        while start < ids.count {
            let batch = Array(ids[start ..< min(start + recordBatch, ids.count)])
            start += recordBatch
            var arguments: [String: Any] = ["ids": batch]
            if !fields.isEmpty { arguments["fields"] = fields }
            do {
                let reply = try await run(
                    tool: recordsTool,
                    arguments: arguments,
                    defaults: defaults,
                    performer: performer,
                    listGate: .open
                )
                rows.merge(RemindersRecord.detailsByID(reply)) { $1 }
            } catch let error as RemindersInputError {
                return (nil, "\(error.message) (\(error.code))")
            } catch {
                return (nil, "ReminderKit could not be read: \(error)")
            }
        }
        return (rows, nil)
    }

    /// The identifiers of the incomplete reminders that carry the flag, or with `urgent` true the urgent state.
    static func flaggedIDs(
        urgent: Bool,
        defaults: UserDefaults = .standard,
        performer: (Request) async throws -> [String: Any] = { try await RemindersPrivate.perform($0) }
    ) async throws -> [String] {
        let reply = try await run(
            tool: urgent ? "reminders_urgent" : "reminders_flagged",
            arguments: [:],
            defaults: defaults,
            performer: performer,
            listGate: .open
        )
        return (reply["ids"] as? [String]) ?? []
    }

    /// The lowercased identifiers of the reminders in these lists with a rich link that matches the query.
    static func linkMatches(
        query: String,
        listIDs: [String],
        defaults: UserDefaults = .standard,
        performer: (Request) async throws -> [String: Any] = { try await RemindersPrivate.perform($0) }
    ) async -> Set<String> {
        guard isEnabled(defaults: defaults), !listIDs.isEmpty else { return [] }
        let reply = try? await run(
            tool: linksTool,
            arguments: ["list_ids": listIDs],
            defaults: defaults,
            performer: performer,
            listGate: .open
        )
        return reply.map { RemindersRecord.linkMatches(query: query, reply: $0) } ?? []
    }
}

extension ReminderListGate {
    /// A gate that checks nothing, for reads whose reminders the caller already limited to the shared lists.
    static var open: ReminderListGate {
        ReminderListGate(selection: CalendarSelection(), canCheck: true, lists: { [] }, listOfReminder: { _ in nil })
    }
}
