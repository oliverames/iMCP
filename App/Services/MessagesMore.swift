import Foundation
import OSLog

private let log = Logger.service("messages")

/// An argument a Messages tool can't use.
struct MessagesArgumentError: LocalizedError {
    let message: String
    var errorDescription: String? { "Invalid argument: \(message)" }
}

/// Tools that read across conversations: attachments, exports, and the tapbacks each service carries.
extension MessageService {
    @ToolBuilder var moreReadTools: [Tool] {
        Tool(
            name: "messages_attachments",
            description:
                """
                List attachments (photos, videos, audio, stickers, files), newest first, \
                in one conversation (chatId), with people (participants), in a date range, or by kind. \
                Each has its @id for messages_attachment_read, name, kind, encodingFormat, contentSize, \
                and the message it came with (its @id, sender, createdAt, and conversation). \
                Stickers say whether they are a Memoji, Genmoji, a sticker the person made, or an app's.
                """,
            inputSchema: .object(
                properties: [
                    "chatId": .string(description: "Conversation @id from messages_chats"),
                    "participants": .array(
                        description: "Phone numbers, email addresses, or contact names",
                        items: .string()
                    ),
                    "attachmentType": .array(
                        description: "Only these kinds; all kinds if omitted",
                        items: .string(enum: MessagesDecoding.AttachmentKind.allCases.map { .string($0.rawValue) })
                    ),
                    "isFromMe": .boolean(description: "If true, only what I sent; if false, only what others sent"),
                    "start": .string(
                        description: "Start of the date range (inclusive). Local time if no timezone is given",
                        format: .dateTime
                    ),
                    "end": .string(
                        description: "End of the date range (exclusive). A date-only value includes that whole day",
                        format: .dateTime
                    ),
                    "limit": .integer(description: "Maximum attachments to return", default: .int(50)),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Message Attachments",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.activate(offeringUpgrade: false)
            let limit = max(1, min(arguments["limit"]?.intValue ?? 50, 500))
            let participants = try Self.strings("participants", in: arguments)
            let names = MessagesContactNames.isAuthorized ? MessagesContactNames.shared : nil
            var filter = MessagesStore.MessageFilter()
            if let chatID = try Self.string("chatId", in: arguments) { filter.chatGUIDs = [chatID] }
            filter.dateRange = try Self.dateRange(from: arguments)
            filter.isFromMe = arguments["isFromMe"]?.boolValue
            let kinds = try Self.attachmentKinds(from: arguments)
            filter.attachmentKinds = kinds.isEmpty ? Set(MessagesDecoding.AttachmentKind.allCases) : kinds

            let items: [Value] = try self.withStore { store -> [Value] in
                try store.snapshot { () -> [Value] in
                    if !participants.isEmpty {
                        filter.handles = try Self.handles(for: participants, in: store, names: names)
                        guard !filter.handles.isEmpty else { return [] }
                    }
                    let rows = try store.messages(filter, limit: limit)
                    let attachments = try store.attachments(ofMessages: rows.map(\.rowID))
                    var items: [Value] = []
                    for row in rows {
                        for attachment in attachments[row.rowID] ?? []
                        where filter.attachmentKinds.contains(attachment.kind) {
                            guard items.count < limit, case .object(var object) = Self.attachmentObject(attachment)
                            else { continue }
                            var message: [String: Value] = [
                                "@id": .string(row.guid),
                                "sender": Self.person(row.senderHandle, isFromMe: row.isFromMe, names: names),
                            ]
                            if let date = row.date { message["createdAt"] = .string(date.formatted(.iso8601)) }
                            if let chat = row.chatGUID { message["isPartOf"] = ["@id": .string(chat)] }
                            object["message"] = .object(message)
                            items.append(.object(object))
                        }
                    }
                    return items
                }
            }
            log.debug("Listed \(items.count) attachments")
            let result: Value = ["@context": "https://schema.org", "@graph": .array(items)]
            return result
        }

        Tool(
            name: "messages_export",
            description:
                """
                Export one conversation, oldest first, as Markdown or as JSON, \
                with senders' names, replies, reactions, edits, unsent messages, effects, \
                attachments (by name, type, and size), and group events. \
                The export is returned as text; no file is written on this Mac. \
                Narrow long conversations with start and end.
                """,
            inputSchema: .object(
                properties: [
                    "chatId": .string(description: "Conversation @id from messages_chats"),
                    "format": .string(
                        description: "markdown (default) or json",
                        default: "markdown",
                        enum: ["markdown", "json"]
                    ),
                    "start": .string(
                        description: "Start of the date range (inclusive). Local time if no timezone is given",
                        format: .dateTime
                    ),
                    "end": .string(
                        description: "End of the date range (exclusive). A date-only value includes that whole day",
                        format: .dateTime
                    ),
                    "limit": .integer(
                        description: "Maximum messages, counted back from the newest in the range",
                        default: .int(2000)
                    ),
                ],
                required: ["chatId"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Export Conversation",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.activate(offeringUpgrade: false)
            guard let chatID = try Self.string("chatId", in: arguments) else {
                throw MessagesArgumentError(message: "chatId is required")
            }
            let format = try Self.string("format", in: arguments) ?? "markdown"
            guard format == "markdown" || format == "json" else {
                throw MessagesArgumentError(message: "format must be markdown or json")
            }
            let limit = max(1, min(arguments["limit"]?.intValue ?? 2000, 20_000))
            let names = MessagesContactNames.isAuthorized ? MessagesContactNames.shared : nil
            var filter = MessagesStore.MessageFilter()
            filter.chatGUIDs = [chatID]
            filter.dateRange = try Self.dateRange(from: arguments)
            filter.includeEvents = true

            let (chat, messages) = try self.withStore {
                store -> (MessagesStore.ChatRow?, [[String: Value]]) in
                try store.snapshot { () -> (MessagesStore.ChatRow?, [[String: Value]]) in
                    let chat = try store.chatRows(guids: [chatID]).values.first
                    let rows = try store.messages(filter, limit: limit, accept: Self.isWorthShowing)
                    let described = try Self.describe(
                        Array(rows.reversed()),
                        in: store,
                        includeAttachments: true,
                        names: names,
                        attachmentSizes: self.attachmentSizes
                    )
                    return (chat, described)
                }
            }
            guard let chat else {
                throw MessagesArgumentError(message: "no conversation \(chatID) in the Messages database")
            }
            let conversation = Self.conversationObject(chat, names: names)
            if format == "json" {
                var object = conversation
                object["@context"] = "https://schema.org"
                object["hasPart"] = .array(messages.map { .object($0) })
                return Value.object(object)
            }
            let title = conversation["name"]?.stringValue ?? chatID
            let result: Value = [
                "@context": "https://schema.org",
                "@type": "DigitalDocument",
                "name": .string(Self.exportFileName(title)),
                "encodingFormat": "text/markdown",
                "text": .string(Self.markdown(conversation: conversation, messages: messages)),
            ]
            return result
        }

        Tool(
            name: "messages_tapback_types",
            description:
                """
                List the tapbacks (reactions) each service supports, as Apple documents them, \
                with how many of each this Mac's Messages history holds per service, \
                and what iMCP can and can't send.
                """,
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(
                title: "List Tapback Types",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            // The counts are extra: without the database, the documented support still answers.
            let counts = try? self.withStore { store in try store.reactionCounts() }
            return Self.tapbackTypes(observed: counts)
        }
    }

    // MARK: Arguments

    static func string(_ name: String, in arguments: [String: Value]) throws -> String? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let string = value.stringValue else {
            throw MessagesArgumentError(message: "\(name) must be a string")
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func strings(_ name: String, in arguments: [String: Value]) throws -> [String] {
        guard let value = arguments[name], !value.isNull else { return [] }
        guard let items = value.arrayValue else {
            throw MessagesArgumentError(message: "\(name) must be an array of strings")
        }
        return items.compactMap(\.stringValue)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// The `start`/`end` range. Either bound may be given alone; chat.db stores dates as
    /// Int64 nanoseconds since 2001, so the open ends use dates that fit.
    static func dateRange(from arguments: [String: Value]) throws -> Range<Date>? {
        let calendar = Calendar.current
        func parsed(_ name: String) throws -> (date: Date, isDateOnly: Bool)? {
            guard let string = try string(name, in: arguments) else { return nil }
            guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: string) else {
                throw MessagesArgumentError(message: "\(name) must be an ISO 8601 date")
            }
            return parsed
        }
        let start = try parsed("start").map { calendar.normalizedStartDate(from: $0.date, isDateOnly: $0.isDateOnly) }
        let end = try parsed("end").map { calendar.normalizedEndDate(from: $0.date, isDateOnly: $0.isDateOnly) }
        guard start != nil || end != nil else { return nil }
        let lowerBound = start ?? Date(timeIntervalSinceReferenceDate: -9_000_000_000)
        let upperBound = end ?? Date(timeIntervalSinceReferenceDate: 9_000_000_000)
        // An end before the start matches nothing.
        return lowerBound ..< max(lowerBound, upperBound)
    }

    static func attachmentKinds(from arguments: [String: Value]) throws -> Set<MessagesDecoding.AttachmentKind> {
        var kinds: Set<MessagesDecoding.AttachmentKind> = []
        for name in try strings("attachmentType", in: arguments) {
            guard let kind = MessagesDecoding.AttachmentKind(rawValue: name.lowercased()) else {
                let expected = MessagesDecoding.AttachmentKind.allCases.map(\.rawValue).joined(separator: ", ")
                throw MessagesArgumentError(message: "attachmentType must be one of: \(expected)")
            }
            kinds.insert(kind)
        }
        return kinds
    }

    /// The chat.db handles for phone numbers, email addresses, or contact names.
    /// A name that isn't a phone number or email address is looked up in Contacts.
    static func handles(
        for participants: [String],
        in store: MessagesStore,
        names: MessagesContactNames?
    ) throws -> [String] {
        let aliases = participants.flatMap { participant in
            SendRequest.normalizedRecipient(participant) != nil
                ? [participant] : (names?.handles(forName: participant) ?? [])
        }
        return try store.handles(matching: aliases)
    }

    // MARK: Export

    static func exportFileName(_ title: String) -> String {
        let cleaned = title.map { "/:\\\n\r\t".contains($0) ? "-" : $0 }
        return String(String(cleaned).prefix(100)).trimmingCharacters(in: .whitespaces) + ".md"
    }

    /// A conversation as Markdown, from the objects `describe` makes, oldest first.
    static func markdown(conversation: [String: Value], messages: [[String: Value]]) -> String {
        func name(_ person: Value?) -> String {
            guard let object = person?.objectValue else { return "Unknown" }
            if object["@id"]?.stringValue == "me" { return "Me" }
            return object["name"]?.stringValue ?? object["@id"]?.stringValue ?? "Unknown"
        }
        func parsed(_ value: Value?) -> Date? {
            value?.stringValue.flatMap { try? Date($0, strategy: .iso8601) }
        }
        func quoted(_ text: String) -> String {
            text.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
        }

        var lines: [String] = ["# \(conversation["name"]?.stringValue ?? "Conversation")", ""]
        lines.append("- Conversation: `\(conversation["@id"]?.stringValue ?? "")`")
        if let service = conversation["service"]?.stringValue { lines.append("- Service: \(service)") }
        let people = (conversation["participant"]?.arrayValue ?? []).map { person -> String in
            let handle = person.objectValue?["@id"]?.stringValue ?? ""
            let shown = name(person)
            return shown == handle ? handle : "\(shown) (\(handle))"
        }
        if !people.isEmpty { lines.append("- Participants: \(people.joined(separator: ", "))") }
        let dates = messages.compactMap { parsed($0["createdAt"]) }
        if let first = dates.first, let last = dates.last {
            lines.append(
                "- Messages: \(messages.count), \(first.formatted(date: .abbreviated, time: .shortened)) to \(last.formatted(date: .abbreviated, time: .shortened))"
            )
        }

        var day: String?
        for message in messages {
            let date = parsed(message["createdAt"])
            let thisDay = date?.formatted(date: .complete, time: .omitted) ?? "Undated"
            if thisDay != day {
                lines += ["", "## \(thisDay)"]
                day = thisDay
            }
            lines.append("")
            let sender = name(message["sender"])
            let time = date?.formatted(date: .omitted, time: .shortened) ?? ""

            if let event = message["event"]?.stringValue {
                var line = "_\(time) \(sender): \(event)"
                if let other = message["object"] { line += " \(name(other))" }
                if let title = message["name"]?.stringValue { line += " “\(title)”" }
                lines.append(line + "_")
                continue
            }

            var header = "**\(sender)** · \(time)"
            if let service = message["service"]?.stringValue { header += " · \(service)" }
            lines.append(header)
            if let reply = message["replyTo"]?.objectValue {
                let quote = reply["text"]?.stringValue ?? ""
                lines.append(quoted("↪ \(name(reply["sender"])): \(quote)"))
            }
            if message["unsent"]?.boolValue == true {
                lines.append("_Unsent_")
            }
            if let text = message["text"]?.stringValue, !text.isEmpty {
                lines.append(text)
            }
            if let app = message["app"]?.objectValue {
                var line = "🧩 \(app["name"]?.stringValue ?? "App")"
                if let title = app["title"]?.stringValue { line += ": \(title)" }
                if let options = app["option"]?.arrayValue {
                    line += options.compactMap { option in
                        guard let object = option.objectValue, let text = object["text"]?.stringValue else {
                            return nil
                        }
                        let voters = (object["voter"]?.arrayValue ?? []).map(name)
                        return "\n  - \(text)" + (voters.isEmpty ? "" : " (\(voters.joined(separator: ", ")))")
                    }.joined()
                }
                lines.append(line)
            }
            if let preview = message["linkPreview"]?.objectValue {
                let title = preview["name"]?.stringValue ?? preview["url"]?.stringValue ?? "Link"
                let url = preview["url"]?.stringValue
                lines.append(url.map { "🔗 [\(title)](\($0))" } ?? "🔗 \(title)")
            }
            for attachment in message["attachment"]?.arrayValue ?? [] {
                guard let object = attachment.objectValue else { continue }
                var line = "📎 \(object["name"]?.stringValue ?? "attachment")"
                var details: [String] = []
                if let type = object["encodingFormat"]?.stringValue { details.append(type) }
                if let size = object["contentSize"]?.intValue {
                    details.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                }
                if !details.isEmpty { line += " (\(details.joined(separator: ", ")))" }
                lines.append(line)
            }
            if let transcript = message["transcript"]?.stringValue {
                lines.append("🎙 “\(transcript)”")
            }
            var notes: [String] = []
            if let effect = message["effect"]?.stringValue { notes.append("sent with \(effect)") }
            if let history = message["editHistory"]?.arrayValue, history.count > 1 {
                let earlier = history.dropLast().compactMap { $0.objectValue?["text"]?.stringValue }
                notes.append("edited; earlier: " + earlier.map { "“\($0)”" }.joined(separator: ", "))
            }
            if message["sentAsText"]?.boolValue == true { notes.append("sent as text message") }
            if !notes.isEmpty { lines.append("_" + notes.joined(separator: "; ") + "_") }
            if let reactions = message["reaction"]?.arrayValue, !reactions.isEmpty {
                let shown = reactions.compactMap { reaction -> String? in
                    guard let object = reaction.objectValue else { return nil }
                    let mark = object["emoji"]?.stringValue ?? object["kind"]?.stringValue ?? "?"
                    return "\(mark) \(name(object["agent"]))"
                }
                lines.append("Reactions: " + shown.joined(separator: ", "))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Tapback types

    /// Apple's documented tapback support per service, this Mac's history, and what iMCP sends.
    static func tapbackTypes(observed: [String: [String: Int]]?) -> Value {
        let classic: [Value] = [
            ["kind": "love", "emoji": "❤️"], ["kind": "like", "emoji": "👍"],
            ["kind": "dislike", "emoji": "👎"], ["kind": "laugh", "emoji": "😂"],
            ["kind": "emphasize", "emoji": "‼️"], ["kind": "question", "emoji": "❓"],
        ]
        var services: [Value] = [
            [
                "service": "iMessage",
                "tapback": .array(classic),
                "emojiTapbacks": true,
                "stickerTapbacks": true,
                "description":
                    "Six classic tapbacks, plus any emoji or sticker. Emoji and sticker tapbacks need iOS 18, iPadOS 18, macOS Sequoia, watchOS 11, visionOS 2, or later on both ends.",
                "url": "https://support.apple.com/guide/iphone/react-with-tapbacks-iph018d3c336/ios",
            ],
            [
                "service": "RCS",
                "description":
                    "Apple's RCS page lists texts, photos, videos, links, delivery and read receipts, and typing indicators, and lists tapbacks only under iMessage. See observed for what this Mac has received.",
                "url": "https://support.apple.com/en-us/104972",
            ],
            [
                "service": "SMS",
                "description":
                    "Apple lists tapbacks only under iMessage, not SMS or MMS. See observed for what this Mac has received.",
                "url": "https://support.apple.com/en-us/104972",
            ],
        ]
        if let observed {
            services = services.map { entry in
                guard var object = entry.objectValue, let service = object["service"]?.stringValue else { return entry }
                let counts = observed[service] ?? [:]
                object["observed"] = .object(counts.mapValues { .int($0) })
                return .object(object)
            }
        }
        let result: Value = [
            "@context": "https://schema.org",
            "@graph": .array(services),
            "sending": [
                "canSend": [
                    "text", "files", "tapbacks", "threaded replies", "edits", "unsends",
                ],
                "conditions": [
                    "tapbacks":
                        "messages_tapback: the six classic tapbacks, iMessage, one-to-one conversations. Taking one away needs remove.",
                    "threaded replies": "messages_reply: iMessage, one-to-one conversations.",
                    "edits":
                        "messages_edit: your own iMessage messages, within 15 minutes of sending, at most 5 edits each.",
                    "unsends": "messages_unsend: your own iMessage messages, within 2 minutes of sending.",
                ],
                "cannotSend": [
                    "emoji tapbacks", "sticker tapbacks", "tapbacks and replies on SMS or RCS",
                    "actions in group chats", "read receipts (mark as read)",
                    "group renames", "adding or removing people", "leaving a group", "Send Later",
                ],
                "description":
                    "Messages' scripting dictionary has one send command, for text or a file to a person or a conversation. Tapbacks, replies, edits, and unsends have no scripting or App Intents route, and the private route (BlueBubbles injects a helper into Messages) needs System Integrity Protection turned off. iMCP Helper does them as a person would in the Messages window, through Accessibility, and needs that permission in System Settings > Privacy & Security > Accessibility. Each action is confirmed in iMCP, and iMCP checks the Messages database before and after.",
            ],
        ]
        return result
    }
}
