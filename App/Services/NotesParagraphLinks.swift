import AppKit
import JSONSchema
import MCP
import OrderedCollections

/// Links to one paragraph of a note that keep working after the note changes.
///
/// Notes opens a paragraph by the identifier on its style. Notes can replace that identifier
/// when it restyles a paragraph, and can leave it on two paragraphs when one is split.
/// iMCP keeps a record of each link with the paragraph's text and its neighbours,
/// finds the paragraph again from that, and gives it a new identifier when it needs one.
/// A link looks like `imcp-notes://link/<UUID>`, and iMCP opens it.
///
/// Finding a paragraph again follows the approach of the paragraph anchors in
/// sweetrb/apple-notes-mcp (MIT). No code from that project is used.
///
/// This half is pure and unit tested. Notes is read and written through
/// `NotesParagraphEditor`, whose live implementation uses `NotesSharedBridge.m`.
enum NotesParagraphLinks {
    static let scheme = "imcp-notes"
    static let host = "link"

    struct Paragraph: Equatable, Sendable {
        /// Counted from 0 over every paragraph of the note, empty ones included.
        var index: Int
        var text: String
        /// The identifier that a link to this paragraph would name.
        var identifier: String?
        /// Every identifier anywhere in the paragraph.
        var identifiers: [String]
    }

    struct Note: Equatable, Sendable {
        /// The note's UUID.
        var identifier: String
        var title: String?
        var paragraphs: [Paragraph]
    }

    /// What iMCP keeps for one link.
    struct Record: Codable, Equatable, Sendable {
        var id: String
        var note: String
        var noteTitle: String?
        /// The paragraph's identifier when last seen.
        var paragraph: String
        /// The paragraph's text and its neighbours' when last seen, with spacing made even.
        var text: String
        var before: String?
        var after: String?
        var label: String?
        var created: Date
        var updated: Date
    }

    enum Search: Equatable {
        case found(Paragraph)
        /// This many paragraphs fit equally well, so none is chosen.
        case ambiguous(Int)
        case missing
    }

    static func failure(_ code: String, _ message: String) -> NotesPrivate.Failure {
        NotesPrivate.Failure(code: code, message: message)
    }

    // MARK: - Links

    static func link(for id: String) -> String { "\(scheme)://\(host)/\(id)" }

    static func isLink(_ url: URL) -> Bool { url.scheme?.lowercased() == scheme }

    /// The record's identifier in a link, or in the identifier on its own. Anything else is refused.
    static func recordID(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UUID(uuidString: trimmed) { return id.uuidString }
        if let parts = URLComponents(string: trimmed), parts.scheme?.lowercased() == scheme,
            parts.host?.lowercased() == host, parts.user == nil, parts.password == nil, parts.port == nil,
            parts.query == nil, parts.fragment == nil, parts.path.hasPrefix("/"),
            let id = UUID(uuidString: String(parts.path.dropFirst()))
        {
            return id.uuidString
        }
        throw failure("invalid_link", "A paragraph link looks like \(scheme)://\(host)/<UUID>.")
    }

    /// The link that Notes itself opens.
    static func noteLink(note: String, paragraph: String) -> String {
        "applenotes://showNote?identifier=\(note)&paragraphID=\(paragraph)"
    }

    // MARK: - Notes' reply

    /// The note in the bridge's `paragraph.list` reply.
    static func note(from reply: [String: Any]) throws -> Note {
        guard let identifier = reply["identifier"] as? String, UUID(uuidString: identifier) != nil,
            let entries = reply["paragraphs"] as? [[String: Any]]
        else { throw failure("bridge_failed", "Notes returned no paragraphs for this note.") }
        let paragraphs = try entries.map { entry -> Paragraph in
            guard let index = entry["index"] as? Int, let text = entry["text"] as? String else {
                throw failure("bridge_failed", "Notes returned a paragraph that iMCP+ can't read.")
            }
            return Paragraph(
                index: index,
                text: text,
                identifier: entry["identifier"] as? String,
                identifiers: entry["identifiers"] as? [String] ?? []
            )
        }
        return Note(identifier: identifier, title: reply["title"] as? String, paragraphs: paragraphs)
    }

    // MARK: - Finding paragraphs

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Whether a link to the paragraph's identifier can open only this paragraph.
    static func hasOwnIdentifier(_ paragraph: Paragraph, in note: Note) -> Bool {
        guard let identifier = paragraph.identifier else { return false }
        return !note.paragraphs.contains { $0.index != paragraph.index && $0.identifiers.contains(identifier) }
    }

    /// The paragraphs that have text.
    static func written(_ note: Note) -> [Paragraph] {
        note.paragraphs.filter { !normalized($0.text).isEmpty }
    }

    /// The paragraph that `text` names: one that reads exactly so, or else one that contains it.
    /// - Parameter choice: Which of several matches, counted from 0.
    static func paragraph(containing text: String, choice: Int?, in note: Note) throws -> Paragraph {
        let wanted = normalized(text)
        guard !wanted.isEmpty else { throw failure("missing_text", "text is required.") }
        let all = written(note)
        let exact = all.filter { normalized($0.text) == wanted }
        let matches = exact.isEmpty ? all.filter { normalized($0.text).contains(wanted) } : exact
        guard !matches.isEmpty else {
            throw failure("paragraph_not_found", "No paragraph of the note contains that text.")
        }
        if let choice {
            guard matches.indices.contains(choice) else {
                throw failure("invalid_index", "\(matches.count) paragraphs match; index is counted from 0.")
            }
            return matches[choice]
        }
        guard matches.count == 1 else {
            throw failure(
                "paragraph_ambiguous",
                "\(matches.count) paragraphs match. Pass more of the text, or index, counted from 0."
            )
        }
        return matches[0]
    }

    /// Finds a record's paragraph in the note as it is now. It never guesses between equals.
    ///
    /// It looks for the paragraph that alone has the recorded identifier, then for the recorded text,
    /// and then for similar text between both recorded neighbours.
    static func find(_ record: Record, in note: Note) -> Search {
        let all = written(note)
        return find(record, in: note, written: all, texts: all.map { normalized($0.text) })
    }

    /// `find` over a note whose written paragraphs and normalized texts the
    /// caller already computed (a create scanning many records against one
    /// note), so normalization is not repeated per record.
    static func find(_ record: Record, in note: Note, written all: [Paragraph], texts: [String]) -> Search {
        func neighbours(_ position: Int) -> Int {
            let before = position > 0 ? texts[position - 1] : nil
            let after = position + 1 < texts.count ? texts[position + 1] : nil
            return (before == record.before ? 1 : 0) + (after == record.after ? 1 : 0)
        }
        /// The one position with the most recorded neighbours, if it has any.
        func closest(_ positions: [Int]) -> Int? {
            let best = positions.map(neighbours).max() ?? 0
            let top = positions.filter { neighbours($0) == best }
            return best > 0 && top.count == 1 ? top[0] : nil
        }

        let holders = all.indices.filter { all[$0].identifier == record.paragraph }
        if holders.count == 1, hasOwnIdentifier(all[holders[0]], in: note) { return .found(all[holders[0]]) }
        let unchangedHolders = holders.filter { texts[$0] == record.text }
        if unchangedHolders.count == 1 { return .found(all[unchangedHolders[0]]) }

        let exact = all.indices.filter { texts[$0] == record.text }
        if exact.count == 1 { return .found(all[exact[0]]) }
        if exact.count > 1 {
            if let position = closest(exact) { return .found(all[position]) }
            return .ambiguous(exact.count)
        }

        let similar = all.indices
            .filter { neighbours($0) == 2 }
            .map { (position: $0, score: similarity(record.text, texts[$0])) }
            .filter { $0.score >= 0.5 }
            .sorted { $0.score > $1.score }
        guard let best = similar.first else { return .missing }
        let ties = similar.filter { best.score - $0.score < 0.1 }
        return ties.count == 1 ? .found(all[best.position]) : .ambiguous(ties.count)
    }

    /// From 0 to 1: the Dice coefficient of the two texts' groups of three characters.
    static func similarity(_ first: String, _ second: String) -> Double {
        if first == second { return 1 }
        func groups(_ text: String) -> [String: Int] {
            let characters = Array(" \(text) ")
            guard characters.count >= 3 else { return [:] }
            return (0 ... characters.count - 3).reduce(into: [:]) { counts, start in
                counts[String(characters[start ..< start + 3]), default: 0] += 1
            }
        }
        let one = groups(first)
        let two = groups(second)
        let total = one.values.reduce(0, +) + two.values.reduce(0, +)
        guard total > 0 else { return 0 }
        let shared = one.reduce(0) { $0 + min($1.value, two[$1.key] ?? 0) }
        return Double(2 * shared) / Double(total)
    }

    /// The record of a paragraph as it is now.
    static func record(
        of paragraph: Paragraph,
        identifier: String,
        in note: Note,
        id: String,
        label: String?,
        created: Date,
        now: Date
    ) -> Record {
        let all = written(note)
        let position = all.firstIndex { $0.index == paragraph.index }
        func text(_ offset: Int) -> String? {
            guard let position, all.indices.contains(position + offset) else { return nil }
            return normalized(all[position + offset].text)
        }
        return Record(
            id: id,
            note: note.identifier,
            noteTitle: note.title,
            paragraph: identifier,
            text: normalized(paragraph.text),
            before: text(-1),
            after: text(1),
            label: label,
            created: created,
            updated: now
        )
    }
}

/// What the link service needs from Notes.
protocol NotesParagraphEditor: Sendable {
    func note(_ id: String) async throws -> NotesParagraphLinks.Note
    /// Gives the paragraph a new identifier, refusing if its text changed.
    func assign(_ identifier: String, to paragraph: NotesParagraphLinks.Paragraph, in note: String) async throws
}

/// Notes itself, through the NotesShared bridge.
struct NotesSharedParagraphEditor: NotesParagraphEditor {
    func note(_ id: String) async throws -> NotesParagraphLinks.Note {
        let request = NotesPrivate.Request(action: "paragraph.list", args: ["id": id])
        return try NotesParagraphLinks.note(from: try await NotesPrivate.perform(request))
    }

    func assign(_ identifier: String, to paragraph: NotesParagraphLinks.Paragraph, in note: String) async throws {
        let request = NotesPrivate.Request(
            action: "paragraph.assign",
            args: ["id": note, "index": paragraph.index, "text": paragraph.text, "identifier": identifier]
        )
        guard NotesPrivate.isVerified(try await NotesPrivate.perform(request)) else {
            throw NotesParagraphLinks.failure(
                "not_verified",
                "Notes didn't confirm the change to the paragraph. Check the note before trying again."
            )
        }
    }
}

/// Makes, finds, repairs, opens, and deletes paragraph links, one operation at a time.
actor NotesParagraphLinkService {
    static let shared = NotesParagraphLinkService(file: defaultFile, editor: NotesSharedParagraphEditor())
    static let maximumRecords = 5000

    static var defaultFile: URL {
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("iMCP/NotesParagraphLinks.json")
    }

    struct Outcome: Equatable, Sendable {
        enum Status: String, Sendable {
            case ready
            case repaired
            case needsRepair = "needs_repair"
            case ambiguous
            case missing
            case deleted
        }

        var record: NotesParagraphLinks.Record
        var status: Status
        /// The link that Notes opens now, when there's one.
        var noteLink: String?
    }

    private let file: URL
    private let editor: any NotesParagraphEditor
    private let opener: @Sendable (URL) async -> Bool
    /// How long Notes gets to take in a repair before the paragraph is opened.
    private let settle: Duration
    private var busy = false
    private var waiting: [ParagraphLinkWaiter] = []

    /// One queued `exclusively` caller. `handedOff` is set (on the actor) by
    /// the holder releasing the turn, before the continuation resumes: a
    /// waiter cancelled while queued is resumed with it still false, which is
    /// how it tells "your turn" from "you were cancelled".
    private final class ParagraphLinkWaiter {
        let id = UUID()
        var continuation: CheckedContinuation<Void, Never>?
        var handedOff = false
    }

    init(
        file: URL,
        editor: any NotesParagraphEditor,
        settle: Duration = .seconds(2),
        opener: @escaping @Sendable (URL) async -> Bool = { url in
            await MainActor.run { NSWorkspace.shared.open(url) }
        }
    ) {
        self.file = file
        self.editor = editor
        self.settle = settle
        self.opener = opener
    }

    /// Every saved link, newest first.
    func records() throws -> [NotesParagraphLinks.Record] {
        try load().sorted { $0.created > $1.created }
    }

    /// Where a link points now, without changing the note or the record.
    func state(of link: String) async throws -> Outcome {
        let record = try self.record(for: link)
        let note = try await editor.note(record.note)
        switch NotesParagraphLinks.find(record, in: note) {
        case .ambiguous: return Outcome(record: record, status: .ambiguous)
        case .missing: return Outcome(record: record, status: .missing)
        case .found(let paragraph):
            guard NotesParagraphLinks.hasOwnIdentifier(paragraph, in: note), let identifier = paragraph.identifier
            else { return Outcome(record: record, status: .needsRepair) }
            return Outcome(
                record: record,
                status: .ready,
                noteLink: NotesParagraphLinks.noteLink(note: record.note, paragraph: identifier)
            )
        }
    }

    /// A link to the paragraph of `note` that `text` names. A paragraph that has one keeps it.
    func create(note id: String, text: String, choice: Int?, label: String?) async throws -> Outcome {
        try await exclusively { () async throws -> Outcome in
            let note = try await self.editor.note(id)
            let paragraph = try NotesParagraphLinks.paragraph(containing: text, choice: choice, in: note)
            // One load, one normalization pass: scanning every record for an
            // existing link to this paragraph used to re-read and re-decode
            // the store twice and re-normalize the note per record.
            let records = try self.load()
            let written = NotesParagraphLinks.written(note)
            let texts = written.map { NotesParagraphLinks.normalized($0.text) }
            let existing = records.first {
                $0.note == note.identifier
                    && NotesParagraphLinks.find($0, in: note, written: written, texts: texts) == .found(paragraph)
            }
            if existing == nil, records.count >= Self.maximumRecords {
                throw NotesParagraphLinks.failure("too_many_links", "Delete a saved paragraph link first.")
            }
            return try await self.settleOn(
                paragraph,
                in: note,
                id: existing?.id ?? UUID().uuidString,
                label: label ?? existing?.label,
                created: existing?.created ?? Date()
            )
        }
    }

    /// Points a link at its paragraph again, giving the paragraph a new identifier if it needs one.
    func repair(_ link: String) async throws -> Outcome {
        try await exclusively { () async throws -> Outcome in
            let record = try self.record(for: link)
            let note = try await self.editor.note(record.note)
            switch NotesParagraphLinks.find(record, in: note) {
            case .ambiguous: return Outcome(record: record, status: .ambiguous)
            case .missing: return Outcome(record: record, status: .missing)
            case .found(let paragraph):
                return try await self.settleOn(
                    paragraph,
                    in: note,
                    id: record.id,
                    label: record.label,
                    created: record.created
                )
            }
        }
    }

    /// Opens the link's paragraph in Notes, repairing the link first if it needs it.
    /// Without `mayRepair` nothing changes, so a link that needs repair isn't opened.
    func open(_ link: String, mayRepair: Bool = true) async throws -> Outcome {
        let outcome = mayRepair ? try await repair(link) : try await state(of: link)
        if outcome.status == .needsRepair {
            throw NotesParagraphLinks.failure("writes_disabled", NotesPrivate.writesDisabledMessage)
        }
        guard let noteLink = outcome.noteLink, let url = URL(string: noteLink) else {
            throw NotesParagraphLinks.failure(
                outcome.status.rawValue,
                outcome.status == .ambiguous
                    ? "More than one paragraph fits this link now, so none was opened."
                    : "The paragraph this link points to is no longer in the note."
            )
        }
        if outcome.status == .repaired { try await Task.sleep(for: settle) }
        guard await opener(url) else {
            throw NotesParagraphLinks.failure("cannot_open", "macOS couldn't open the paragraph in Notes.")
        }
        return outcome
    }

    /// Forgets a link. The note stays as it is.
    func delete(_ link: String) async throws -> Outcome {
        try await exclusively { () async throws -> Outcome in
            let record = try self.record(for: link)
            try self.save(try self.load().filter { $0.id != record.id })
            return Outcome(record: record, status: .deleted)
        }
    }

    // MARK: - Private

    /// Runs one change at a time, since an actor lets others in while one waits for Notes.
    /// A caller cancelled while queued is taken out of the queue and never runs its
    /// body: without the cancellation handler it would be resumed in its turn and
    /// write (assign an identifier, save records) after its caller had gone away.
    private func exclusively<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if busy {
            let waiter = ParagraphLinkWaiter()
            let waiterID = waiter.id
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled {
                        // Already cancelled: never queued; resume so the
                        // handedOff guard below throws CancellationError.
                        continuation.resume()
                    } else {
                        waiter.continuation = continuation
                        waiting.append(waiter)
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
            guard waiter.handedOff else { throw CancellationError() }
            // Our turn, but cancelled in the same moment: hand the turn on
            // (the defer below) and run nothing.
            defer { releaseTurn() }
            try Task.checkCancellation()
            return try await body()
        }
        busy = true
        defer { releaseTurn() }
        return try await body()
    }

    /// The holder is done: the next queued caller takes the turn, or the
    /// service goes idle.
    private func releaseTurn() {
        if waiting.isEmpty {
            busy = false
        } else {
            let next = waiting.removeFirst()
            next.handedOff = true
            next.continuation?.resume()
        }
    }

    /// Removes one cancelled waiter from the queue and resumes it so it can
    /// throw instead of running its body. A no-op once the turn was handed to
    /// it (the hand-off already removed it, and `handedOff` says so).
    private func cancelWaiter(id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        let cancelled = waiting.remove(at: index)
        cancelled.continuation?.resume()
    }

    private func settleOn(
        _ paragraph: NotesParagraphLinks.Paragraph,
        in note: NotesParagraphLinks.Note,
        id: String,
        label: String?,
        created: Date
    ) async throws -> Outcome {
        var note = note
        var paragraph = paragraph
        var status = Outcome.Status.ready
        if !NotesParagraphLinks.hasOwnIdentifier(paragraph, in: note) {
            let identifier = UUID().uuidString
            try await editor.assign(identifier, to: paragraph, in: note.identifier)
            // A change through NotesShared uploads only after a nudge (see NotesUploadNudge).
            NotesUploadNudge.shared.noteWritten(ids: [note.identifier])
            note = try await editor.note(note.identifier)
            guard let written = note.paragraphs.first(where: { $0.index == paragraph.index }),
                written.identifier == identifier, NotesParagraphLinks.hasOwnIdentifier(written, in: note)
            else {
                throw NotesParagraphLinks.failure(
                    "not_verified",
                    "The paragraph didn't keep its new identifier. Check the note before trying again."
                )
            }
            paragraph = written
            status = .repaired
        }
        guard let identifier = paragraph.identifier else {
            throw NotesParagraphLinks.failure("not_verified", "The paragraph has no identifier.")
        }
        let record = NotesParagraphLinks.record(
            of: paragraph,
            identifier: identifier,
            in: note,
            id: id,
            label: label,
            created: created,
            now: Date()
        )
        try save(try load().filter { $0.id != id } + [record])
        return Outcome(
            record: record,
            status: status,
            noteLink: NotesParagraphLinks.noteLink(note: note.identifier, paragraph: identifier)
        )
    }

    private func record(for link: String) throws -> NotesParagraphLinks.Record {
        let id = try NotesParagraphLinks.recordID(link)
        guard let record = try load().first(where: { $0.id == id }) else {
            throw NotesParagraphLinks.failure("link_not_found", "iMCP on this Mac has no such paragraph link.")
        }
        return record
    }

    private func load() throws -> [NotesParagraphLinks.Record] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        if let size = localStoreFileSize(file), size > 16 * 1024 * 1024 {
            throw NotesParagraphLinks.failure(
                "corrupt_store",
                "the paragraph-link store is \(size) bytes, over the 16 MB limit; it was left unchanged"
            )
        }
        // A file that can't be read is left alone, so that saving never replaces it with less.
        return try JSONDecoder().decode([NotesParagraphLinks.Record].self, from: Data(contentsOf: file))
    }

    private func save(_ records: [NotesParagraphLinks.Record]) throws {
        // The records hold the text of the linked paragraphs: private from
        // the first write, not chmodded after a world-readable moment.
        try writeAtomicallyPrivate(JSONEncoder().encode(records), to: file)
    }
}

/// The paragraph link tools of the Notes service.
/// Like the other private Notes tools they need "Private Notes features",
/// and the one that changes things also needs "Allow tools that make changes".
enum NotesParagraphLinkTools {
    private struct Settings: @unchecked Sendable {
        let defaults: UserDefaults
    }

    static var tools: [Tool] {
        all(defaults: .standard, service: .shared)
    }

    static func all(
        defaults: UserDefaults,
        service: NotesParagraphLinkService,
        handler: @escaping @Sendable () -> String? = { NotesParagraphLinkTools.defaultHandler() }
    ) -> [Tool] {
        [
            reader(defaults: defaults, service: service),
            writer(defaults: defaults, service: service),
            status(defaults: defaults, service: service, handler: handler),
        ]
    }

    /// The bundle identifier of the app macOS would open an `imcp-notes://` link with, or nil.
    static func defaultHandler() -> String? {
        guard
            let url = URL(
                string:
                    "\(NotesParagraphLinks.scheme)://\(NotesParagraphLinks.host)/00000000-0000-0000-0000-000000000000"
            ),
            let app = NSWorkspace.shared.urlForApplication(toOpen: url)
        else { return nil }
        return Bundle(url: app)?.bundleIdentifier
    }

    /// Whether iMCP+'s paragraph-link handling is healthy, in the shape the Notes engine's
    /// `url-handler` command reported its Link Service's health: the scheme and its
    /// registered handler, whether Private Notes features (and so the bridge) are on, and
    /// whether the saved records can be read, with the count. Unlike the reader and writer
    /// this tool answers while Private Notes features are off, because saying they are off
    /// is part of the diagnosis. It changes nothing.
    static func status(
        defaults: UserDefaults,
        service: NotesParagraphLinkService,
        handler: @escaping @Sendable () -> String?
    ) -> Tool {
        let settings = Settings(defaults: defaults)
        return Tool(
            name: "notes_paragraph_link_status",
            description:
                "Say whether iMCP+'s paragraph-link handling is healthy: the imcp-notes scheme and the app macOS opens its links with, whether Private Notes features are on, whether the saved link records can be read and how many there are, and why a clicked link would be refused now when it would be. Answers while Private Notes features are off, and changes nothing. This is iMCP+'s own answer to the Notes engine's url-handler command, which reported the health of its separate Link Service app.",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(title: "Paragraph Link Status", readOnlyHint: true, openWorldHint: false)
        ) { _ -> Value in
            var count: Int?
            var recordError: String?
            do {
                count = try await service.records().count
            } catch {
                recordError = error.localizedDescription
            }
            return Self.statusValue(
                handler: handler(),
                privateEnabled: NotesPrivate.isEnabled(defaults: settings.defaults),
                recordsCount: count,
                recordsError: recordError,
                clickRefusal: Self.clickRefusal(defaults: settings.defaults)
            )
        }
    }

    /// The status report from its parts. Pure, so tests can check the shape without a
    /// LaunchServices answer or a records file.
    static func statusValue(
        handler: String?,
        privateEnabled: Bool,
        recordsCount: Int?,
        recordsError: String?,
        clickRefusal: String?
    ) -> Value {
        let readable = recordsCount != nil
        let available = readable && privateEnabled && handler != nil
        var records: [String: Value] = [
            "readable": .bool(readable),
            "count": recordsCount.map { .int($0) } ?? .null,
        ]
        if let recordsError { records["error"] = .string(recordsError) }
        return .object([
            "status": .string(available ? "ok" : "error"),
            "available": .bool(available),
            "scheme": .string(NotesParagraphLinks.scheme),
            "host": .string(NotesParagraphLinks.host),
            "handlerBundleIdentifier": handler.map { .string($0) } ?? .null,
            "registered": .bool(handler != nil),
            "privateFeaturesEnabled": .bool(privateEnabled),
            "records": .object(records),
            "clickRefusal": clickRefusal.map { .string($0) } ?? .null,
        ])
    }

    static func reader(defaults: UserDefaults, service: NotesParagraphLinkService) -> Tool {
        let settings = Settings(defaults: defaults)
        return Tool(
            name: "notes_paragraph_links",
            description:
                "Read the links to single paragraphs that iMCP+ keeps. Without link, lists them. With link, says where it points now: ready (with the noteLink that Notes opens), needs_repair, ambiguous, or missing. It changes nothing. Requires Private Notes features.",
            inputSchema: .object(
                properties: ["link": .string(description: "A paragraph link that iMCP+ made")],
                additionalProperties: false
            ),
            annotations: .init(title: "Read Paragraph Links", readOnlyHint: true, openWorldHint: false)
        ) { arguments -> Value in
            try Self.requirePrivateFeatures(settings.defaults)
            if let link = try Self.text(arguments, "link") {
                return Self.value(try await service.state(of: link))
            }
            let records = try await service.records()
            return Value.object(["links": .array(records.map { .object(Self.fields($0)) })])
        }
    }

    static func writer(defaults: UserDefaults, service: NotesParagraphLinkService) -> Tool {
        let settings = Settings(defaults: defaults)
        return Tool(
            name: "notes_paragraph_link",
            description:
                "Links to one paragraph of a note that keep working after the note is edited. Actions: create (id and text name the paragraph; returns a link that opens it from anywhere on this Mac), open (show the paragraph in Notes), repair (point the link at its paragraph again), and delete (forget the link; the note is untouched). create, open, and repair may give the paragraph a new hidden identifier, never new text. When two paragraphs fit a link equally well, none is chosen. Needs Private Notes features and Allow tools that make changes.",
            inputSchema: .object(
                properties: [
                    "action": .string(
                        description: "What to do",
                        enum: [.string("create"), .string("open"), .string("repair"), .string("delete")]
                    ),
                    "id": .string(description: "The note, for create: its id or UUID"),
                    "text": .string(description: "The paragraph's text, or part of it, for create"),
                    "index": .integer(
                        description: "Which of several matching paragraphs, counted from 0, for create"
                    ),
                    "label": .string(description: "A name to keep with the link, for create"),
                    "link": .string(description: "The paragraph link, for open, repair, and delete"),
                ],
                required: ["action"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Paragraph Link",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments -> Value in
            try Self.requirePrivateFeatures(settings.defaults)
            guard NotesWriteTools.writesEnabled(in: settings.defaults) else {
                throw NotesParagraphLinks.failure("writes_disabled", NotesPrivate.writesDisabledMessage)
            }
            let action = try Self.text(arguments, "action") ?? ""
            func required(_ key: String) throws -> String {
                guard let found = try Self.text(arguments, key) else {
                    throw NotesParagraphLinks.failure("missing_\(key)", "\(key) is required.")
                }
                return found
            }
            switch action {
            case "create":
                var choice: Int?
                if let given = arguments["index"], !given.isNull {
                    guard let number = given.intValue else {
                        throw NotesParagraphLinks.failure("invalid_index", "index must be a whole number.")
                    }
                    choice = number
                }
                return Self.value(
                    try await service.create(
                        note: try required("id"),
                        text: try required("text"),
                        choice: choice,
                        label: try Self.text(arguments, "label")
                    )
                )
            case "open": return Self.value(try await service.open(try required("link")))
            case "repair": return Self.value(try await service.repair(try required("link")))
            case "delete": return Self.value(try await service.delete(try required("link")))
            default:
                throw NotesParagraphLinks.failure(
                    "invalid_action",
                    "action must be create, open, repair, or delete."
                )
            }
        }
    }

    /// Why a link that the person clicked can't be opened now, or `nil` if it can.
    /// A click doesn't need "Allow tools that make changes" unless the link needs repair.
    static func clickRefusal(defaults: UserDefaults) -> String? {
        if defaults.object(forKey: "isEnabled") as? Bool == false { return "iMCP+ is turned off." }
        guard defaults.bool(forKey: "notesEnabled") else { return "Turn on Notes in iMCP+ first." }
        return NotesPrivate.isEnabled(defaults: defaults) ? nil : NotesPrivate.disabledMessage
    }

    private static func requirePrivateFeatures(_ defaults: UserDefaults) throws {
        guard NotesPrivate.isEnabled(defaults: defaults) else {
            throw NotesParagraphLinks.failure("private_disabled", NotesPrivate.disabledMessage)
        }
    }

    private static func text(_ arguments: [String: Value], _ key: String) throws -> String? {
        guard let value = arguments[key], !value.isNull else { return nil }
        guard let text = value.stringValue, !text.isEmpty, text.count <= 20_000 else {
            throw NotesParagraphLinks.failure("invalid_\(key)", "\(key) must be a short, non-empty string.")
        }
        return text
    }

    private static func fields(_ record: NotesParagraphLinks.Record) -> [String: Value] {
        var fields: [String: Value] = [
            "link": .string(NotesParagraphLinks.link(for: record.id)),
            "note": .string(record.note),
            "text": .string(record.text),
        ]
        if let title = record.noteTitle { fields["noteTitle"] = .string(title) }
        if let label = record.label { fields["label"] = .string(label) }
        return fields
    }

    private static func value(_ outcome: NotesParagraphLinkService.Outcome) -> Value {
        var fields = fields(outcome.record)
        fields["status"] = .string(outcome.status.rawValue)
        if let link = outcome.noteLink { fields["noteLink"] = .string(link) }
        return .object(fields)
    }
}
