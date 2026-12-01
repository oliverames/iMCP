import Foundation
import MCP
import OSLog

private let log = Logger.service("messages")

/// Asks iMCP Helper to do one thing to one message in the Messages window.
/// Tests replace it so that no helper or Messages is needed.
struct MessagesActionClient: Sendable {
    var run: @Sendable (MessagesActionRequest) async throws -> MessagesActionResponse

    static let helper = MessagesActionClient { request in
        try await HomeService.shared.messagesAction(request)
    }
}

/// The helper ran into trouble. Some of its steps may have changed the conversation.
struct MessagesActionFailure: LocalizedError, Equatable {
    let message: String
    let performed: Bool
    let diagnostics: [String]

    var errorDescription: String? {
        var text = message
        if performed {
            text += " Some steps already ran, so call messages_fetch with messageId to see whether the change happened."
        }
        if !diagnostics.isEmpty {
            text += " What iMCP saw: " + diagnostics.suffix(12).joined(separator: "; ") + "."
        }
        return text
    }
}

/// What a message action needs, read from the Messages database in one snapshot.
struct MessagesActionContext: Equatable, Sendable {
    var row: MessagesStore.MessageRow
    var chat: MessagesStore.ChatRow
    var target: MessagesActionTarget
    /// My own current tapback on the message, when it is one of the six classic ones.
    var myTapback: MessagesTapbackKind?
    /// How many newer messages in the conversation show the target's text, which tells identical bubbles apart.
    var rankFromNewest: Int
    var openURL: String
    var expectedTitles: [String]
}

/// Decides, from the database alone, what an action needs and whether it landed.
enum MessagesActionPlanning {
    static func target(
        for row: MessagesStore.MessageRow,
        chat: MessagesStore.ChatRow?
    ) -> MessagesActionTarget {
        let body = row.body
        let edits = row.summaryInfo.flatMap(MessagesDecoding.editInfo(summaryInfo:))
        let versions = edits?.edits.filter { $0.part == 0 }.count ?? 0
        return MessagesActionTarget(
            guid: row.guid,
            text: MessagesDecoding.displayText(body.text, attachmentGUIDs: Set(body.attachmentGUIDs)),
            isFromMe: row.isFromMe,
            date: row.date,
            isRetracted: row.dateRetracted != nil || (edits?.unsentParts.contains(0) ?? false),
            service: row.serviceName ?? chat?.service,
            isGroup: chat?.isGroup ?? false,
            isPlainMessage: row.itemType == 0 && !MessagesDecoding.isReaction(type: row.associatedType),
            hasAttachments: row.hasAttachments,
            hasAppPayload: row.balloonBundleID != nil && row.balloonBundleID != MessagesDecoding.urlBalloonBundleID,
            editsMade: MessagesActionRules.editsMade(versionsOfFirstPart: versions)
        )
    }

    /// The `imessage:` or `sms:` link that opens a one-to-one conversation.
    static func openURL(handle: String, service: String?) -> String? {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            let encoded = trimmed.addingPercentEncoding(
                withAllowedCharacters: CharacterSet.urlHostAllowed.union(CharacterSet(charactersIn: "@"))
            )
        else { return nil }
        return (service == "iMessage" ? "imessage://" : "sms://") + encoded
    }

    /// How many messages newer than `row` show its text. The Messages window shows each as a bubble,
    /// and the helper counts bubbles from the bottom to pick the one.
    static func rankFromNewest(of row: MessagesStore.MessageRow, among newest: [MessagesStore.MessageRow]) -> Int {
        let text = MessagesDecoding.displayText(row.body.text)
        guard !text.isEmpty else { return 0 }
        return newest.filter { other in
            guard other.guid != row.guid,
                (other.date ?? .distantPast, other.rowID) > (row.date ?? .distantPast, row.rowID)
            else { return false }
            return MessagesUIMatching.contains(MessagesDecoding.displayText(other.body.text), phrase: text)
        }.count
    }

    /// Whether the change that the action should have made shows in the database.
    static func isDone(
        _ kind: MessagesActionKind,
        before: MessagesActionTarget,
        now row: MessagesStore.MessageRow,
        myTapbackNow: MessagesTapbackKind?,
        tapback: MessagesTapbackKind?,
        removing: Bool,
        newText: String?,
        replies: [MessagesStore.MessageRow]
    ) -> Bool {
        switch kind {
        case .locate:
            return true
        case .tapback:
            return removing ? myTapbackNow == nil : myTapbackNow == tapback
        case .reply:
            guard let newText else { return false }
            let wanted = MessagesUIMatching.normalize(newText)
            return replies.contains {
                $0.isFromMe && MessagesUIMatching.normalize(MessagesDecoding.displayText($0.body.text)) == wanted
            }
        case .edit:
            guard let newText else { return false }
            let after = target(for: row, chat: nil)
            return row.dateEdited != nil
                && (after.editsMade > before.editsMade
                    || MessagesUIMatching.normalize(after.text) == MessagesUIMatching.normalize(newText))
        case .unsend:
            return target(for: row, chat: nil).isRetracted
        }
    }
}

extension MessageService {
    @ToolBuilder var actionTools: [Tool] {
        Tool(
            name: "messages_tapback",
            description:
                """
                React to a message with a tapback (love, like, dislike, laugh, emphasize, or question). \
                Give messageId, the @id that messages_fetch returns, and tapback. \
                Works on iMessage messages in one-to-one conversations. \
                Messages has no scripting route for this, so iMCP Helper does what a person does in the Messages window: \
                it opens the conversation, picks out the message by its text, and taps the reaction. \
                That needs Accessibility turned on for iMCP Helper in System Settings > Privacy & Security, \
                and it brings Messages to the front. \
                Unless the user has turned on Approve automatically, they must confirm the conversation, message, and tapback in iMCP. \
                A tapback you already gave the same way is refused unless remove is true, which takes it away. \
                Set dryRun to true to check that the message can be found, without asking the user and without changing anything. \
                The result says verified when iMCP saw the reaction in the Messages database.
                """,
            inputSchema: .object(
                properties: [
                    "messageId": .string(description: "The message's @id from messages_fetch"),
                    "tapback": .string(
                        description: "The reaction",
                        enum: MessagesTapbackKind.allCases.map { .string($0.rawValue) }
                    ),
                    "remove": .boolean(
                        description: "Take away your tapback instead of adding it. It must be the same tapback",
                        default: false
                    ),
                    "dryRun": .boolean(
                        description: "Only check that the message can be found in the Messages window",
                        default: false
                    ),
                ],
                required: ["messageId", "tapback"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Send Tapback",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { arguments in
            try await self.performAction(.tapback, arguments)
        }

        Tool(
            name: "messages_reply",
            description:
                """
                Reply to a specific message as a threaded inline reply. \
                Give messageId, the @id that messages_fetch returns, and text. \
                Works on iMessage messages in one-to-one conversations; \
                SMS and RCS have no inline replies, so use messages_send there. \
                iMCP Helper does what a person does in the Messages window: it opens the conversation, \
                picks out the message by its text, chooses Reply, types the text, and presses Return. \
                That needs Accessibility turned on for iMCP Helper in System Settings > Privacy & Security, \
                and it brings Messages to the front. \
                Unless the user has turned on Approve automatically, they must confirm the conversation, the message, and the full text in iMCP. \
                Canceling or leaving the confirmation unanswered for \(Int(OutboundConfirmation.timeout.components.seconds)) seconds sends nothing. \
                If the message box already holds an unsent draft, iMCP stops and leaves it alone. \
                Set dryRun to true to check that the message can be found, without asking the user and without sending anything. \
                The result says verified when iMCP saw the reply in the Messages database, with replyTo set to messageId.
                """,
            inputSchema: .object(
                properties: [
                    "messageId": .string(description: "The @id of the message to reply to, from messages_fetch"),
                    "text": .string(description: "The reply, sent exactly as given"),
                    "dryRun": .boolean(
                        description: "Only check that the message can be found in the Messages window",
                        default: false
                    ),
                ],
                required: ["messageId", "text"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Reply to Message",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { arguments in
            try await self.performAction(.reply, arguments)
        }

        Tool(
            name: "messages_edit",
            description:
                """
                Edit a message you sent, within 15 minutes of sending and up to 5 times. \
                Give messageId, the @id that messages_fetch returns, and text, the new text of the whole message. \
                Works on your iMessage messages in one-to-one conversations. \
                iMCP checks the send time and edit count in the Messages database first and refuses an edit that Messages would not allow. \
                iMCP Helper does what a person does in the Messages window: it opens the conversation, \
                picks out the message by its text, chooses Edit, replaces the text, and presses Return. \
                That needs Accessibility turned on for iMCP Helper in System Settings > Privacy & Security, \
                and it brings Messages to the front. \
                Unless the user has turned on Approve automatically, they must confirm the old and new text in iMCP. \
                Set dryRun to true to check that the message can be found, without asking the user and without changing anything. \
                The result says verified when iMCP saw the edit in the Messages database.
                """,
            inputSchema: .object(
                properties: [
                    "messageId": .string(description: "The @id of your message, from messages_fetch"),
                    "text": .string(description: "The new text for the message"),
                    "dryRun": .boolean(
                        description: "Only check that the message can be found in the Messages window",
                        default: false
                    ),
                ],
                required: ["messageId", "text"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Edit Message",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { arguments in
            try await self.performAction(.edit, arguments)
        }

        Tool(
            name: "messages_unsend",
            description:
                """
                Unsend a message you sent, within 2 minutes of sending. \
                Give messageId, the @id that messages_fetch returns. \
                Works on your iMessage messages in one-to-one conversations. \
                iMCP checks the send time in the Messages database first and refuses once Messages would. \
                Messages replaces an unsent message with a note on the other person's phone, and this can't be undone. \
                iMCP Helper does what a person does in the Messages window: it opens the conversation, \
                picks out the message by its text, and chooses Undo Send. \
                That needs Accessibility turned on for iMCP Helper in System Settings > Privacy & Security, \
                and it brings Messages to the front. \
                Unless the user has turned on Approve automatically, they must confirm the message in iMCP, \
                and the 2 minutes keep running while they decide. \
                Set dryRun to true to check that the message can be found, without asking the user and without changing anything. \
                The result says verified when iMCP saw the message marked unsent in the Messages database.
                """,
            inputSchema: .object(
                properties: [
                    "messageId": .string(description: "The @id of your message, from messages_fetch"),
                    "dryRun": .boolean(
                        description: "Only check that the message can be found in the Messages window",
                        default: false
                    ),
                ],
                required: ["messageId"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Unsend Message",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { arguments in
            try await self.performAction(.unsend, arguments)
        }
    }

    // MARK: - Running an action

    struct ActionArguments: Equatable, Sendable {
        var messageID: String
        var tapback: MessagesTapbackKind?
        var removing = false
        var text: String?
        var dryRun = false

        init(_ kind: MessagesActionKind, _ arguments: [String: Value]) throws {
            guard let id = try MessageService.string("messageId", in: arguments) else {
                throw MessagesArgumentError(message: "messageId is required")
            }
            messageID = id
            dryRun = arguments["dryRun"]?.boolValue ?? false
            removing = arguments["remove"]?.boolValue ?? false
            if kind == .tapback {
                guard let name = try MessageService.string("tapback", in: arguments),
                    let kind = MessagesTapbackKind(rawValue: name.lowercased())
                else {
                    let expected = MessagesTapbackKind.allCases.map(\.rawValue).joined(separator: ", ")
                    throw MessagesArgumentError(message: "tapback must be one of: \(expected)")
                }
                tapback = kind
            }
            if kind == .reply || kind == .edit {
                guard let value = arguments["text"], let string = value.stringValue,
                    !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { throw MessagesArgumentError(message: "text is required and must not be blank") }
                text = string
            }
        }
    }

    /// Reads the message, its conversation, and what the action needs from the database.
    static func actionContext(
        guid: String,
        store: MessagesStore,
        names: MessagesContactNames?
    ) throws -> MessagesActionContext {
        try store.snapshot {
            guard let row = try store.messages(guids: [guid]).first else {
                throw MessagesArgumentError(
                    message: "no message \(guid) in the Messages database. Use an @id from messages_fetch"
                )
            }
            guard let chatGUID = row.chatGUID, let chat = try store.chatRows(guids: [chatGUID]).values.first else {
                throw MessagesArgumentError(message: "message \(guid) isn't in a conversation iMCP can read")
            }
            var filter = MessagesStore.MessageFilter()
            filter.chatGUIDs = [chatGUID]
            let text = MessagesDecoding.displayText(row.body.text)
            if !text.isEmpty { filter.search = text }
            let newest = text.isEmpty ? [] : try store.messages(filter, limit: 200)
            let mine = MessagesDecoding.currentReactions(try store.reactions(to: [guid]))[guid]?
                .first { $0.sender == "me" }
            let target = MessagesActionPlanning.target(for: row, chat: chat)
            let handle = chat.identifier ?? chat.participants.first ?? ""
            var titles = [chat.displayName, handle].compactMap { $0 }
            if let name = names?.name(for: handle) { titles.append(name) }
            return MessagesActionContext(
                row: row,
                chat: chat,
                target: target,
                myTapback: mine.flatMap { MessagesTapbackKind(rawValue: $0.tapback.kind) },
                rankFromNewest: MessagesActionPlanning.rankFromNewest(of: row, among: newest),
                openURL: MessagesActionPlanning.openURL(handle: handle, service: target.service) ?? "",
                expectedTitles: titles
            )
        }
    }

    private func loadActionContext(_ guid: String) throws -> MessagesActionContext {
        let names = MessagesContactNames.isAuthorized ? MessagesContactNames.shared : nil
        return try withStore { store in try Self.actionContext(guid: guid, store: store, names: names) }
    }

    private static func actionRequest(
        _ kind: MessagesActionKind,
        _ context: MessagesActionContext,
        _ arguments: ActionArguments
    ) -> MessagesActionRequest {
        MessagesActionRequest(
            action: kind,
            openURL: context.openURL,
            expectedTitles: context.expectedTitles,
            messageText: context.target.text,
            rankFromNewest: context.rankFromNewest,
            tapback: arguments.tapback,
            text: arguments.text
        )
    }

    private static func check(
        _ kind: MessagesActionKind,
        _ context: MessagesActionContext,
        _ arguments: ActionArguments,
        now: Date
    ) throws {
        guard !context.openURL.isEmpty else {
            throw MessagesArgumentError(message: "iMCP can't tell which conversation message \(context.row.guid) is in")
        }
        try MessagesActionRules.check(
            kind,
            target: context.target,
            newText: arguments.text,
            tapback: arguments.tapback,
            myTapback: context.myTapback,
            removing: arguments.removing,
            now: now
        )
    }

    private static let actionNames: [MessagesActionKind: (title: String, past: String)] = [
        .tapback: ("Send Tapback", "tapback"),
        .reply: ("Send Reply", "reply"),
        .edit: ("Edit Message", "edit"),
        .unsend: ("Unsend Message", "unsend"),
    ]

    static func confirmation(
        _ kind: MessagesActionKind,
        _ context: MessagesActionContext,
        _ arguments: ActionArguments,
        now: Date,
        clientName: String?
    ) -> OutboundConfirmationRequest {
        let names = MessagesContactNames.isAuthorized ? MessagesContactNames.shared : nil
        let handle = context.chat.identifier ?? ""
        let who = names?.name(for: handle).map { "\($0) (\(handle))" } ?? handle
        var details: [OutboundConfirmationRequest.Detail] = [
            .init(label: "To", value: who, maxLength: 4000),
            .init(label: "Conversation", value: context.chat.guid, isIdentifier: true, maxLength: 200),
            .init(label: "Service", value: context.target.service ?? "iMessage"),
            .init(label: "Message", value: "“\(context.target.text)”", maxLength: 300),
        ]
        switch kind {
        case .tapback:
            details.append(
                .init(label: arguments.removing ? "Take away" : "Tapback", value: arguments.tapback?.rawValue ?? "")
            )
        case .edit, .unsend:
            if let sent = context.target.date {
                let length =
                    kind == .edit ? MessagesActionRules.editWindow : MessagesActionRules.unsendWindow
                let left = max(0, Int(length - now.timeIntervalSince(sent)))
                details.append(.init(label: "Time left", value: "\(left / 60) min \(left % 60) s"))
            }
        case .reply, .locate:
            break
        }
        let title = actionNames[kind]?.title ?? "Message Action"
        return OutboundConfirmationRequest(
            action: title,
            clientName: clientName,
            details: details,
            body: arguments.text
        )
    }

    func performAction(_ kind: MessagesActionKind, _ rawArguments: [String: Value]) async throws -> Value {
        try await activate(offeringUpgrade: false)
        let arguments = try ActionArguments(kind, rawArguments)
        let context = try loadActionContext(arguments.messageID)
        try Self.check(kind, context, arguments, now: clock())
        let name = Self.actionNames[kind]?.past ?? kind.rawValue

        if arguments.dryRun {
            let response = try await actionClient.run(
                Self.actionRequest(.locate, context, arguments)
            )
            var result = Self.actionResult(name: name, status: "PotentialActionStatus", context: context)
            result["found"] = .bool(response.ok)
            result["description"] = .string(
                response.ok
                    ? "iMCP found the message in the Messages window. Nothing was changed."
                    : (response.error ?? "iMCP couldn't find the message in the Messages window.")
            )
            result["diagnostics"] = .array(response.diagnostics.map { .string($0) })
            return .object(result)
        }

        return try await confirmer.approve(
            Self.confirmation(kind, context, arguments, now: clock(), clientName: ToolCallContext.clientName)
        ) {
            // The answer can take up to a minute, so read everything again: the window for an edit or an unsend
            // may have closed, and newer messages with the same text change which bubble is meant.
            let fresh = try self.loadActionContext(arguments.messageID)
            try Self.check(kind, fresh, arguments, now: self.clock())
            let baseline = (try? self.withStore { try $0.latestMessageRowID() }) ?? 0
            let response = try await self.actionClient.run(Self.actionRequest(kind, fresh, arguments))
            log.info("Messages \(name) finished: ok=\(response.ok) performed=\(response.performed)")
            guard response.ok else {
                throw MessagesActionFailure(
                    message: response.error ?? "iMCP Helper couldn't finish the \(name).",
                    performed: response.performed,
                    diagnostics: response.diagnostics
                )
            }
            let verified = await self.awaitOutcome(kind, fresh, arguments, baseline: baseline)
            var result = Self.actionResult(
                name: name,
                status: verified ? "CompletedActionStatus" : "ActiveActionStatus",
                context: fresh
            )
            result["verified"] = .bool(verified)
            result["description"] = .string(
                verified
                    ? "The Messages database shows the \(name)."
                    : "iMCP finished the steps in Messages but didn't see the \(name) in the Messages database within \(Int(Self.outcomeTimeout.components.seconds)) seconds. Call messages_fetch with messageId to check."
            )
            return .object(result)
        }
    }

    private static let outcomeTimeout: Duration = .seconds(8)

    private static func actionResult(
        name: String,
        status: String,
        context: MessagesActionContext
    ) -> [String: Value] {
        [
            "@context": "https://schema.org",
            "@type": "Action",
            "name": .string(name),
            "actionStatus": .string(status),
            "object": .object([
                "@id": .string(context.row.guid),
                "isPartOf": ["@id": .string(context.chat.guid)],
            ]),
        ]
    }

    /// Polls the database until it shows the change, or the time is up.
    private func awaitOutcome(
        _ kind: MessagesActionKind,
        _ context: MessagesActionContext,
        _ arguments: ActionArguments,
        baseline: Int64
    ) async -> Bool {
        let deadline = ContinuousClock.now + Self.outcomeTimeout
        while true {
            let done = try? withStore { store -> Bool in
                try store.snapshot {
                    guard let row = try store.messages(guids: [context.row.guid]).first else { return false }
                    let mine = MessagesDecoding.currentReactions(try store.reactions(to: [row.guid]))[row.guid]?
                        .first { $0.sender == "me" }
                    var filter = MessagesStore.MessageFilter()
                    filter.chatGUIDs = [context.chat.guid]
                    filter.isFromMe = true
                    let replies =
                        kind == .reply
                        ? try store.messages(filter, limit: 20).filter {
                            $0.threadOriginatorGUID == row.guid && $0.rowID > baseline
                        } : []
                    return MessagesActionPlanning.isDone(
                        kind,
                        before: context.target,
                        now: row,
                        myTapbackNow: mine.flatMap { MessagesTapbackKind(rawValue: $0.tapback.kind) },
                        tapback: arguments.tapback,
                        removing: arguments.removing,
                        newText: arguments.text,
                        replies: replies
                    )
                }
            }
            if done == true { return true }
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }
}
