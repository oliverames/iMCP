import CoreGraphics
import Foundation

// MARK: - XPC types

/// What iMCP Helper does to the Messages window for one call.
enum MessagesActionKind: String, Codable, Sendable, CaseIterable {
    /// Finds the message and reports what the window offers, without changing anything.
    case locate
    case tapback
    case reply
    case edit
    case unsend
}

/// The six tapbacks that every iMessage conversation has.
enum MessagesTapbackKind: String, Codable, Sendable, CaseIterable {
    case love, like, dislike, laugh, emphasize, question

    /// The `associated_message_type` of a reaction row that adds this tapback.
    var associatedType: Int { 2000 + Self.allCases.firstIndex(of: self)! }

    /// Words Messages uses for the tapback's button. A button matches when its label has one of these as a whole word.
    /// "like" is not a match inside "dislike", so the two never collide.
    var labelWords: [String] {
        switch self {
        case .love: ["love", "loved", "heart"]
        case .like: ["like", "liked", "thumbs up", "thumb up"]
        case .dislike: ["dislike", "disliked", "thumbs down", "thumb down"]
        case .laugh: ["laugh", "laughed", "haha", "ha ha", "ha-ha"]
        case .emphasize: ["emphasize", "emphasized", "exclamation", "exclamation marks", "exclamation mark"]
        case .question: ["question", "questioned", "question mark"]
        }
    }
}

/// One request to iMCP Helper: open a conversation in Messages, find one message, and do one thing to it.
struct MessagesActionRequest: Codable, Equatable, Sendable {
    var action: MessagesActionKind
    /// The `imessage:` URL that opens the one-to-one conversation.
    var openURL: String
    /// Names the conversation may carry in the Messages window: contact names, the handle, a group name.
    var expectedTitles: [String]
    /// The text of the target message, as Messages shows it.
    var messageText: String
    /// How many messages with the same text are newer than the target in the conversation (0: the newest).
    var rankFromNewest: Int
    var tapback: MessagesTapbackKind?
    /// The new text, for `reply` and `edit`.
    var text: String?
}

struct MessagesActionResponse: Codable, Equatable, Sendable {
    /// Whether the steps ran. A `true` here is not proof the change landed; iMCP checks the Messages database.
    var ok: Bool
    /// Whether the call got as far as a step that cannot be taken back (a tapback tap, Return on a reply or edit,
    /// Undo Send). A failure with `performed` set may still have changed the conversation.
    var performed: Bool
    var error: String?
    /// What the helper saw, for working out why a step failed on this macOS version.
    var diagnostics: [String]
}

// MARK: - Rules

/// What `messages_tapback`, `messages_reply`, `messages_edit`, and `messages_unsend` may do to a message,
/// decided from what the Messages database records about it.
struct MessagesActionTarget: Equatable, Sendable {
    var guid: String
    /// The text Messages shows, without attachment placeholders.
    var text: String
    var isFromMe: Bool
    var date: Date?
    var isRetracted: Bool
    /// "iMessage", "SMS", or "RCS": the service of the message, else of its conversation.
    var service: String?
    var isGroup: Bool
    /// Neither a reaction nor a group event.
    var isPlainMessage: Bool
    var hasAttachments: Bool
    var hasAppPayload: Bool
    /// How many times the sender has edited it already.
    var editsMade: Int
}

enum MessagesActionError: LocalizedError, Equatable {
    case notAMessage
    case alreadyUnsent
    case groupChat
    case notIMessage(action: String, service: String?)
    case notMine(action: String)
    case windowClosed(action: String, minutes: Int, seconds: Int)
    case unknownSendTime
    case tooManyEdits
    case noText
    case emptyReplacement
    case unchangedText
    case alreadyReacted(MessagesTapbackKind)
    case notReacted(MessagesTapbackKind)
    case hasAppPayload

    var errorDescription: String? {
        switch self {
        case .notAMessage:
            "That @id is a reaction or a group event, not a message. Nothing was changed."
        case .alreadyUnsent:
            "That message was unsent. Nothing was changed."
        case .groupChat:
            "This tool works in one-to-one conversations only. Nothing was changed."
        case .notIMessage(let action, let service):
            "\(action) works only in iMessage, and this message is \(service ?? "not iMessage"). Nothing was changed."
        case .notMine(let action):
            "\(action) works only on messages you sent. Nothing was changed."
        case .windowClosed(let action, let minutes, let seconds):
            "Messages allows \(action) for \(minutes) minutes only\(seconds > 0 ? " and \(seconds) seconds" : ""), "
                + "and that time is up. Nothing was changed."
        case .unknownSendTime:
            "The Messages database has no send time for this message, so iMCP can't tell whether it is still allowed. Nothing was changed."
        case .tooManyEdits:
            "Messages allows \(MessagesActionRules.maxEdits) edits per message, and this one has used them. Nothing was changed."
        case .noText:
            "This message has no text for iMCP to find in the Messages window, so iMCP can't pick it out. Nothing was changed."
        case .emptyReplacement:
            "The text is empty. Nothing was changed."
        case .unchangedText:
            "The new text is the same as the message's text. Nothing was changed."
        case .alreadyReacted(let kind):
            "You already reacted to this message with \(kind.rawValue), and tapping it again would take it away. Set remove to true to take it away. Nothing was changed."
        case .notReacted(let kind):
            "You haven't reacted to this message with \(kind.rawValue), so there is nothing to remove. Nothing was changed."
        case .hasAppPayload:
            "This message is an app message (a poll, a payment, a sticker, and so on), which iMCP can't pick out in the Messages window. Nothing was changed."
        }
    }
}

enum MessagesActionRules {
    /// Messages allows an edit for 15 minutes after sending, and five edits.
    static let editWindow: TimeInterval = 15 * 60
    static let maxEdits = 5
    /// Messages allows Undo Send for 2 minutes after sending.
    static let unsendWindow: TimeInterval = 2 * 60
    /// The steps in the Messages window take a few seconds, so a window that would end during them counts as ended.
    static let safetyMargin: TimeInterval = 5

    /// Throws when the action is not allowed on the message now. Called before the person is asked, and again after,
    /// since the person's answer can take up to a minute and the window can close meanwhile.
    static func check(
        _ kind: MessagesActionKind,
        target: MessagesActionTarget,
        newText: String? = nil,
        tapback: MessagesTapbackKind? = nil,
        myTapback: MessagesTapbackKind? = nil,
        removing: Bool = false,
        now: Date
    ) throws {
        guard kind != .locate else { return }
        guard target.isPlainMessage else { throw MessagesActionError.notAMessage }
        if target.isRetracted { throw MessagesActionError.alreadyUnsent }
        if target.isGroup { throw MessagesActionError.groupChat }
        if target.hasAppPayload { throw MessagesActionError.hasAppPayload }
        if MessagesUIMatching.normalize(target.text).isEmpty { throw MessagesActionError.noText }

        let label: String
        switch kind {
        case .tapback: label = "Tapbacks"
        case .reply: label = "Threaded replies"
        case .edit: label = "Editing"
        case .unsend: label = "Undo Send"
        case .locate: return
        }
        // Tapbacks and inline replies are iMessage features; on SMS and RCS Messages sends a plain text
        // ("Liked ...") that the other person's phone shows as a message, or nothing.
        guard target.service == "iMessage" else {
            throw MessagesActionError.notIMessage(action: label, service: target.service)
        }

        switch kind {
        case .tapback:
            if removing {
                guard let myTapback, myTapback == tapback else {
                    throw MessagesActionError.notReacted(tapback ?? .love)
                }
            } else if let tapback, myTapback == tapback {
                throw MessagesActionError.alreadyReacted(tapback)
            }
        case .reply:
            guard let newText, !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MessagesActionError.emptyReplacement
            }
        case .edit:
            guard target.isFromMe else { throw MessagesActionError.notMine(action: label) }
            guard let newText, !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MessagesActionError.emptyReplacement
            }
            if newText == target.text { throw MessagesActionError.unchangedText }
            if target.editsMade >= maxEdits { throw MessagesActionError.tooManyEdits }
            try checkWindow(target, length: editWindow, label: "editing", now: now)
        case .unsend:
            guard target.isFromMe else { throw MessagesActionError.notMine(action: label) }
            try checkWindow(target, length: unsendWindow, label: "Undo Send", now: now)
        case .locate:
            return
        }
    }

    private static func checkWindow(
        _ target: MessagesActionTarget,
        length: TimeInterval,
        label: String,
        now: Date
    ) throws {
        guard let date = target.date else { throw MessagesActionError.unknownSendTime }
        if now.timeIntervalSince(date) > length - safetyMargin {
            throw MessagesActionError.windowClosed(
                action: label,
                minutes: Int(length) / 60,
                seconds: Int(length) % 60
            )
        }
    }

    /// The number of edits already made, from the versions of the first part that the database holds
    /// (the original text and each edit).
    static func editsMade(versionsOfFirstPart: Int) -> Int { max(0, versionsOfFirstPart - 1) }
}

// MARK: - Matching

/// How iMCP Helper recognizes things in the Messages window. Pure functions, so they can be tested without Messages.
enum MessagesUIMatching {
    /// Lowercased text with runs of white space, non-breaking spaces, and object-replacement marks folded to one space.
    static func normalize(_ text: String) -> String {
        let cleaned = text.unicodeScalars.map { scalar -> Character in
            if scalar == "\u{FFFC}" || scalar == "\u{200B}" || scalar == "\u{00A0}" || scalar == "\u{202F}" {
                return " "
            }
            return Character(scalar)
        }
        return String(cleaned).lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Whether `haystack` is `phrase`, or has it as a separate run: the characters on either side are not letters
    /// or digits. "ok" is in "ok, thanks" and not in "okay" or "book".
    static func contains(_ haystack: String, phrase: String) -> Bool {
        let needle = normalize(phrase)
        guard !needle.isEmpty else { return false }
        let text = normalize(haystack)
        var searchStart = text.startIndex
        while let range = text.range(of: needle, range: searchStart ..< text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            let boundedBefore = before.map { !($0.isLetter || $0.isNumber) } ?? true
            let boundedAfter = after.map { !($0.isLetter || $0.isNumber) } ?? true
            if boundedBefore, boundedAfter { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    /// Whether any text shown at the top of the window names the conversation.
    /// A handle matches by its digits, since the window shows "+1 (555) 123-4567" for "+15551234567".
    static func titleMatches(shown: [String], expected: [String]) -> Bool {
        func digits(_ text: String) -> String { text.filter(\.isNumber) }
        for name in expected {
            let wanted = normalize(name)
            guard !wanted.isEmpty else { continue }
            let wantedDigits = digits(name)
            let isNumber = wantedDigits.count >= 7 && wanted.allSatisfy { $0.isNumber || "+-() .".contains($0) }
            for text in shown {
                if normalize(text).contains(wanted) { return true }
                if isNumber {
                    let shownDigits = digits(text)
                    if shownDigits.count >= 7, shownDigits.hasSuffix(String(wantedDigits.suffix(10))) { return true }
                }
            }
        }
        return false
    }

    /// The name of an accessibility custom action, which AX reports as "Name:Reply\nTarget:0x0\nSelector:(null)".
    static func actionLabel(_ raw: String) -> String {
        guard raw.hasPrefix("Name:") else { return raw }
        let afterName = raw.dropFirst("Name:".count)
        return String(afterName.prefix(while: { $0 != "\n" }))
    }

    /// Whether a menu item or action is `wanted`: the same words, ignoring case, a trailing ellipsis, and AX's
    /// "Name:" wrapping. "Reply…" is "Reply"; "Undo Send" is not "Undo".
    static func labelMatches(_ shown: String, wanted: String) -> Bool {
        func clean(_ text: String) -> String {
            var label = normalize(actionLabel(text))
            while label.hasSuffix("…") || label.hasSuffix(".") { label.removeLast() }
            return label.trimmingCharacters(in: .whitespaces)
        }
        return clean(shown) == clean(wanted)
    }

    /// Whether a button's label is the tapback.
    static func tapbackMatches(_ label: String, kind: MessagesTapbackKind) -> Bool {
        let words = normalize(label)
        guard !words.isEmpty else { return false }
        return kind.labelWords.contains { contains(words, phrase: $0) }
    }

    /// Indexes of the rectangles that stand for separate bubbles, newest (lowest on screen) first.
    /// A bubble and the text inside it overlap, and count once; the larger rectangle stands for both,
    /// since it is the one that carries the actions.
    static func bubbleOrder(_ rects: [CGRect]) -> [Int] {
        let bySize = rects.indices.sorted { rects[$0].width * rects[$0].height > rects[$1].width * rects[$1].height }
        var chosen: [Int] = []
        for index in bySize {
            let rect = rects[index]
            let overlaps = chosen.contains { other in
                let shared = rects[other].intersection(rect)
                guard !shared.isNull else { return false }
                let smaller = min(rect.width * rect.height, rects[other].width * rects[other].height)
                return smaller > 0 ? (shared.width * shared.height) >= 0.5 * smaller : false
            }
            if !overlaps { chosen.append(index) }
        }
        return chosen.sorted { rects[$0].midY > rects[$1].midY }
    }
}

// MARK: - The Messages window

/// One element of Messages' accessibility tree. iMCP Helper wraps the real elements; tests use a made-up tree.
protocol MessagesUINode: AnyObject {
    /// The AX role, such as "AXButton"; empty when it has none.
    var role: String { get }
    /// The non-empty text the element carries: description, title, value, help, label.
    var texts: [String] { get }
    var title: String { get }
    var isEnabled: Bool { get }
    /// The element's rectangle in screen coordinates, when it has a position and size.
    var frame: CGRect? { get }
    var children: [any MessagesUINode] { get }
    var parent: (any MessagesUINode)? { get }
    var actionNames: [String] { get }
    func perform(_ action: String) -> Bool
    var stringValue: String? { get }
    func setStringValue(_ value: String) -> Bool
}

enum MessagesUIKey: Sendable {
    case returnKey
    case escape
}

protocol MessagesUIEnvironment: Sendable {
    /// Opens the conversation in Messages, launching it if needed.
    func openConversation(_ url: String) throws
    /// Messages' application element. Throws when this process may not use Accessibility.
    func application() throws -> any MessagesUINode
    func focusedElement() -> (any MessagesUINode)?
    func press(_ key: MessagesUIKey) -> Bool
    func pause(_ seconds: Double) async
}

struct MessagesUIError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Drives the Messages window for one `MessagesActionRequest`.
///
/// It never types into a field that it hasn't checked: an edit goes only into a field that holds the old text,
/// and a reply only into an empty one.
struct MessagesActionRunner {
    let ui: any MessagesUIEnvironment
    var maxNodes = 5000
    var maxDepth = 18

    private final class Trace {
        var lines: [String] = []
        var performed = false
        func note(_ line: String) { if lines.count < 60 { lines.append(line) } }
    }

    private struct Scan {
        let window: any MessagesUINode
        let nodes: [any MessagesUINode]
    }

    func run(_ request: MessagesActionRequest) async -> MessagesActionResponse {
        let trace = Trace()
        do {
            try await perform(request, trace: trace)
            return MessagesActionResponse(ok: true, performed: trace.performed, error: nil, diagnostics: trace.lines)
        } catch {
            let message = (error as? MessagesUIError)?.message ?? error.localizedDescription
            return MessagesActionResponse(
                ok: false,
                performed: trace.performed,
                error: message,
                diagnostics: trace.lines
            )
        }
    }

    // MARK: Steps

    private func perform(_ request: MessagesActionRequest, trace: Trace) async throws {
        try ui.openConversation(request.openURL)
        await ui.pause(1.0)

        let (scan, bubble) = try await findBubble(request, trace: trace)
        let chain = ancestry(of: bubble, limit: 5)
        for (depth, node) in chain.enumerated() {
            trace.note(
                "bubble level \(depth): \(node.role) actions=\(node.actionNames.map(MessagesUIMatching.actionLabel))"
            )
        }
        guard request.action != .locate else { return }

        switch request.action {
        case .locate:
            return
        case .tapback:
            guard let kind = request.tapback else { throw MessagesUIError("No tapback was given.") }
            try await invoke("Tapback", on: chain, in: scan, trace: trace)
            try await pressTapback(kind, in: scan.window, trace: trace)
        case .reply:
            guard let text = request.text else { throw MessagesUIError("No reply text was given.") }
            try await invoke("Reply", on: chain, in: scan, trace: trace)
            try await type(text, replacing: nil, trace: trace)
        case .edit:
            guard let text = request.text else { throw MessagesUIError("No new text was given.") }
            try await invoke("Edit", on: chain, in: scan, trace: trace)
            try await type(text, replacing: request.messageText, trace: trace)
        case .unsend:
            try await invoke("Undo Send", on: chain, in: scan, trace: trace)
            trace.performed = true
        }
    }

    /// Finds the conversation window and the one bubble for the request, waiting while Messages loads.
    private func findBubble(
        _ request: MessagesActionRequest,
        trace: Trace
    ) async throws -> (Scan, any MessagesUINode) {
        var lastProblem = "Messages showed no window."
        for attempt in 0 ..< 8 {
            if attempt > 0 { await ui.pause(0.6) }
            let app = try ui.application()
            guard let window = app.children.first(where: { $0.role == "AXWindow" && $0.frame != nil }),
                let windowFrame = window.frame
            else {
                lastProblem = "Messages showed no window."
                continue
            }
            let nodes = collect(from: window)
            trace.note("scan \(attempt): \(nodes.count) elements")

            // The top of the window names the conversation.
            let band = nodes.compactMap { node -> [String]? in
                guard let frame = node.frame, frame.maxY <= windowFrame.minY + 140 else { return nil }
                return node.texts
            }.flatMap { $0 }
            let shown = [window.title] + band
            guard MessagesUIMatching.titleMatches(shown: shown, expected: request.expectedTitles) else {
                lastProblem =
                    "Messages is showing a different conversation than the one asked for (it shows: "
                    + shown.filter { !$0.isEmpty }.prefix(4).joined(separator: " | ") + ")."
                continue
            }

            let region = transcriptRegion(nodes: nodes, window: windowFrame)
            let candidates = nodes.filter { node in
                guard let frame = node.frame, region.contains(CGPoint(x: frame.midX, y: frame.midY)),
                    frame.height <= windowFrame.height * 0.6, frame.width <= windowFrame.width
                else { return false }
                return node.texts.contains { MessagesUIMatching.contains($0, phrase: request.messageText) }
            }
            guard !candidates.isEmpty else {
                lastProblem = "The message isn't in the part of the conversation that Messages has loaded."
                continue
            }
            let order = MessagesUIMatching.bubbleOrder(candidates.map { $0.frame ?? .zero })
            trace.note("\(order.count) bubble(s) show the message's text")
            guard request.rankFromNewest < order.count else {
                throw MessagesUIError(
                    "iMCP expected at least \(request.rankFromNewest + 1) bubbles with this text but Messages shows "
                        + "\(order.count), so it can't tell which one is meant. Nothing was changed."
                )
            }
            return (Scan(window: window, nodes: nodes), candidates[order[request.rankFromNewest]])
        }
        throw MessagesUIError(lastProblem + " Nothing was changed.")
    }

    /// The part of the window that holds the transcript: right of the conversation list, above the compose box.
    private func transcriptRegion(nodes: [any MessagesUINode], window: CGRect) -> CGRect {
        let fields = nodes.filter {
            ($0.role == "AXTextArea" || $0.role == "AXTextField") && $0.frame != nil
        }
        if let compose = fields.max(by: { ($0.frame?.midY ?? 0) < ($1.frame?.midY ?? 0) })?.frame,
            compose.midY > window.midY
        {
            return CGRect(
                x: compose.minX - 4,
                y: window.minY,
                width: window.maxX - compose.minX + 4,
                height: compose.minY - window.minY + 2
            )
        }
        let left = window.minX + window.width * 0.3
        return CGRect(x: left, y: window.minY, width: window.maxX - left, height: window.height)
    }

    private func collect(from root: any MessagesUINode) -> [any MessagesUINode] {
        var result: [any MessagesUINode] = []
        var queue: [(any MessagesUINode, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, result.count < maxNodes {
            let (node, depth) = queue[index]
            index += 1
            result.append(node)
            guard depth < maxDepth else { continue }
            for child in node.children { queue.append((child, depth + 1)) }
        }
        return result
    }

    private func ancestry(of node: any MessagesUINode, limit: Int) -> [any MessagesUINode] {
        var chain: [any MessagesUINode] = [node]
        var current = node
        while chain.count < limit, let parent = current.parent, parent.role != "AXWindow" {
            chain.append(parent)
            current = parent
        }
        return chain
    }

    /// Runs the entry named `label`, as an accessibility action on the bubble (or an element around it) when it has
    /// one, else from the bubble's context menu.
    private func invoke(
        _ label: String,
        on chain: [any MessagesUINode],
        in scan: Scan,
        trace: Trace
    ) async throws {
        for node in chain {
            if let raw = node.actionNames.first(where: { MessagesUIMatching.labelMatches($0, wanted: label) }) {
                if node.perform(raw) {
                    trace.note("ran action \(MessagesUIMatching.actionLabel(raw))")
                    await ui.pause(0.5)
                    return
                }
            }
        }
        var menusSeen: [String] = []
        for node in chain where node.actionNames.contains("AXShowMenu") {
            guard node.perform("AXShowMenu") else { continue }
            for _ in 0 ..< 6 {
                await ui.pause(0.2)
                let items = menuItems(near: node, scan: scan)
                menusSeen = items.map { $0.title }
                if let item = items.first(where: { MessagesUIMatching.labelMatches($0.title, wanted: label) }) {
                    guard item.isEnabled else {
                        _ = ui.press(.escape)
                        throw MessagesUIError(
                            "Messages shows \"\(label)\" greyed out for this message, so it isn't allowed now. Nothing was changed."
                        )
                    }
                    if item.perform("AXPress") {
                        trace.note("chose menu item \(item.title)")
                        await ui.pause(0.5)
                        return
                    }
                }
            }
            _ = ui.press(.escape)
        }
        throw MessagesUIError(
            "Messages offers no \"\(label)\" for this message"
                + (menusSeen.isEmpty ? "" : " (its menu has: \(menusSeen.joined(separator: ", ")))")
                + ". Nothing was changed."
        )
    }

    private func menuItems(near node: any MessagesUINode, scan: Scan) -> [any MessagesUINode] {
        var menus = node.children.filter { $0.role == "AXMenu" }
        if menus.isEmpty, let app = node.application {
            menus = app.children.filter { $0.role == "AXMenu" }
            if menus.isEmpty {
                menus = scan.window.children.filter { $0.role == "AXMenu" }
            }
        }
        var items: [any MessagesUINode] = []
        for menu in menus { items += collect(from: menu).filter { $0.role == "AXMenuItem" } }
        return items
    }

    private func pressTapback(_ kind: MessagesTapbackKind, in window: any MessagesUINode, trace: Trace) async throws {
        let roles: Set<String> = ["AXButton", "AXRadioButton", "AXCheckBox", "AXMenuItem", "AXGroup", "AXImage"]
        var labels: [String] = []
        for _ in 0 ..< 8 {
            await ui.pause(0.25)
            var roots: [any MessagesUINode] = [window]
            if let app = window.application {
                roots += app.children.filter { $0.role == "AXMenu" || $0.role == "AXPopover" }
            }
            let nodes = roots.flatMap { collect(from: $0) }
            labels = nodes.filter { roles.contains($0.role) }.flatMap(\.texts).filter { $0.count < 40 }
            if let button = nodes.first(where: { node in
                roles.contains(node.role) && node.actionNames.contains("AXPress")
                    && node.texts.contains { MessagesUIMatching.tapbackMatches($0, kind: kind) }
            }) {
                trace.performed = true
                guard button.perform("AXPress") else {
                    throw MessagesUIError("Messages didn't accept the tap on the \(kind.rawValue) button.")
                }
                trace.note("pressed the \(kind.rawValue) tapback")
                await ui.pause(0.4)
                return
            }
        }
        _ = ui.press(.escape)
        throw MessagesUIError(
            "The tapback choices didn't show a \(kind.rawValue) button that iMCP could press (labels seen: "
                + Array(Set(labels)).sorted().prefix(12).joined(separator: ", ") + "). Nothing was changed."
        )
    }

    /// Types into the field that Messages focused after Reply or Edit, then presses Return.
    /// `replacing` is the text the field must hold first (an edit), or nil for an empty field (a reply).
    private func type(_ text: String, replacing old: String?, trace: Trace) async throws {
        var field: (any MessagesUINode)?
        var seen = "nothing"
        for _ in 0 ..< 8 {
            await ui.pause(0.25)
            guard let focused = ui.focusedElement(), focused.role == "AXTextArea" || focused.role == "AXTextField"
            else { continue }
            let value = focused.stringValue ?? ""
            seen = "a text field holding \"\(value.prefix(40))\""
            if let old {
                if MessagesUIMatching.normalize(value) == MessagesUIMatching.normalize(old) { field = focused }
            } else if MessagesUIMatching.normalize(value).isEmpty {
                field = focused
            } else {
                _ = ui.press(.escape)
                throw MessagesUIError(
                    "The message box already holds an unsent draft, so iMCP left it alone. Nothing was changed."
                )
            }
            if field != nil { break }
        }
        guard let field else {
            _ = ui.press(.escape)
            throw MessagesUIError(
                "Messages didn't focus the \(old == nil ? "reply" : "edit") box (focus was on \(seen)). Nothing was changed."
            )
        }
        guard field.setStringValue(text),
            MessagesUIMatching.normalize(field.stringValue ?? "") == MessagesUIMatching.normalize(text)
        else {
            _ = ui.press(.escape)
            throw MessagesUIError("Messages didn't take the text, so iMCP didn't send it. Nothing was changed.")
        }
        await ui.pause(0.3)
        trace.performed = true
        guard ui.press(.returnKey) else {
            throw MessagesUIError("iMCP couldn't press Return in Messages, and the text may be waiting in its box.")
        }
        trace.note("pressed Return")
        await ui.pause(0.6)
    }
}

extension MessagesUINode {
    /// The application element at the top of the tree.
    var application: (any MessagesUINode)? {
        var current: any MessagesUINode = self
        while let parent = current.parent { current = parent }
        return current.role == "AXApplication" ? current : nil
    }
}
