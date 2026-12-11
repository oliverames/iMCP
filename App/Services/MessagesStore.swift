import Contacts
import Foundation
import ImageIO
import OSLog
import SQLite3
import TypedStream
import UniformTypeIdentifiers

private let log = Logger.service("messages")

// MARK: - Decoding

/// Pure functions that turn chat.db's encoded columns into values.
///
/// The column meanings follow what open-source readers of chat.db document:
/// ReagentX/imessage-exporter (GPL-3.0; facts only, no code taken),
/// BlueBubbles server (Apache-2.0), and carterlasalle/mac_messages_mcp (MIT).
enum MessagesDecoding {
    // MARK: Dates

    /// A chat.db date. Current versions store nanoseconds since 2001;
    /// older ones and some plist values use seconds or milliseconds.
    static func date(_ raw: Int64) -> Date? {
        guard raw > 0 else { return nil }
        return appleDate(Double(raw))
    }

    /// A time since 2001-01-01 in seconds, milliseconds, microseconds, or nanoseconds,
    /// told apart by magnitude.
    static func appleDate(_ raw: Double) -> Date? {
        guard raw > 0, raw.isFinite else { return nil }
        let seconds: Double
        switch raw {
        case ..<1e10: seconds = raw
        case ..<1e13: seconds = raw / 1e3
        case ..<1e16: seconds = raw / 1e6
        default: seconds = raw / 1e9
        }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    /// Nanoseconds since 2001, as chat.db's `date` columns store them.
    static func nanoseconds(_ date: Date) -> Int64 {
        let value = date.timeIntervalSinceReferenceDate * 1e9
        return Int64(max(min(value, Double(Int64.max / 2)), Double(Int64.min / 2)))
    }

    // MARK: Services

    /// The service a message or conversation uses, spelled as Messages shows it.
    /// RCS is stored as `RCS` or `rcs` depending on the version.
    static func serviceName(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "imessage": return "iMessage"
        case "sms": return "SMS"
        case "mms": return "MMS"
        case "rcs": return "RCS"
        case "imessagelite": return "iMessage (satellite)"
        case "any": return nil
        default: return raw
        }
    }

    /// The service of a conversation: its `service_name`,
    /// or the prefix of its guid (`RCS;-;+15551234567`) when the name is missing.
    static func chatService(serviceName: String?, guid: String?) -> String? {
        if let name = Self.serviceName(serviceName) { return name }
        guard let guid, let prefix = guid.split(separator: ";", maxSplits: 1).first else { return nil }
        return Self.serviceName(String(prefix))
    }

    // MARK: Conversations

    /// Whether a conversation is a group: style 43 is a group, 45 is one-to-one.
    /// Unknown styles fall back to the number of participants.
    static func isGroup(style: Int?, participantCount: Int) -> Bool {
        switch style {
        case 43: return true
        case 45: return false
        default: return participantCount > 1
        }
    }

    // MARK: Tapbacks

    /// A reaction on a message, from `associated_message_type`.
    struct Tapback: Equatable, Sendable {
        /// love, like, dislike, laugh, emphasize, question, emoji, or sticker.
        let kind: String
        /// The emoji shown for the reaction, when there is one.
        let emoji: String?
        /// Whether this row takes the reaction away.
        let isRemoval: Bool
    }

    private static let tapbackKinds: [Int: (kind: String, emoji: String?)] = [
        2000: ("love", "❤️"),
        2001: ("like", "👍"),
        2002: ("dislike", "👎"),
        2003: ("laugh", "😂"),
        2004: ("emphasize", "‼️"),
        2005: ("question", "❓"),
        2006: ("emoji", nil),
        2007: ("sticker", nil),
    ]

    /// The reaction that an `associated_message_type` adds or removes,
    /// or `nil` for a row that is not a reaction.
    /// 2000–2005 are the classic tapbacks, 2006 an emoji tapback (its emoji in `associated_message_emoji`),
    /// 2007 and 1000 a sticker placed on a message, and 3000–3007 remove the matching 2000–2007.
    static func tapback(type: Int, emoji: String?) -> Tapback? {
        let base: Int
        let isRemoval: Bool
        switch type {
        case 1000:
            (base, isRemoval) = (2007, false)
        case 2000 ... 2007:
            (base, isRemoval) = (type, false)
        case 3000 ... 3007:
            (base, isRemoval) = (type - 1000, true)
        default:
            return nil
        }
        guard let entry = tapbackKinds[base] else { return nil }
        let shown = base == 2006 ? emoji.flatMap { $0.isEmpty ? nil : $0 } : entry.emoji
        return Tapback(kind: entry.kind, emoji: shown, isRemoval: isRemoval)
    }

    /// Whether a row is a reaction rather than a message of its own.
    static func isReaction(type: Int) -> Bool {
        type == 1000 || (2000 ... 3999).contains(type)
    }

    /// The message and part that `associated_message_guid` points at:
    /// `p:<part>/<guid>`, `bp:<guid>` (part 0), or a bare guid (part 0).
    static func associatedTarget(_ raw: String?) -> (guid: String, part: Int)? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if raw.hasPrefix("p:"), let slash = raw.firstIndex(of: "/") {
            let part = Int(raw[raw.index(raw.startIndex, offsetBy: 2) ..< slash]) ?? 0
            let guid = String(raw[raw.index(after: slash)...])
            return guid.isEmpty ? nil : (guid, part)
        }
        if raw.hasPrefix("bp:") {
            let guid = String(raw.dropFirst(3))
            return guid.isEmpty ? nil : (guid, 0)
        }
        return (raw, 0)
    }

    /// The `associated_message_guid` spellings that can point at a message, for a lookup by target.
    static func associatedSpellings(of guid: String, parts: Int = 6) -> [String] {
        (0 ..< parts).map { "p:\($0)/\(guid)" } + ["bp:\(guid)", guid]
    }

    /// The part of the original message that a threaded reply answers.
    /// `thread_originator_part` starts with the part index, followed by other fields.
    static func threadPart(_ raw: String?) -> Int? {
        guard let raw, let first = raw.split(separator: ":").first else { return nil }
        return Int(first)
    }

    /// One person's current reactions on messages, from reaction rows in date order.
    /// A later reaction from the same person on the same part replaces an earlier one,
    /// and a removal takes it away.
    static func currentReactions(_ events: [ReactionEvent]) -> [String: [ReactionEvent]] {
        struct Key: Hashable {
            let target: String
            let part: Int
            let sender: String
        }
        var current: [Key: ReactionEvent] = [:]
        var order: [Key] = []
        for event in events {
            let key = Key(target: event.targetGUID, part: event.part, sender: event.sender)
            if event.tapback.isRemoval {
                current[key] = nil
            } else {
                if current[key] == nil { order.append(key) }
                current[key] = event
            }
        }
        var result: [String: [ReactionEvent]] = [:]
        for key in order {
            guard let event = current[key] else { continue }
            result[key.target, default: []].append(event)
        }
        return result
    }

    // MARK: Effects

    private static let effects: [String: String] = [
        "com.apple.MobileSMS.expressivesend.gentle": "Gentle",
        "com.apple.MobileSMS.expressivesend.impact": "Slam",
        "com.apple.MobileSMS.expressivesend.invisibleink": "Invisible Ink",
        "com.apple.MobileSMS.expressivesend.loud": "Loud",
        "com.apple.messages.effect.CKConfettiEffect": "Confetti",
        "com.apple.messages.effect.CKEchoEffect": "Echo",
        "com.apple.messages.effect.CKFireworksEffect": "Fireworks",
        "com.apple.messages.effect.CKHappyBirthdayEffect": "Balloons",
        "com.apple.messages.effect.CKHeartEffect": "Love",
        "com.apple.messages.effect.CKLasersEffect": "Lasers",
        "com.apple.messages.effect.CKShootingStarEffect": "Shooting Star",
        "com.apple.messages.effect.CKSparklesEffect": "Celebration",
        "com.apple.messages.effect.CKSpotlightEffect": "Spotlight",
    ]

    /// The name Messages shows for a send effect (“sent with Loud”), or the raw identifier.
    static func effectName(_ styleID: String?) -> String? {
        guard let styleID, !styleID.isEmpty else { return nil }
        return effects[styleID] ?? styleID
    }

    // MARK: attributedBody

    /// What a message body's attributed string carries.
    struct Body: Equatable, Sendable {
        struct Mention: Equatable, Sendable {
            /// The mentioned person's handle.
            let handle: String
            /// The mention as it reads in the text.
            let text: String
        }

        var text: String
        var mentions: [Mention] = []
        var links: [String] = []
        /// Attachment guids, in the order the attachments sit in the text.
        var attachmentGUIDs: [String] = []
        /// Transcripts of audio messages.
        var transcriptions: [String] = []
        /// How many parts the body has; tapbacks and replies point at a part.
        var partCount: Int = 1
    }

    private static let stringClasses: Set<String> = ["NSString", "NSMutableString"]

    /// Decodes an `attributedBody` column: an NSAttributedString archived as a typedstream.
    ///
    /// The text is the archive's first string. Attributes arrive as runs: a pair of
    /// (attribute dictionary number, UTF-16 length), with each dictionary written out
    /// after the first run that uses it. Only the attributes iMCP reports are read;
    /// a value of an unknown shape is skipped until the next attribute key.
    static func body(from data: Data) -> Body? {
        guard let items = try? TypedStreamDecoder.decode(data) else { return nil }

        var text: String?
        var runs: [(dictionary: Int, location: Int, length: Int)] = []
        var attributes: [Int: [String: String]] = [:]
        var location = 0
        var dictionary: Int?
        var pendingKey: String?
        var urlPending = false

        for item in items {
            switch item {
            case .object(let cls, let objects) where stringClasses.contains(cls.name):
                guard case .string(let string) = objects.first else { continue }
                if text == nil {
                    text = string
                } else if let key = pendingKey, let dictionary {
                    attributes[dictionary, default: [:]][key] = string
                    pendingKey = nil
                    urlPending = false
                } else if isAttributeKey(string) {
                    pendingKey = string
                }
            case .data(let objects) where objects.count == 2:
                guard let index = integer(objects[0]), let length = integer(objects[1]) else { continue }
                runs.append((Int(index), location, Int(length)))
                location += Int(length)
                dictionary = Int(index)
                pendingKey = nil
                urlPending = false
            case .object(let cls, let objects) where cls.name == "NSNumber":
                guard let key = pendingKey, let dictionary, !urlPending else { continue }
                if let number = objects.first.flatMap(integer) {
                    attributes[dictionary, default: [:]][key] = String(number)
                } else if case .double(let value)? = objects.first {
                    attributes[dictionary, default: [:]][key] = String(value)
                }
                pendingKey = nil
            case .object(let cls, _) where cls.name == "NSURL":
                // The URL's string follows as its own object.
                urlPending = pendingKey != nil
            case .object(let cls, _) where cls.name == "NSDictionary":
                continue
            default:
                // A value of another shape: skip it and wait for the next key.
                if pendingKey != nil, !urlPending { pendingKey = nil }
            }
        }
        guard let text else { return nil }

        var body = Body(text: text)
        let utf16 = text.utf16
        func substring(_ start: Int, _ length: Int) -> String {
            guard start >= 0, length > 0, start + length <= utf16.count else { return "" }
            let lower = utf16.index(utf16.startIndex, offsetBy: start)
            let upper = utf16.index(lower, offsetBy: length)
            return String(text[lower ..< upper])
        }

        var maxPart = 0
        var lastMention: (handle: String, start: Int, end: Int)?
        func flushMention() {
            if let mention = lastMention {
                body.mentions.append(
                    .init(handle: mention.handle, text: substring(mention.start, mention.end - mention.start))
                )
            }
            lastMention = nil
        }
        for run in runs {
            let values = attributes[run.dictionary] ?? [:]
            if let part = values["__kIMMessagePartAttributeName"].flatMap({ Int($0) }) {
                maxPart = max(maxPart, part)
            }
            if let handle = values["__kIMMentionConfirmedMention"], !handle.isEmpty {
                if let mention = lastMention, mention.handle == handle, mention.end == run.location {
                    lastMention?.end = run.location + run.length
                } else {
                    flushMention()
                    lastMention = (handle, run.location, run.location + run.length)
                }
            } else {
                flushMention()
            }
            if let link = values["__kIMLinkAttributeName"], !link.isEmpty, !body.links.contains(link) {
                body.links.append(link)
            }
            if let guid = values["__kIMFileTransferGUIDAttributeName"], !guid.isEmpty,
                !body.attachmentGUIDs.contains(guid)
            {
                body.attachmentGUIDs.append(guid)
            }
            if let transcript = values["IMAudioTranscription"], !transcript.isEmpty,
                !body.transcriptions.contains(transcript)
            {
                body.transcriptions.append(transcript)
            }
        }
        flushMention()
        body.partCount = maxPart + 1
        return body
    }

    private static func isAttributeKey(_ string: String) -> Bool {
        string.hasPrefix("__kIM") || string == "IMAudioTranscription"
    }

    private static func integer(_ object: Object) -> Int64? {
        switch object {
        case .signedInteger(let value): return value
        case .unsignedInteger(let value): return value <= UInt64(Int64.max) ? Int64(value) : nil
        default: return nil
        }
    }

    /// Message text without the placeholders Messages leaves where attachments sit:
    /// U+FFFC, and an attachment guid (`at_0_<UUID>`) alone on its line.
    static func displayText(_ text: String, attachmentGUIDs: Set<String> = []) -> String {
        text.replacingOccurrences(of: "\u{FFFC}", with: "")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !(attachmentGUIDs.contains(trimmed) || isAttachmentGUID(trimmed))
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `at_<n>_<UUID>`: the attachment guid Messages may leave in place of a placeholder.
    static func isAttachmentGUID(_ string: String) -> Bool {
        string.range(
            of: #"^at_\d+_[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$"#,
            options: .regularExpression
        ) != nil
    }

    // MARK: Edits and unsends

    /// The edit history and unsent parts in `message_summary_info`, a property list.
    struct EditInfo: Equatable, Sendable {
        struct Edit: Equatable, Sendable {
            let part: Int
            let date: Date?
            let text: String
        }

        /// Every version of each edited part, oldest first; the last is the current text.
        var edits: [Edit] = []
        /// Parts that the sender unsent.
        var unsentParts: [Int] = []
    }

    /// `ec` maps a part index to its versions (`d`: when, `t`: the text as a typedstream);
    /// `rp` lists the unsent parts.
    static func editInfo(summaryInfo data: Data) -> EditInfo? {
        guard
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
            let dictionary = plist as? [String: Any]
        else { return nil }
        var info = EditInfo()
        if let edited = dictionary["ec"] as? [String: Any] {
            for (key, value) in edited.sorted(by: { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }) {
                guard let part = Int(key), let versions = value as? [[String: Any]] else { continue }
                for version in versions {
                    let text = (version["t"] as? Data).flatMap(body(from:))?.text ?? ""
                    var date: Date?
                    switch version["d"] {
                    case let value as Date: date = value
                    case let value as NSNumber: date = appleDate(value.doubleValue)
                    default: date = nil
                    }
                    info.edits.append(.init(part: part, date: date, text: text))
                }
            }
        }
        if let unsent = dictionary["rp"] as? [Any] {
            info.unsentParts = unsent.compactMap { ($0 as? NSNumber)?.intValue }.sorted()
        }
        return info
    }

    // MARK: Link previews

    struct LinkPreview: Equatable, Sendable {
        var url: String?
        var title: String?
        var summary: String?
        var siteName: String?
    }

    static let urlBalloonBundleID = "com.apple.messages.URLBalloonProvider"

    /// The preview in a link message's `payload_data`: a keyed archive whose
    /// `richLinkMetadata` (or `metadata`) holds the title, summary, and URL.
    /// Read as a plain property list, so no archived class is ever instantiated:
    /// the payload comes from the sender's device.
    static func linkPreview(payload data: Data) -> LinkPreview? {
        guard
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
            let archive = plist as? [String: Any],
            let objects = archive["$objects"] as? [Any],
            let top = archive["$top"] as? [String: Any],
            let rootRef = top["root"],
            let root = resolve(rootRef, in: objects) as? [String: Any]
        else { return nil }
        let metadataRef = root["richLinkMetadata"] ?? root["metadata"]
        guard let metadata = metadataRef.flatMap({ resolve($0, in: objects) }) as? [String: Any] else {
            return nil
        }
        func string(_ key: String) -> String? {
            guard let ref = metadata[key] else { return nil }
            switch resolve(ref, in: objects) {
            case let value as String:
                return value == "$null" || value.isEmpty ? nil : value
            case let value as [String: Any]:
                // An NSURL: its string is NS.relative.
                if let relative = value["NS.relative"], let string = resolve(relative, in: objects) as? String {
                    return string
                }
                if let string = value["NS.string"].flatMap({ resolve($0, in: objects) }) as? String {
                    return string
                }
                return nil
            default:
                return nil
            }
        }
        let preview = LinkPreview(
            url: string("URL") ?? string("originalURL"),
            title: string("title"),
            summary: string("summary"),
            siteName: string("siteName")
        )
        guard preview.url != nil || preview.title != nil else { return nil }
        return preview
    }

    /// Follows a keyed archive's object reference (a `CFKeyedArchiverUID`) into `$objects`.
    private static func resolve(_ value: Any, in objects: [Any]) -> Any? {
        let description = String(describing: value)
        guard description.contains("CFKeyedArchiverUID") else { return value }
        guard
            let match = description.range(of: #"value = (\d+)"#, options: .regularExpression),
            let index = Int(description[match].dropFirst("value = ".count)),
            objects.indices.contains(index)
        else { return nil }
        return objects[index]
    }

    // MARK: Attachment kinds

    /// What kind of file an attachment is, for filtering and listing.
    enum AttachmentKind: String, CaseIterable, Sendable {
        case image, video, audio, sticker, file
    }

    private static let imageUTIs = ["public.heic", "public.heif", "public.jpeg", "public.png", "com.compuserve.gif"]
    private static let videoUTIs = ["com.apple.quicktime-movie", "public.mpeg-4", "public.movie"]
    private static let audioUTIs = ["com.apple.coreaudio-format", "public.mpeg-4-audio", "com.apple.m4a-audio"]

    /// The kind of an attachment from its type; stickers first, since they are images too.
    static func attachmentKind(mimeType: String?, uti: String?, isSticker: Bool) -> AttachmentKind {
        if isSticker { return .sticker }
        let mime = mimeType?.lowercased() ?? ""
        let uti = uti?.lowercased() ?? ""
        if mime.hasPrefix("image/") || imageUTIs.contains(uti) { return .image }
        if mime.hasPrefix("video/") || videoUTIs.contains(uti) { return .video }
        if mime.hasPrefix("audio/") || audioUTIs.contains(uti) { return .audio }
        return .file
    }

    /// The SQL condition on `attachment a` for one kind, using the columns this chat.db has.
    static func attachmentCondition(_ kind: AttachmentKind, columns: Set<String>) -> String {
        let hasUTI = columns.contains("uti")
        let sticker = columns.contains("is_sticker") ? "IFNULL(a.is_sticker, 0) = 1" : "0"
        func matches(_ prefix: String, _ utis: [String]) -> String {
            var parts = ["LOWER(IFNULL(a.mime_type, '')) LIKE '\(prefix)/%'"]
            if hasUTI {
                parts.append("LOWER(IFNULL(a.uti, '')) IN (\(utis.map { "'\($0)'" }.joined(separator: ", ")))")
            }
            return "(\(parts.joined(separator: " OR ")))"
        }
        let image = matches("image", imageUTIs)
        let video = matches("video", videoUTIs)
        let audio = matches("audio", audioUTIs)
        switch kind {
        case .sticker: return sticker
        case .image: return "NOT \(sticker) AND \(image)"
        case .video: return "NOT \(sticker) AND \(video)"
        case .audio: return "NOT \(sticker) AND \(audio)"
        case .file: return "NOT \(sticker) AND NOT \(image) AND NOT \(video) AND NOT \(audio)"
        }
    }

    // MARK: Group events

    /// What a non-message row records, from `item_type` and `group_action_type`,
    /// or `nil` for an ordinary message.
    static func eventType(itemType: Int, actionType: Int, groupTitle: String?) -> String? {
        switch (itemType, actionType) {
        case (0, _): return nil
        case (1, 0): return "participantAdded"
        case (1, 1): return "participantRemoved"
        case (2, _): return groupTitle == nil ? "nameRemoved" : "renamed"
        case (3, 0): return "participantLeft"
        case (3, 1), (3, 3): return "photoChanged"
        case (3, 2): return "photoRemoved"
        case (3, 4), (3, 5), (3, 7): return "backgroundChanged"
        case (3, 6): return "backgroundRemoved"
        case (4, _): return "locationSharing"
        case (5, _): return "messageKept"
        case (6, _): return "facetime"
        default: return "event"
        }
    }

    // MARK: App messages

    /// What an app balloon (`balloon_bundle_id`, with any `:TEAMID:bundle` suffix) is.
    static func appKind(_ bundleID: String?) -> (kind: String, name: String)? {
        guard let raw = bundleID, !raw.isEmpty else { return nil }
        let id =
            raw.hasPrefix("com.apple.messages.MSMessageExtensionBalloonPlugin:")
            ? String(raw.split(separator: ":").last ?? "") : raw
        switch id {
        case urlBalloonBundleID: return ("link", "Link")
        case "com.apple.Handwriting.HandwritingProvider": return ("handwriting", "Handwriting")
        case "com.apple.DigitalTouchBalloonProvider": return ("digitalTouch", "Digital Touch")
        case "com.apple.PassbookUIService.PeerPaymentMessagesExtension": return ("applePay", "Apple Pay")
        case "com.apple.ActivityMessagesApp.MessagesExtension": return ("fitness", "Fitness")
        case "com.apple.mobileslideshow.PhotosMessagesApp": return ("slideshow", "Photos")
        case "com.apple.SafetyMonitorApp.SafetyMonitorMessages": return ("checkIn", "Check In")
        case "com.apple.findmy.FindMyMessagesApp": return ("findMy", "Find My")
        case "com.apple.icloud.apps.messages.business.extension": return ("business", "Business Chat")
        case "com.apple.messages.Polls": return ("poll", "Poll")
        default: return ("app", id)
        }
    }

    /// Every string a keyed archive holds, by the key it is stored under (the first one wins).
    /// NSDictionary entries (`NS.keys`/`NS.objects`) and NSURL strings (`NS.relative`) are
    /// flattened. Read as a plain property list: no archived class is instantiated.
    static func keyedArchiveStrings(_ data: Data) -> [String: String] {
        guard
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
            let archive = plist as? [String: Any],
            let objects = archive["$objects"] as? [Any]
        else { return [:] }
        func string(_ value: Any) -> String? {
            switch resolve(value, in: objects) {
            case let text as String:
                return text == "$null" || text.isEmpty ? nil : text
            case let dictionary as [String: Any]:
                for key in ["NS.relative", "NS.string"] {
                    if let ref = dictionary[key], let text = resolve(ref, in: objects) as? String,
                        text != "$null", !text.isEmpty
                    {
                        return text
                    }
                }
                return nil
            default:
                return nil
            }
        }
        var result: [String: String] = [:]
        for case let dictionary as [String: Any] in objects {
            if let keys = dictionary["NS.keys"] as? [Any], let values = dictionary["NS.objects"] as? [Any] {
                for (key, value) in zip(keys, values) {
                    guard let key = resolve(key, in: objects) as? String, result[key] == nil,
                        let text = string(value)
                    else { continue }
                    result[key] = text
                }
            } else {
                for (key, value) in dictionary where !key.hasPrefix("$") && !key.hasPrefix("NS.") {
                    if result[key] == nil, let text = string(value) { result[key] = text }
                }
            }
        }
        return result
    }

    /// What an app message shows: its title and captions, and the app's name.
    struct AppMessage: Equatable, Sendable {
        var title: String?
        var subtitle: String?
        var caption: String?
        var appName: String?
        var url: String?
    }

    static func appMessage(payload data: Data) -> AppMessage? {
        let strings = keyedArchiveStrings(data)
        let message = AppMessage(
            title: strings["ldtext"] ?? strings["image-title"],
            subtitle: strings["image-subtitle"] ?? strings["subcaption"],
            caption: strings["caption"],
            appName: strings["an"],
            url: strings["URL"]
        )
        return message == AppMessage() ? nil : message
    }

    /// A poll's options and its votes, from the `data:` URL in a poll payload,
    /// whose base64 JSON holds `item.orderedPollOptions` and `item.votes`.
    struct Poll: Equatable, Sendable {
        struct Option: Equatable, Sendable {
            let id: String
            let text: String
        }
        struct Vote: Equatable, Sendable {
            let handle: String
            let optionID: String
        }
        var options: [Option] = []
        var votes: [Vote] = []
    }

    static func poll(payload data: Data) -> Poll? {
        guard let url = keyedArchiveStrings(data)["URL"] else { return nil }
        return poll(url: url)
    }

    static func poll(url: String) -> Poll? {
        guard url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { return nil }
        var encoded = String(url[url.index(after: comma)...])
        if let query = encoded.firstIndex(of: "?") { encoded = String(encoded[..<query]) }
        encoded = (encoded.removingPercentEncoding ?? encoded)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 { encoded += "=" }
        guard let json = Data(base64Encoded: encoded),
            let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
            let item = object["item"] as? [String: Any]
        else { return nil }
        var poll = Poll()
        for option in item["orderedPollOptions"] as? [[String: Any]] ?? [] {
            if let id = option["optionIdentifier"] as? String, let text = option["text"] as? String {
                poll.options.append(.init(id: id, text: text))
            }
        }
        for vote in item["votes"] as? [[String: Any]] ?? [] {
            if let handle = vote["participantHandle"] as? String, let id = vote["voteOptionIdentifier"] as? String {
                poll.votes.append(.init(handle: handle, optionID: id))
            }
        }
        return poll.options.isEmpty && poll.votes.isEmpty ? nil : poll
    }

    /// A Check In's state from the query of its URL: when the person is expected,
    /// when the timer ran out, or when they checked in.
    static func checkIn(url: String?) -> (status: String, date: Date?)? {
        guard let url, let items = URLComponents(string: url)?.queryItems else { return nil }
        func date(_ name: String) -> Date?? {
            guard let value = items.first(where: { $0.name == name })?.value else { return nil }
            guard let number = Double(value) else { return .some(nil) }
            // Recent values are Unix times; smaller ones count from 2001.
            return number > 1.2e9 ? Date(timeIntervalSince1970: number) : appleDate(number)
        }
        if let value = date("estimatedEndTime") { return ("expected", value) }
        if let value = date("triggerTime") { return ("timerEnded", value) }
        if let value = date("sendDate") { return ("checkedIn", value) }
        return nil
    }

    /// Where a sticker came from, from the `pid` in `sticker_user_info`.
    static func stickerSource(userInfo data: Data?) -> String? {
        guard let data,
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let pid = plist["pid"] as? String
        else { return nil }
        switch pid {
        case "com.apple.messages.genmoji": return "genmoji"
        case "com.apple.Animoji.StickersApp.MessagesExtension", "com.apple.Jellyfish.Animoji": return "memoji"
        case "com.apple.Stickers.UserGenerated.MessagesExtension": return "userSticker"
        default: return "appSticker"
        }
    }

    /// The app an attachment is credited to, from `attribution_info`.
    static func attributionName(_ data: Data?) -> String? {
        guard let data,
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return (plist["name"] as? String) ?? (plist["bundle-id"] as? String)
    }

    // MARK: Images

    /// Whether an attachment is an image format that many clients can't show (HEIC, HEIF, TIFF).
    static func needsImageConversion(mimeType: String?, name: String?) -> Bool {
        let mime = mimeType?.lowercased() ?? ""
        if ["image/heic", "image/heif", "image/heic-sequence", "image/heif-sequence", "image/tiff"].contains(mime) {
            return true
        }
        let ext = (name.map { ($0 as NSString).pathExtension } ?? "").lowercased()
        return ["heic", "heif", "hif", "tif", "tiff"].contains(ext)
    }

    /// Re-encodes an image as JPEG with ImageIO, or `nil` when it can't be decoded.
    static func jpegData(fromImage data: Data, quality: Double = 0.85) -> Data? {
        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0,
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let output = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                output,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            )
        else { return nil }
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let orientation = properties?[kCGImagePropertyOrientation] {
            options[kCGImagePropertyOrientation] = orientation
        }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// A reaction row, with what it points at.
struct ReactionEvent: Equatable, Sendable {
    let guid: String
    let targetGUID: String
    let part: Int
    /// `me` or the reacting person's handle.
    let sender: String
    let date: Date?
    let tapback: MessagesDecoding.Tapback
}

// MARK: - Store

/// A read-only connection to chat.db for everything beyond the iMessage package's model:
/// conversations, reactions, replies, edits, effects, and attachments.
///
/// It never writes: the file is opened `mode=ro` (or `immutable=1` when the write-ahead log
/// can't be read), and ``snapshot(_:)`` reads inside one deferred transaction, which in WAL mode
/// sees one consistent version of the database without blocking Messages' writes.
/// Columns that an older macOS lacks are read as NULL.
final class MessagesStore {
    enum Binding: Sendable {
        case text(String)
        case integer(Int64)
        case blob(Data)
    }

    struct StoreError: LocalizedError {
        let message: String
        var errorDescription: String? { "Reading the Messages database failed: \(message)" }
    }

    private var handle: OpaquePointer?
    private var columnCache: [String: Set<String>] = [:]
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Opens `path` read-only. `immutable` must match how the other connection on the same
    /// grant was opened, or the sandbox refuses this one.
    init(path: String, immutable: Bool) throws {
        var components = URLComponents()
        components.scheme = "file"
        components.path = path
        components.queryItems =
            immutable
            ? [URLQueryItem(name: "immutable", value: "1"), URLQueryItem(name: "mode", value: "ro")]
            : [URLQueryItem(name: "mode", value: "ro")]
        guard let uri = components.string else {
            throw StoreError(message: "cannot build SQLite URI for \(path)")
        }
        var h: OpaquePointer?
        let rc = sqlite3_open_v2(
            uri,
            &h,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX,
            nil
        )
        guard rc == SQLITE_OK, let h else {
            let message = h.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite error \(rc)"
            if let h { sqlite3_close(h) }
            throw StoreError(message: message)
        }
        sqlite3_busy_timeout(h, 1000)
        handle = h
    }

    deinit { close() }

    func close() {
        if let handle { sqlite3_close(handle) }
        handle = nil
    }

    /// Runs `body` inside one read transaction, so that every query sees the same database.
    func snapshot<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN DEFERRED")
        defer { try? execute("COMMIT") }
        return try body()
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw StoreError(message: String(cString: sqlite3_errmsg(handle)))
        }
    }

    /// Runs a query and calls `row` for each result.
    func query(_ sql: String, _ bindings: [Binding] = [], row: (Row) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError(message: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(stmt) }
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch binding {
            case .text(let value):
                sqlite3_bind_text(stmt, index, value, -1, Self.transient)
            case .integer(let value):
                sqlite3_bind_int64(stmt, index, value)
            case .blob(let value):
                _ = value.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(stmt, index, bytes.baseAddress, Int32(bytes.count), Self.transient)
                }
            }
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                try row(Row(stmt: stmt))
            } else if rc == SQLITE_DONE {
                return
            } else {
                throw StoreError(message: String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    /// One result row, read by column position.
    struct Row {
        fileprivate let stmt: OpaquePointer

        func text(_ column: Int32) -> String? {
            sqlite3_column_text(stmt, column).map { String(cString: $0) }
        }

        func int(_ column: Int32) -> Int64 {
            sqlite3_column_int64(stmt, column)
        }

        func isNull(_ column: Int32) -> Bool {
            sqlite3_column_type(stmt, column) == SQLITE_NULL
        }

        func data(_ column: Int32) -> Data? {
            guard sqlite3_column_type(stmt, column) == SQLITE_BLOB,
                let bytes = sqlite3_column_blob(stmt, column)
            else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
        }
    }

    /// The columns a table has in this version of chat.db.
    func columns(of table: String) throws -> Set<String> {
        if let cached = columnCache[table] { return cached }
        var names: Set<String> = []
        try query("PRAGMA table_info(\(table))") { row in
            if let name = row.text(1) { names.insert(name) }
        }
        columnCache[table] = names
        return names
    }

    /// `alias.column`, or `NULL` when this chat.db has no such column.
    private func column(_ alias: String, _ table: String, _ name: String) throws -> String {
        try columns(of: table).contains(name) ? "\(alias).\(name)" : "NULL"
    }

    private static func chunks<T>(_ values: [T], size: Int) -> [[T]] {
        stride(from: 0, to: values.count, by: size).map { Array(values[$0 ..< min($0 + size, values.count)]) }
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    // MARK: Handles

    /// The handles in chat.db that match phone numbers or email addresses as given,
    /// the same way the iMessage package matches them: exactly, as typed, or as a suffix.
    func handles(matching aliases: [String]) throws -> [String] {
        let pairs: [(raw: String, normalized: String)] = aliases.compactMap { alias in
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            let norm: String
            if trimmed.contains("@") {
                norm = trimmed.lowercased()
            } else {
                norm = trimmed.replacingOccurrences(of: #"[\s()\-.]"#, with: "", options: .regularExpression)
            }
            return norm.isEmpty ? nil : (raw: alias, normalized: norm)
        }
        guard !pairs.isEmpty else { return [] }
        let normalized = pairs.map(\.normalized)
        let rawAliases = pairs.map(\.raw)
        let escapedSuffixes = normalized.map { value in
            value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
        }
        let p = Self.placeholders(pairs.count)
        let suffix = escapedSuffixes.map { _ in #"h.id LIKE '%' || ? ESCAPE '\'"# }.joined(separator: " OR ")
        var result: [String] = []
        let bindings =
            normalized.map(Binding.text) + rawAliases.map(Binding.text) + escapedSuffixes.map(Binding.text)
        try query(
            """
            SELECT DISTINCT h.id FROM handle h
            WHERE h.id IN (\(p)) OR h.uncanonicalized_id IN (\(p)) OR (\(suffix))
            LIMIT 200
            """,
            bindings
        ) { row in
            if let id = row.text(0), !result.contains(id) { result.append(id) }
        }
        return result
    }

    // MARK: Conversations

    struct ChatRow: Equatable, Sendable {
        let rowID: Int64
        let guid: String
        let displayName: String?
        let identifier: String?
        let style: Int?
        let service: String?
        let isArchived: Bool
        /// When I last read the conversation, as Messages records it.
        var lastReadAt: Date? = nil
        /// Whether Messages filed the conversation under unknown senders or junk.
        var isFiltered: Bool = false
        var participants: [String] = []
        var unreadCount: Int = 0
        var lastMessage: MessageRow?

        var isGroup: Bool { MessagesDecoding.isGroup(style: style, participantCount: participants.count) }
    }

    /// Every conversation with at least one message, newest activity first, with its
    /// participants, unread count, and last message (reactions and group events left out).
    func chats() throws -> [ChatRow] {
        var chats = try chatRows(guids: nil)
        let plain = try plainMessageCondition(alias: "m")
        try query(
            """
            SELECT cmj.chat_id, COUNT(*) FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            WHERE m.is_read = 0 AND m.is_from_me = 0 AND \(plain)
            GROUP BY cmj.chat_id
            """
        ) { row in
            chats[row.int(0)]?.unreadCount = Int(row.int(1))
        }

        var lastByChat: [Int64: Int64] = [:]
        try query(
            """
            SELECT cmj.chat_id, MAX(cmj.message_id) FROM chat_message_join cmj
            JOIN message m ON m.ROWID = cmj.message_id
            WHERE \(plain)
            GROUP BY cmj.chat_id
            """
        ) { row in
            lastByChat[row.int(0)] = row.int(1)
        }
        let lastMessages = try messages(rowIDs: Array(lastByChat.values))
        let byRowID = Dictionary(lastMessages.map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })
        for (chatID, messageID) in lastByChat {
            chats[chatID]?.lastMessage = byRowID[messageID]
        }

        return chats.values
            .filter { $0.lastMessage != nil }
            .sorted { ($0.lastMessage?.date ?? .distantPast) > ($1.lastMessage?.date ?? .distantPast) }
    }

    /// Conversations by guid, with their participants; every conversation when `guids` is `nil`.
    func chatRows(guids: [String]?) throws -> [Int64: ChatRow] {
        let archived = try column("c", "chat", "is_archived")
        let lastRead = try column("c", "chat", "last_read_message_timestamp")
        let filtered = try column("c", "chat", "is_filtered")
        var chats: [Int64: ChatRow] = [:]
        var sql = """
            SELECT c.ROWID, c.guid, c.display_name, c.chat_identifier, c.style, c.service_name, \(archived),
                \(lastRead), \(filtered)
            FROM chat c
            """
        var bindings: [Binding] = []
        if let guids {
            guard !guids.isEmpty else { return [:] }
            sql += " WHERE c.guid IN (\(Self.placeholders(guids.count)))"
            bindings = guids.map(Binding.text)
        }
        try query(sql, bindings) { row in
            guard let guid = row.text(1) else { return }
            chats[row.int(0)] = ChatRow(
                rowID: row.int(0),
                guid: guid,
                displayName: row.text(2).flatMap { $0.isEmpty ? nil : $0 },
                identifier: row.text(3),
                style: row.isNull(4) ? nil : Int(row.int(4)),
                service: MessagesDecoding.chatService(serviceName: row.text(5), guid: guid),
                isArchived: row.int(6) != 0,
                lastReadAt: MessagesDecoding.date(row.int(7)),
                isFiltered: row.int(8) != 0
            )
        }

        try query(
            """
            SELECT chj.chat_id, h.id FROM chat_handle_join chj
            JOIN handle h ON h.ROWID = chj.handle_id
            ORDER BY chj.chat_id, h.ROWID
            """
        ) { row in
            guard let id = row.text(1), chats[row.int(0)] != nil else { return }
            if !(chats[row.int(0)]?.participants.contains(id) ?? true) {
                chats[row.int(0)]?.participants.append(id)
            }
        }
        return chats
    }

    /// Any row but a reaction: messages and group events.
    private func notReactionCondition(alias m: String) throws -> String {
        guard try columns(of: "message").contains("associated_message_type") else { return "1 = 1" }
        return
            "NOT (IFNULL(\(m).associated_message_type, 0) = 1000 OR IFNULL(\(m).associated_message_type, 0) BETWEEN 2000 AND 3999)"
    }

    /// A message that is neither a reaction nor a group event (renames, members joining).
    private func plainMessageCondition(alias m: String) throws -> String {
        var conditions: [String] = []
        let messageColumns = try columns(of: "message")
        if messageColumns.contains("associated_message_type") {
            conditions.append(
                "NOT (IFNULL(\(m).associated_message_type, 0) = 1000 OR IFNULL(\(m).associated_message_type, 0) BETWEEN 2000 AND 3999)"
            )
        }
        if messageColumns.contains("item_type") {
            conditions.append("IFNULL(\(m).item_type, 0) = 0")
        }
        return conditions.isEmpty ? "1 = 1" : conditions.joined(separator: " AND ")
    }

    // MARK: Messages

    struct MessageRow: Equatable, Sendable {
        let rowID: Int64
        let guid: String
        let text: String?
        let attributedBody: Data?
        let date: Date?
        let isFromMe: Bool
        let senderHandle: String?
        let service: String?
        let isRead: Bool
        let dateRead: Date?
        let dateDelivered: Date?
        let isDelivered: Bool
        let error: Int
        let dateEdited: Date?
        let dateRetracted: Date?
        let summaryInfo: Data?
        let associatedGUID: String?
        let associatedType: Int
        let associatedEmoji: String?
        let threadOriginatorGUID: String?
        let threadOriginatorPart: String?
        let expressiveStyle: String?
        let balloonBundleID: String?
        let payloadData: Data?
        let isAudioMessage: Bool
        let chatGUID: String?
        let chatService: String?
        /// Whether chat.db records attachments for the message.
        let hasAttachments: Bool
        /// Which of my phone numbers or email addresses the message went to or from.
        var sentFrom: String? = nil
        /// Whether an iMessage was sent again as a text message.
        var wasDowngraded: Bool = false
        var datePlayed: Date? = nil
        /// Send Later: a nonzero `schedule_type` marks a scheduled message.
        var scheduleType: Int = 0
        var scheduleState: Int = 0
        /// 0 for a message; other values are group events and shares.
        var itemType: Int = 0
        var groupActionType: Int = 0
        var groupTitle: String? = nil
        /// The other person in a group event, such as who was added.
        var otherHandle: String? = nil
        var shareStatus: Int = 0
        var shareDirection: Int = 0
        var isPlayed: Bool = false

        /// The body: plain `text`, or the decoded attributed body that newer messages store instead.
        var body: MessagesDecoding.Body {
            let decoded = attributedBody.flatMap(MessagesDecoding.body(from:))
            if let text, !text.isEmpty {
                var body = decoded ?? MessagesDecoding.Body(text: text)
                body.text = text
                return body
            }
            return decoded ?? MessagesDecoding.Body(text: "")
        }

        /// The service the message went out on: its own, else its conversation's.
        var serviceName: String? {
            MessagesDecoding.serviceName(service) ?? chatService
        }
    }

    private func messageSelect() throws -> String {
        func c(_ name: String) throws -> String { try column("m", "message", name) }
        let hasOtherHandle = try columns(of: "message").contains("other_handle")
        let otherHandle = hasOtherHandle ? "oh.id" : "NULL"
        let otherHandleJoin = hasOtherHandle ? "LEFT JOIN handle oh ON oh.ROWID = m.other_handle" : ""
        return """
            SELECT m.ROWID, m.guid, m.text, m.attributedBody, m.date, m.is_from_me, h.id, m.service,
                \(try c("is_read")), \(try c("date_read")), \(try c("date_delivered")), \(try c("is_delivered")),
                \(try c("error")), \(try c("date_edited")), \(try c("date_retracted")), \(try c("message_summary_info")),
                \(try c("associated_message_guid")), \(try c("associated_message_type")),
                \(try c("associated_message_emoji")), \(try c("thread_originator_guid")),
                \(try c("thread_originator_part")), \(try c("expressive_send_style_id")),
                \(try c("balloon_bundle_id")), \(try c("payload_data")), \(try c("is_audio_message")),
                c.guid, c.service_name, \(try c("cache_has_attachments")),
                \(try c("destination_caller_id")), \(try c("was_downgraded")), \(try c("date_played")),
                \(try c("schedule_type")), \(try c("schedule_state")), \(try c("item_type")),
                \(try c("group_action_type")), \(try c("group_title")), \(otherHandle),
                \(try c("share_status")), \(try c("share_direction")), \(try c("is_played"))
            FROM message m
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            \(otherHandleJoin)
            LEFT JOIN chat c ON c.ROWID = (
                SELECT cmj.chat_id FROM chat_message_join cmj
                WHERE cmj.message_id = m.ROWID ORDER BY cmj.chat_id LIMIT 1
            )
            """
    }

    private static func messageRow(_ row: Row) -> MessageRow? {
        guard let guid = row.text(1) else { return nil }
        let chatGUID = row.text(25)
        return MessageRow(
            rowID: row.int(0),
            guid: guid,
            text: row.text(2),
            attributedBody: row.data(3),
            date: MessagesDecoding.date(row.int(4)),
            isFromMe: row.int(5) != 0,
            senderHandle: row.text(6),
            service: row.text(7),
            isRead: row.int(8) != 0,
            dateRead: MessagesDecoding.date(row.int(9)),
            dateDelivered: MessagesDecoding.date(row.int(10)),
            isDelivered: row.int(11) != 0,
            error: Int(row.int(12)),
            dateEdited: MessagesDecoding.date(row.int(13)),
            dateRetracted: MessagesDecoding.date(row.int(14)),
            summaryInfo: row.data(15),
            associatedGUID: row.text(16),
            associatedType: Int(row.int(17)),
            associatedEmoji: row.text(18),
            threadOriginatorGUID: row.text(19).flatMap { $0.isEmpty ? nil : $0 },
            threadOriginatorPart: row.text(20),
            expressiveStyle: row.text(21).flatMap { $0.isEmpty ? nil : $0 },
            balloonBundleID: row.text(22).flatMap { $0.isEmpty ? nil : $0 },
            payloadData: row.data(23),
            isAudioMessage: row.int(24) != 0,
            chatGUID: chatGUID,
            chatService: MessagesDecoding.chatService(serviceName: row.text(26), guid: chatGUID),
            hasAttachments: row.int(27) != 0,
            sentFrom: row.text(28).flatMap { $0.isEmpty ? nil : $0 },
            wasDowngraded: row.int(29) != 0,
            datePlayed: MessagesDecoding.date(row.int(30)),
            scheduleType: Int(row.int(31)),
            scheduleState: Int(row.int(32)),
            itemType: Int(row.int(33)),
            groupActionType: Int(row.int(34)),
            groupTitle: row.text(35).flatMap { $0.isEmpty ? nil : $0 },
            otherHandle: row.text(36),
            shareStatus: Int(row.int(37)),
            shareDirection: Int(row.int(38)),
            isPlayed: row.int(39) != 0
        )
    }

    /// Messages by row.
    func messages(rowIDs: [Int64]) throws -> [MessageRow] {
        var result: [MessageRow] = []
        let select = try messageSelect()
        for chunk in Self.chunks(rowIDs, size: 500) {
            try query("\(select) WHERE m.ROWID IN (\(Self.placeholders(chunk.count)))", chunk.map(Binding.integer)) {
                if let message = Self.messageRow($0) { result.append(message) }
            }
        }
        return result
    }

    /// Messages by guid.
    func messages(guids: [String]) throws -> [MessageRow] {
        var result: [MessageRow] = []
        let select = try messageSelect()
        for chunk in Self.chunks(guids, size: 500) {
            try query("\(select) WHERE m.guid IN (\(Self.placeholders(chunk.count)))", chunk.map(Binding.text)) {
                if let message = Self.messageRow($0) { result.append(message) }
            }
        }
        return result
    }

    /// Which messages to read.
    struct MessageFilter: Equatable, Sendable {
        var chatGUIDs: [String] = []
        /// Only these messages, by guid.
        var guids: [String] = []
        /// Only the threaded replies to this message, by guid.
        var threadOriginatorGUID: String?
        /// Messages from these handles, and mine in conversations with them.
        var handles: [String] = []
        var dateRange: Range<Date>?
        /// Matched against the text, case-insensitively.
        var search: String?
        /// `true`: read messages; `false`: unread incoming messages.
        var isRead: Bool?
        /// Only messages from me (`true`) or from others (`false`).
        var isFromMe: Bool?
        /// Only messages with an attachment of one of these kinds.
        var attachmentKinds: Set<MessagesDecoding.AttachmentKind> = []
        /// Include group events (renames, people joining or leaving) as well as messages.
        var includeEvents = false
    }

    /// Plain messages (not reactions or group events) that match `filter`, newest first.
    /// `accept` filters further in Swift; pages are read until `limit` messages pass it.
    func messages(
        _ filter: MessageFilter,
        limit: Int,
        accept: (MessageRow) -> Bool = { _ in true }
    ) throws -> [MessageRow] {
        var conditions = [
            filter.includeEvents ? try notReactionCondition(alias: "m") : try plainMessageCondition(alias: "m")
        ]
        var bindings: [Binding] = []
        if !filter.attachmentKinds.isEmpty {
            let attachmentColumns = try columns(of: "attachment")
            let kinds = filter.attachmentKinds.sorted { $0.rawValue < $1.rawValue }
                .map { "(\(MessagesDecoding.attachmentCondition($0, columns: attachmentColumns)))" }
            let hidden = attachmentColumns.contains("hide_attachment") ? "a.hide_attachment = 0 AND " : ""
            conditions.append(
                """
                m.ROWID IN (
                    SELECT j.message_id FROM message_attachment_join j
                    JOIN attachment a ON a.ROWID = j.attachment_id
                    WHERE \(hidden)(\(kinds.joined(separator: " OR ")))
                )
                """
            )
        }

        if !filter.guids.isEmpty {
            conditions.append("m.guid IN (\(Self.placeholders(filter.guids.count)))")
            bindings += filter.guids.map(Binding.text)
        }
        if let root = filter.threadOriginatorGUID {
            // As upstream (mattt/iMCP#411): native iMessage replies whose stored thread root is `root`,
            // in a conversation that also holds the root, leaving out tapbacks and edited or unsent replies.
            let required: Set<String> = [
                "thread_originator_guid", "associated_message_type", "date_edited", "date_retracted",
            ]
            if required.isSubset(of: try columns(of: "message")) {
                conditions.append(
                    """
                    m.thread_originator_guid = ? AND m.guid <> ? AND m.service = 'iMessage'
                    AND COALESCE(m.associated_message_type, 0) = 0
                    AND COALESCE(m.date_edited, 0) = 0 AND COALESCE(m.date_retracted, 0) = 0
                    AND EXISTS (
                        SELECT 1 FROM message root
                        JOIN chat_message_join root_link ON root_link.message_id = root.ROWID
                        JOIN chat_message_join reply_link
                            ON reply_link.chat_id = root_link.chat_id AND reply_link.message_id = m.ROWID
                        WHERE root.guid = ? AND root.service = 'iMessage'
                    )
                    """
                )
                bindings += [.text(root), .text(root), .text(root)]
            } else {
                conditions.append("0 = 1")
            }
        }
        if !filter.chatGUIDs.isEmpty {
            conditions.append(
                """
                m.ROWID IN (
                    SELECT cmj.message_id FROM chat_message_join cmj
                    JOIN chat c2 ON c2.ROWID = cmj.chat_id
                    WHERE c2.guid IN (\(Self.placeholders(filter.chatGUIDs.count)))
                )
                """
            )
            bindings += filter.chatGUIDs.map(Binding.text)
        }
        if !filter.handles.isEmpty {
            let p = Self.placeholders(filter.handles.count)
            // My messages sent from another device have no handle,
            // so they are matched through their conversation.
            conditions.append(
                """
                (
                    m.handle_id IN (SELECT ROWID FROM handle WHERE id IN (\(p)))
                    OR (m.is_from_me = 1 AND m.ROWID IN (
                        SELECT cmj.message_id FROM chat_message_join cmj
                        JOIN chat_handle_join chj ON chj.chat_id = cmj.chat_id
                        JOIN handle h2 ON h2.ROWID = chj.handle_id
                        WHERE h2.id IN (\(p))
                    ))
                )
                """
            )
            bindings += filter.handles.map(Binding.text) + filter.handles.map(Binding.text)
        }
        if let range = filter.dateRange {
            conditions.append("m.date >= ? AND m.date < ?")
            bindings += [
                .integer(MessagesDecoding.nanoseconds(range.lowerBound)),
                .integer(MessagesDecoding.nanoseconds(range.upperBound)),
            ]
        }
        switch filter.isRead {
        case true?: conditions.append("(m.is_read = 1 OR m.date_read > 0)")
        case false?: conditions.append("(m.is_from_me = 0 AND m.is_read = 0)")
        case nil: break
        }
        if let isFromMe = filter.isFromMe {
            conditions.append("m.is_from_me = \(isFromMe ? 1 : 0)")
        }
        var verify: (MessageRow) -> Bool = { _ in true }
        if let search = filter.search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            // Newer messages keep their text only in attributedBody. SQL can't decode it, but the
            // text sits in it as UTF-8: lower() folds ASCII letters across the whole blob (it
            // reads every byte, NULs included), and exact capitalizations cover other letters.
            // Every candidate is checked again on its decoded text.
            let escaped =
                search
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let variants = Array(
                Set([search, search.lowercased(), search.uppercased(), search.capitalized])
            ).sorted()
            let blobConditions =
                (["instr(lower(CAST(m.attributedBody AS TEXT)), ?) > 0"]
                + variants.map { _ in "instr(m.attributedBody, ?) > 0" }).joined(separator: " OR ")
            conditions.append(
                "(m.text LIKE ? ESCAPE '\\' OR (m.attributedBody IS NOT NULL AND (\(blobConditions))))"
            )
            bindings.append(.text("%\(escaped)%"))
            bindings.append(.text(search.lowercased()))
            bindings += variants.map { .blob(Data($0.utf8)) }
            verify = { $0.body.text.localizedCaseInsensitiveContains(search) }
        }

        let sql = """
            \(try messageSelect())
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY m.date DESC, m.ROWID DESC
            LIMIT ? OFFSET ?
            """
        let pageSize = max(limit * 2, 100)
        var offset = 0
        var result: [MessageRow] = []
        while result.count < limit {
            var page: [MessageRow] = []
            try query(sql, bindings + [.integer(Int64(pageSize)), .integer(Int64(offset))]) {
                if let message = Self.messageRow($0) { page.append(message) }
            }
            for message in page where verify(message) && accept(message) {
                result.append(message)
                if result.count == limit { break }
            }
            if page.count < pageSize { break }
            offset += pageSize
            // A search can't scan the whole history page by page forever.
            if offset >= 200_000 { break }
        }
        return result
    }

    // MARK: Reactions and replies

    /// The reaction rows pointing at the given messages, oldest first.
    func reactions(to guids: [String]) throws -> [ReactionEvent] {
        let messageColumns = try columns(of: "message")
        guard messageColumns.contains("associated_message_guid"),
            messageColumns.contains("associated_message_type")
        else { return [] }
        let emoji = try column("m", "message", "associated_message_emoji")
        var events: [ReactionEvent] = []
        for chunk in Self.chunks(guids, size: 50) {
            let spellings = chunk.flatMap { MessagesDecoding.associatedSpellings(of: $0) }
            try query(
                """
                SELECT m.guid, m.associated_message_guid, m.associated_message_type, \(emoji),
                    m.is_from_me, h.id, m.date
                FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
                WHERE m.associated_message_guid IN (\(Self.placeholders(spellings.count)))
                ORDER BY m.date, m.ROWID
                """,
                spellings.map(Binding.text)
            ) { row in
                guard let guid = row.text(0),
                    let target = MessagesDecoding.associatedTarget(row.text(1)),
                    let tapback = MessagesDecoding.tapback(type: Int(row.int(2)), emoji: row.text(3))
                else { return }
                events.append(
                    ReactionEvent(
                        guid: guid,
                        targetGUID: target.guid,
                        part: target.part,
                        sender: row.int(4) != 0 ? "me" : (row.text(5) ?? "unknown"),
                        date: MessagesDecoding.date(row.int(6)),
                        tapback: tapback
                    )
                )
            }
        }
        return events.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }

    /// How many threaded replies each message has.
    func replyCounts(of guids: [String]) throws -> [String: Int] {
        guard try columns(of: "message").contains("thread_originator_guid") else { return [:] }
        var counts: [String: Int] = [:]
        for chunk in Self.chunks(guids, size: 500) {
            try query(
                """
                SELECT thread_originator_guid, COUNT(*) FROM message
                WHERE thread_originator_guid IN (\(Self.placeholders(chunk.count)))
                GROUP BY thread_originator_guid
                """,
                chunk.map(Binding.text)
            ) { row in
                if let guid = row.text(0) { counts[guid] = Int(row.int(1)) }
            }
        }
        return counts
    }

    // MARK: Attachments

    struct AttachmentRow: Equatable, Sendable {
        let messageRowID: Int64
        let guid: String
        let filename: String?
        let transferName: String?
        let mimeType: String?
        let uti: String?
        let totalBytes: Int64
        let isSticker: Bool
        let createdAt: Date?
        /// Genmoji, Memoji, a sticker the person made, or an app's sticker.
        var stickerSource: String? = nil
        /// A Genmoji's description, or an emoji image's.
        var emojiDescription: String? = nil
        /// The app the attachment is credited to.
        var appName: String? = nil

        var kind: MessagesDecoding.AttachmentKind {
            MessagesDecoding.attachmentKind(mimeType: mimeType, uti: uti, isSticker: isSticker)
        }

        var name: String? {
            if let transferName, !transferName.isEmpty { return transferName }
            return filename.map { ($0 as NSString).lastPathComponent }
        }
    }

    /// The visible attachments of the given messages, in chat.db order.
    /// Hidden ones (Messages' own plug-in payloads) are left out.
    func attachments(ofMessages rowIDs: [Int64]) throws -> [Int64: [AttachmentRow]] {
        let uti = try column("a", "attachment", "uti")
        let sticker = try column("a", "attachment", "is_sticker")
        let created = try column("a", "attachment", "created_date")
        let stickerInfo = try column("a", "attachment", "sticker_user_info")
        let emoji = try column("a", "attachment", "emoji_image_short_description")
        let attribution = try column("a", "attachment", "attribution_info")
        let hidden = try columns(of: "attachment").contains("hide_attachment") ? "AND a.hide_attachment = 0" : ""
        var result: [Int64: [AttachmentRow]] = [:]
        for chunk in Self.chunks(rowIDs, size: 500) {
            try query(
                """
                SELECT j.message_id, a.guid, a.filename, a.transfer_name, a.mime_type, \(uti),
                    a.total_bytes, \(sticker), \(created), \(stickerInfo), \(emoji), \(attribution)
                FROM message_attachment_join j
                JOIN attachment a ON a.ROWID = j.attachment_id
                WHERE j.message_id IN (\(Self.placeholders(chunk.count))) \(hidden)
                ORDER BY j.message_id, a.ROWID
                """,
                chunk.map(Binding.integer)
            ) { row in
                guard let guid = row.text(1) else { return }
                result[row.int(0), default: []].append(
                    AttachmentRow(
                        messageRowID: row.int(0),
                        guid: guid,
                        filename: row.text(2),
                        transferName: row.text(3),
                        mimeType: row.text(4),
                        uti: row.text(5),
                        totalBytes: row.int(6),
                        isSticker: row.int(7) != 0,
                        createdAt: MessagesDecoding.date(row.int(8)),
                        stickerSource: MessagesDecoding.stickerSource(userInfo: row.data(9)),
                        emojiDescription: row.text(10).flatMap { $0.isEmpty ? nil : $0 },
                        appName: MessagesDecoding.attributionName(row.data(11))
                    )
                )
            }
        }
        return result
    }

    // MARK: Polls

    /// Each poll's current votes: a voter's latest update replaces their earlier votes.
    /// Returns the option ids each handle chose, by poll guid.
    func pollVotes(for pollGUIDs: [String]) throws -> [String: [String: [String]]] {
        let messageColumns = try columns(of: "message")
        guard messageColumns.contains("balloon_bundle_id"), messageColumns.contains("payload_data"),
            messageColumns.contains("associated_message_guid"), !pollGUIDs.isEmpty
        else { return [:] }
        var result: [String: [String: [String]]] = [:]
        for chunk in Self.chunks(pollGUIDs, size: 50) {
            let spellings = chunk.flatMap { MessagesDecoding.associatedSpellings(of: $0) }
            try query(
                """
                SELECT m.associated_message_guid, m.payload_data FROM message m
                WHERE m.balloon_bundle_id LIKE '%com.apple.messages.Polls%'
                    AND m.associated_message_guid IN (\(Self.placeholders(spellings.count)))
                ORDER BY m.date, m.ROWID
                """,
                spellings.map(Binding.text)
            ) { row in
                guard let target = MessagesDecoding.associatedTarget(row.text(0))?.guid,
                    let payload = row.data(1), let poll = MessagesDecoding.poll(payload: payload)
                else { return }
                for (handle, votes) in Dictionary(grouping: poll.votes, by: \.handle) {
                    result[target, default: [:]][handle] = votes.map(\.optionID)
                }
            }
        }
        return result
    }

    // MARK: Services

    /// The service to send to a handle on, judged from history: the service of the newest
    /// message in a one-to-one conversation with it, else the services chat.db knows the handle
    /// on (iMessage first, then RCS, then SMS). `nil` when chat.db has no history with it.
    func historyService(for handles: [String]) throws -> (service: String, reason: String)? {
        guard !handles.isEmpty else { return nil }
        let p = Self.placeholders(handles.count)
        var newest: String?
        try query(
            """
            SELECT m.service FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            JOIN chat c ON c.ROWID = cmj.chat_id
            WHERE c.chat_identifier IN (\(p)) AND IFNULL(c.style, 45) = 45 AND m.service IS NOT NULL
                AND \(try plainMessageCondition(alias: "m"))
            ORDER BY m.date DESC LIMIT 1
            """,
            handles.map(Binding.text)
        ) { newest = $0.text(0) }
        if let service = MessagesDecoding.serviceName(newest) {
            return (service, "the newest message in your conversation with them went by \(service)")
        }
        var known: Set<String> = []
        try query("SELECT service FROM handle WHERE id IN (\(p))", handles.map(Binding.text)) { row in
            if let service = MessagesDecoding.serviceName(row.text(0)) { known.insert(service) }
        }
        for service in ["iMessage", "RCS", "SMS"] where known.contains(service) {
            return (service, "Messages knows them on \(service)")
        }
        return nil
    }

    /// How many reactions of each kind each service carried, from my own history.
    func reactionCounts() throws -> [String: [String: Int]] {
        guard try columns(of: "message").contains("associated_message_type") else { return [:] }
        let emoji = try column("m", "message", "associated_message_emoji")
        var counts: [String: [String: Int]] = [:]
        try query(
            """
            SELECT m.service, m.associated_message_type, \(emoji) IS NOT NULL, COUNT(*) FROM message m
            WHERE m.associated_message_type = 1000 OR m.associated_message_type BETWEEN 2000 AND 2007
            GROUP BY 1, 2, 3
            """
        ) { row in
            guard let tapback = MessagesDecoding.tapback(type: Int(row.int(1)), emoji: row.int(2) != 0 ? "?" : nil)
            else { return }
            let service = MessagesDecoding.serviceName(row.text(0)) ?? "unknown"
            counts[service, default: [:]][tapback.kind, default: 0] += Int(row.int(3))
        }
        return counts
    }

    // MARK: Sent attachments

    /// My messages with attachments in rows newer than `baseline`, for finding a sent file.
    func outgoingAttachments(after baseline: Int64) throws -> [(message: MessageRow, attachments: [AttachmentRow])] {
        var rowIDs: [Int64] = []
        try query(
            """
            SELECT DISTINCT m.ROWID FROM message m
            JOIN message_attachment_join j ON j.message_id = m.ROWID
            WHERE m.ROWID > ? AND m.is_from_me = 1
            ORDER BY m.ROWID LIMIT 200
            """,
            [.integer(baseline)]
        ) { row in rowIDs.append(row.int(0)) }
        let messages = try messages(rowIDs: rowIDs)
        let attachments = try attachments(ofMessages: rowIDs)
        return messages.map { ($0, attachments[$0.rowID] ?? []) }
    }

    /// The newest message row.
    func latestMessageRowID() throws -> Int64 {
        var rowID: Int64 = 0
        try query("SELECT IFNULL(MAX(ROWID), 0) FROM message") { rowID = $0.int(0) }
        return rowID
    }
}

// MARK: - Contact names

/// Names for handles from the person's contacts, used only when iMCP already has
/// access to Contacts; nothing here asks for it.
final class MessagesContactNames: @unchecked Sendable {
    static let shared = MessagesContactNames()

    private let lock = NSLock()
    private var contactStore: CNContactStore?
    private var cache: (built: Date, names: [String: String])?
    private let lifetime: TimeInterval = 120

    private func sharedContactStore() -> CNContactStore {
        lock.withLock {
            if let contactStore { return contactStore }
            let created = CNContactStore()
            contactStore = created
            return created
        }
    }

    /// Whether Contacts can be read without asking.
    static var isAuthorized: Bool {
        CNContactStore.authorizationStatus(for: .contacts) == .authorized
    }

    /// The key a handle is looked up by: an email in lowercase,
    /// or a phone number's last ten digits (all of them when it has fewer).
    static func key(for handle: String) -> String? {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@") { return trimmed.lowercased() }
        let digits = trimmed.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return String(digits.suffix(10))
    }

    /// The contact name for a handle, or `nil`.
    func name(for handle: String) -> String? {
        guard let key = Self.key(for: handle) else { return nil }
        return names()[key]
    }

    private func names() -> [String: String] {
        let cached: [String: String]? = lock.withLock {
            if let cache, Date().timeIntervalSince(cache.built) < lifetime { return cache.names }
            return nil
        }
        if let cached { return cached }
        guard Self.isAuthorized else { return [:] }
        var names: [String: String] = [:]
        let keys: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        do {
            try sharedContactStore().enumerateContacts(with: request) { contact, _ in
                let full = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
                let name = full.isEmpty ? contact.organizationName : full
                guard !name.isEmpty else { return }
                for phone in contact.phoneNumbers {
                    if let key = Self.key(for: phone.value.stringValue), names[key] == nil {
                        names[key] = name
                    }
                }
                for email in contact.emailAddresses {
                    if let key = Self.key(for: email.value as String), names[key] == nil {
                        names[key] = name
                    }
                }
            }
            lock.withLock { cache = (Date(), names) }
        } catch {
            log.error("Could not read contact names: \(error.localizedDescription, privacy: .public)")
        }
        return names
    }

    /// Phone numbers and email addresses of contacts whose name matches `name`.
    func handles(forName name: String) -> [String] {
        guard Self.isAuthorized else { return [] }
        let keys: [CNKeyDescriptor] = [
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
        ]
        guard
            let contacts = try? sharedContactStore().unifiedContacts(
                matching: CNContact.predicateForContacts(matchingName: name),
                keysToFetch: keys
            )
        else { return [] }
        return contacts.flatMap { contact in
            contact.phoneNumbers.map { $0.value.stringValue } + contact.emailAddresses.map { $0.value as String }
        }
    }
}
