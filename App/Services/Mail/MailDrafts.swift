import CryptoKit
import Envelope
import Foundation
import JSONSchema

/// One inline attachment exactly as a caller sent it.
struct MailAttachmentSpec: Equatable {
    let name: String
    let data: Data

    /// Parses one `{name, content_base64}` item (the remote contract's shape;
    /// `contentBase64` is accepted as a spelling). A `path` item is refused:
    /// a sandboxed caller cannot hand Mail a file by a path it may not read,
    /// and a remote caller must not name files on this Mac.
    static func parse(_ value: Value, index: Int) throws -> MailAttachmentSpec {
        guard let object = value.objectValue else {
            throw MailError.invalidArgument("attachments[\(index)] must be an object with name and content_base64")
        }
        if object["path"] != nil {
            throw MailError.invalidArgument(
                "attachments[\(index)] names a path. Attach inline instead: {\"name\": \"file.pdf\", \"content_base64\": \"...\"}. Nothing was changed."
            )
        }
        guard let name = object["name"]?.stringValue, !name.isEmpty else {
            throw MailError.invalidArgument("attachments[\(index)] needs a name for its bytes")
        }
        guard let encoded = (object["content_base64"] ?? object["contentBase64"])?.stringValue else {
            throw MailError.invalidArgument("attachments[\(index)] needs content_base64 with its bytes")
        }
        // Each encoded character carries 6 bits: refuse by length before
        // decoding, at the per-file cap `MailDraftBuilder.decode` enforces.
        guard encoded.count <= MailDraftBuilder.maximumFileBytes / 3 * 4 + 4 else {
            throw MailError.invalidArgument(
                "attachments[\(index)] (\(name)) is too large to attach; a draft file can be at most \(MailDraftBuilder.maximumFileBytes) bytes"
            )
        }
        guard let data = Data(base64Encoded: encoded, options: []) else {
            throw MailError.invalidArgument("attachments[\(index)].content_base64 is not base64")
        }
        guard !data.isEmpty else {
            throw MailError.invalidArgument("attachments[\(index)] is empty")
        }
        return MailAttachmentSpec(name: name, data: data)
    }
}

/// One attachment after decoding: safe name, size, and digest, with its bytes.
struct MailDecodedAttachment: Equatable {
    let name: String
    let data: Data
    let sha256: String
    /// Original un-sanitized attachment name when carried from a source message, for carry reporting.
    var sourceName: String? = nil

    var bytes: Int { data.count }

    var reportValue: Value {
        ["name": .string(name), "bytes": .int(bytes), "sha256": .string(sha256)]
    }
}

/// The fields a draft tool accepts, before templates and validation.
struct MailDraftFields {
    var to: [String] = []
    var cc: [String] = []
    var bcc: [String] = []
    var subject: String? = nil
    var body: String? = nil
    var account: String? = nil
    var template: MailTemplate? = nil
    var templateName: String? = nil
    var variables: [String: String] = [:]
    var requestID: String? = nil
}

/// A draft after template application and validation, ready to stage and save.
struct MailBuiltDraft: Equatable {
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let subject: String
    let body: String
    let accountToken: String?
    let templateInfoName: String?
    let templateVariables: [String]
}

/// Draft building and attachment decoding.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed): the address checks
/// and limits (`_addresses`, engine/drafts.py), the attachment name cleaning
/// and size limits (`_safe_name`, `MAX_ATTACHMENTS`, `MAX_FILE_BYTES`,
/// `MAX_TOTAL_BYTES`), and the template merge (engine/templates.py
/// `apply_template`).
enum MailDraftBuilder {
    static let maximumAttachments = 20
    static let maximumFileBytes = 15 * 1024 * 1024
    static let maximumTotalBytes = 18 * 1024 * 1024
    static let maximumSubjectCharacters = 2048
    static let maximumBodyCharacters = 100_000

    /// Refuses control characters Mail would mangle or reject mid-draft: C0
    /// controls and DEL, except tab (and newlines in a body). They travel as
    /// AppleEvent text, so this is about a draft that reads back `partial`
    /// for a subject nobody can fix, not about injection.
    static func refuseControlCharacters(_ text: String, field: String, allowNewlines: Bool) throws {
        for scalar in text.unicodeScalars {
            let value = scalar.value
            guard value < 0x20 || value == 0x7F else { continue }
            let allowed = value == 0x09 || (allowNewlines && (value == 0x0A || value == 0x0D))
            guard !allowed else { continue }
            throw MailError.invalidArgument(
                "\(field) contains a control character (U+\(String(value, radix: 16, uppercase: true))); remove it and try again"
            )
        }
    }

    static func build(_ input: MailDraftFields) throws -> MailBuiltDraft {
        var to = input.to
        var cc = input.cc
        var bcc = input.bcc
        var subject = input.subject
        var body = input.body
        var account = input.account
        var templateName: String?
        var templateVariables: [String] = []

        if let template = input.template {
            if subject == nil || subject?.isEmpty == true {
                subject = template.subject
            }
            if body == nil || body?.isEmpty == true {
                body = template.body
            }
            if account == nil || account?.isEmpty == true {
                account = template.account.isEmpty ? nil : template.account
            }
            if to.isEmpty {
                to = template.to
            }
            if cc.isEmpty {
                cc = template.cc
            }
            if bcc.isEmpty {
                bcc = template.bcc
            }
            let merged = MailTemplate(
                subject: subject ?? "",
                body: body ?? "",
                to: to,
                cc: cc,
                bcc: bcc,
                account: account ?? "",
                updatedAt: template.updatedAt
            )
            let rendered = MailTemplates.render(merged, variables: input.variables)
            guard rendered.missing.isEmpty else {
                throw MailError.invalidArgument(
                    "The template \(input.templateName ?? "unnamed") needs a value for \(rendered.missing.joined(separator: ", ")). Pass them in variables. Nothing was changed."
                )
            }
            subject = rendered.fields.subject
            body = rendered.fields.body
            to = rendered.fields.to
            cc = rendered.fields.cc
            bcc = rendered.fields.bcc
            account = rendered.fields.account
            templateName = input.templateName
            templateVariables = input.variables.keys.sorted()
        } else if !input.variables.isEmpty {
            throw MailError.invalidArgument("variables fills a template; name one with template")
        }

        let subjectText = subject ?? ""
        let bodyText = body ?? ""
        guard subjectText.count <= maximumSubjectCharacters else {
            throw MailError.invalidArgument("subject is longer than \(maximumSubjectCharacters) characters")
        }
        guard bodyText.count <= maximumBodyCharacters else {
            throw MailError.invalidArgument("body is longer than \(maximumBodyCharacters) characters")
        }
        try refuseControlCharacters(subjectText, field: "subject", allowNewlines: false)
        try refuseControlCharacters(bodyText, field: "body", allowNewlines: true)
        return MailBuiltDraft(
            to: try MailAddressing.validated(to, field: "to"),
            cc: try MailAddressing.validated(cc, field: "cc"),
            bcc: try MailAddressing.validated(bcc, field: "bcc"),
            subject: subjectText,
            body: bodyText,
            accountToken: (account?.isEmpty ?? true) ? nil : account,
            templateInfoName: templateName,
            templateVariables: templateVariables
        )
    }

    /// The engine's `_safe_name`: printable characters except `/\:` kept,
    /// trimmed, leading dots removed, at most 200 characters.
    static func safeName(_ name: String) -> String {
        var cleaned = ""
        for character in name where character.isPrintedForAttachment && !"/\\:".contains(character) {
            cleaned.append(character)
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        guard !cleaned.isEmpty else { return "attachment" }
        return String(cleaned.prefix(200))
    }

    /// Decodes and checks inline attachments: count, per-file and total size,
    /// safe unique names, and a SHA-256 per file for reports and dedupe.
    static func decode(_ specs: [MailAttachmentSpec]) throws -> [MailDecodedAttachment] {
        guard specs.count <= maximumAttachments else {
            throw MailError.invalidArgument("A draft takes at most \(maximumAttachments) attachments")
        }
        var total = 0
        var used: Set<String> = []
        return try specs.map { spec in
            guard spec.data.count <= maximumFileBytes else {
                throw MailError.invalidArgument(
                    "\(spec.name) is \(spec.data.count) bytes; a draft attachment can be at most \(maximumFileBytes)."
                )
            }
            total += spec.data.count
            let safe = safeName(spec.name)
            var candidate = safe
            var suffix = 2
            while used.contains(candidate.lowercased()) {
                let stem = (safe as NSString).deletingPathExtension
                let ext = (safe as NSString).pathExtension
                candidate = ext.isEmpty || stem.isEmpty ? "\(safe)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
                suffix += 1
            }
            used.insert(candidate.lowercased())
            return MailDecodedAttachment(name: candidate, data: spec.data, sha256: MailDigest.sha256Hex(spec.data))
        }
        .onTotalExceeding(total, limit: maximumTotalBytes)
    }
}

extension Character {
    /// Printable for a file name: not a control character.
    fileprivate var isPrintedForAttachment: Bool {
        !unicodeScalars.allSatisfy { CharacterSet.controlCharacters.contains($0) }
    }
}

extension Array where Element == MailDecodedAttachment {
    fileprivate func onTotalExceeding(_ total: Int, limit: Int) throws -> [MailDecodedAttachment] {
        guard total <= limit else {
            throw MailError.invalidArgument(
                "The attachments come to \(total) bytes; a draft can carry at most \(limit)."
            )
        }
        return self
    }
}

/// SHA-256 hex, for attachment digests and request fingerprints.
enum MailDigest {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ text: String) -> String {
        sha256Hex(Data(text.utf8))
    }
}

/// One draft template, as stored: reusable subject, body, and recipients with
/// `{{placeholders}}` in any field.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed): the name rule, the
/// field set, the placeholder syntax, and the body cap (engine/templates.py).
struct MailTemplate: Equatable, Codable {
    var subject: String
    var body: String
    var to: [String]
    var cc: [String]
    var bcc: [String]
    var account: String
    var updatedAt: String?

    var fields: MailTemplateFields {
        MailTemplateFields(
            subject: subject.isEmpty ? nil : subject,
            body: body.isEmpty ? nil : body,
            to: to,
            cc: cc,
            bcc: bcc,
            account: account.isEmpty ? nil : account
        )
    }

    func value(name: String) -> Value {
        [
            "name": .string(name),
            "subject": .string(subject),
            "body": .string(body),
            "to": .array(to.map(Value.string)),
            "cc": .array(cc.map(Value.string)),
            "bcc": .array(bcc.map(Value.string)),
            "account": .string(account),
            "placeholders": .array(MailTemplates.placeholders(in: self).map(Value.string)),
            "updatedAt": updatedAt.map(Value.string) ?? .null,
        ]
    }
}

/// Template fields as a caller gives them (save) or as rendering returns them.
struct MailTemplateFields: Equatable {
    var subject: String? = nil
    var body: String? = nil
    var to: [String] = []
    var cc: [String] = []
    var bcc: [String] = []
    var account: String? = nil

    var value: Value {
        [
            "subject": .string(subject ?? ""),
            "body": .string(body ?? ""),
            "to": .array(to.map(Value.string)),
            "cc": .array(cc.map(Value.string)),
            "bcc": .array(bcc.map(Value.string)),
            "account": .string(account ?? ""),
        ]
    }
}

/// Pure template logic: names, placeholders, rendering. Ported from MailCTL
/// by Federico Viticci (MIT licensed) (engine/templates.py).
enum MailTemplates {
    static let maximumBodyCharacters = 100_000

    static func isValidName(_ name: String) -> Bool {
        guard (1 ... 64).contains(name.count) else { return false }
        func isAlnum(_ character: Character) -> Bool {
            guard let value = character.asciiValue else { return false }
            return (48 ... 57).contains(value) || (65 ... 90).contains(value) || (97 ... 122).contains(value)
        }
        guard let first = name.first, isAlnum(first) else { return false }
        return name.dropFirst().allSatisfy { isAlnum($0) || " .-_".contains($0) }
    }

    private static let placeholderRegex = try? NSRegularExpression(
        pattern: "\\{\\{\\s*([A-Za-z_][A-Za-z0-9_]*)\\s*\\}\\}"
    )

    static func placeholders(in template: MailTemplate) -> [String] {
        var found: [String] = []
        let texts =
            [template.subject, template.body, template.account]
            + template.to + template.cc + template.bcc
        for text in texts {
            for name in placeholderNames(in: text) where !found.contains(name) {
                found.append(name)
            }
        }
        return found
    }

    static func placeholderNames(in text: String) -> [String] {
        guard let placeholderRegex else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return placeholderRegex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else {
                return nil
            }
            return String(text[range])
        }
    }

    /// Fills every placeholder. Returns the filled fields, the missing names
    /// (in order), and the unused variable names (sorted).
    static func render(
        _ template: MailTemplate,
        variables: [String: String]
    ) -> (fields: MailTemplateFields, missing: [String], unused: [String]) {
        var missing: [String] = []
        var used: Set<String> = []

        func fill(_ text: String) -> String {
            guard let placeholderRegex else { return text }
            var result = ""
            var cursor = text.startIndex
            let fullRange = NSRange(text.startIndex..., in: text)
            for match in placeholderRegex.matches(in: text, range: fullRange) {
                guard let matched = Range(match.range, in: text),
                    let nameRange = Range(match.range(at: 1), in: text)
                else { continue }
                result += text[cursor ..< matched.lowerBound]
                let name = String(text[nameRange])
                if let value = variables[name] {
                    used.insert(name)
                    result += value
                } else {
                    if !missing.contains(name) {
                        missing.append(name)
                    }
                    result += text[matched]
                }
                cursor = matched.upperBound
            }
            result += text[cursor...]
            return result
        }

        let fields = MailTemplateFields(
            subject: fill(template.subject),
            body: fill(template.body),
            to: template.to.map(fill),
            cc: template.cc.map(fill),
            bcc: template.bcc.map(fill),
            account: fill(template.account)
        )
        return (fields, missing, variables.keys.filter { !used.contains($0) }.sorted())
    }
}

/// iMCP's own template store: one JSON file per template under Application
/// Support, 0700 folder and 0600 files, written atomically. Not shared with
/// the engine's templates (a different app's container); see the tool notes.
final class MailTemplateStore: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()

    init(directory: URL = MailWritePaths.templatesDirectory) {
        self.directory = directory
    }

    private func fileURL(for name: String) -> URL {
        directory.appendingPathComponent("\(name).json")
    }

    private func requireValidName(_ name: String) throws {
        guard MailTemplates.isValidName(name) else {
            throw MailError.invalidArgument(
                "\(name) is not a template name. Use up to 64 letters, digits, spaces, and . _ -, starting with a letter or digit."
            )
        }
    }

    func load(_ name: String) throws -> MailTemplate {
        try requireValidName(name)
        let url = fileURL(for: name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MailWriteError.templateNotFound("There is no template called \(name).")
        }
        guard let data = try? Data(contentsOf: url),
            let template = try? JSONDecoder().decode(MailTemplate.self, from: data)
        else {
            throw MailWriteError.templateUnreadable("The template \(name) cannot be read.")
        }
        return template
    }

    /// Every readable template's summary, by name. Unreadable files are skipped,
    /// as the engine's list skips them.
    func list() -> [Value] {
        lock.lock()
        defer { lock.unlock() }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        return names.sorted()
            .filter { $0.hasSuffix(".json") }
            .compactMap { filename -> Value? in
                let name = String(filename.dropLast(5))
                guard MailTemplates.isValidName(name),
                    let data = try? Data(contentsOf: directory.appendingPathComponent(filename)),
                    let template = try? JSONDecoder().decode(MailTemplate.self, from: data)
                else { return nil }
                return [
                    "name": .string(name),
                    "subject": .string(template.subject),
                    "to": .array(template.to.map(Value.string)),
                    "account": .string(template.account),
                    "placeholders": .array(MailTemplates.placeholders(in: template).map(Value.string)),
                    "updatedAt": template.updatedAt.map(Value.string) ?? .null,
                ]
            }
    }

    /// Saves a template. A name that already exists refuses unless `replace`.
    @discardableResult
    func save(name: String, fields: MailTemplateFields, replace: Bool) throws -> MailTemplate {
        try requireValidName(name)
        let body = fields.body ?? ""
        guard body.count <= MailTemplates.maximumBodyCharacters else {
            throw MailError.invalidArgument(
                "A template body can be at most \(MailTemplates.maximumBodyCharacters) characters."
            )
        }
        let template = MailTemplate(
            subject: fields.subject ?? "",
            body: body,
            to: fields.to,
            cc: fields.cc,
            bcc: fields.bcc,
            account: fields.account ?? "",
            updatedAt: ISO8601DateFormatter().string(from: Date())
        )
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL(for: name)
        if FileManager.default.fileExists(atPath: url.path), !replace {
            throw MailWriteError.templateExists(
                "There is already a template called \(name). Pass replace true to overwrite it."
            )
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(template)
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return template
    }

    /// Deletes a template's file. A name with no file refuses as not found,
    /// as the engine's `template delete` refuses it (its `delete` returns
    /// false for a missing file and the command reports `template_not_found`).
    func delete(_ name: String) throws {
        try requireValidName(name)
        let url = fileURL(for: name)
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MailWriteError.templateNotFound("There is no template called \(name).")
        }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw MailWriteError.scriptFailed(
                "The template \(name) could not be deleted (\(error.localizedDescription))."
            )
        }
    }
}

/// Draft request ids: at-most-once records under Application Support.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed) from the engine's
/// simplified contract (engine/drafts.py `begin_request`/`finish_request`):
/// a claim is written before Mail is asked; a finished claim replays its
/// recorded result; a pending claim refuses as uncertain (its draft may
/// exist); a claim reused for a different draft refuses. The fingerprint
/// covers the verb, the built draft, the attachment digests, and the source
/// message key, so the same id on another message is a different draft.
/// Records expire after seven days.
final class MailDraftRequestStore: @unchecked Sendable {
    static let ttlSeconds: TimeInterval = 7 * 24 * 60 * 60

    struct Record: Codable {
        var state: String
        var fingerprint: String
        var sourceKey: String?
        var payload: Value?
        var startedAt: TimeInterval
    }

    enum BeginOutcome {
        case proceed
        case replay(Value)
    }

    let directory: URL
    private let lock = NSLock()

    init(directory: URL = MailWritePaths.draftRequestsDirectory) {
        self.directory = directory
    }

    static func isValidRequestID(_ requestID: String) -> Bool {
        guard (1 ... 128).contains(requestID.count) else { return false }
        return requestID.allSatisfy { character in
            guard let value = character.asciiValue else { return false }
            return (48 ... 57).contains(value) || (65 ... 90).contains(value) || (97 ... 122).contains(value)
                || "._:-".contains(character)
        }
    }

    private func fileURL(for requestID: String) -> URL {
        directory.appendingPathComponent("\(MailDigest.sha256Hex(requestID)).json")
    }

    /// What makes two calls the same call: the content and the message answered.
    static func fingerprint(
        verb: String,
        variant: String = "",
        to: [String],
        cc: [String],
        bcc: [String],
        subject: String,
        body: String,
        account: String?,
        attachmentSHA256s: [String],
        sourceKey: String?
    ) -> String {
        let shape: [String: Any] = [
            "verb": verb,
            "variant": variant,
            "to": to,
            "cc": cc,
            "bcc": bcc,
            "subject": subject,
            "body": body,
            "account": account ?? "",
            "files": attachmentSHA256s,
            "source": sourceKey ?? "",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: shape, options: [.sortedKeys]) else {
            return "v1:" + MailDigest.sha256Hex(verb + variant + subject + body)
        }
        return "v1:" + MailDigest.sha256Hex(data)
    }

    private func purgeStale(now: TimeInterval) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            if let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate]
                as? Date,
                now - modified.timeIntervalSince1970 > Self.ttlSeconds
            {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Claims `requestID`, or returns what an earlier call with it already did.
    func begin(requestID: String, fingerprint: String, sourceKey: String?) throws -> BeginOutcome {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        purgeStale(now: now)
        let url = fileURL(for: requestID)
        // Claim first, exclusively: the in-process lock alone let two
        // processes both observe "no claim" and both proceed. Losing the
        // O_EXCL race falls through to the existing-record handling below.
        let record = Record(
            state: "pending",
            fingerprint: fingerprint,
            sourceKey: sourceKey,
            payload: nil,
            startedAt: now
        )
        do {
            try writeClaim(record, to: url)
            return .proceed
        } catch is ClaimAlreadyExists {
            // Held by an earlier call (maybe another process): read it below.
        }
        guard let data = try? Data(contentsOf: url),
            let earlier = try? JSONDecoder().decode(Record.self, from: data)
        else {
            throw MailWriteError.draftStateUncertain(
                "An earlier call with request id \(requestID) started and did not say how it ended, so its draft may already be in Drafts. Look there before making it again, and use a new request id if it is not."
            )
        }
        let pendingDetail =
            earlier.state != "done"
            ? " That call never said how it ended, so its draft may already be in Drafts. Look there before trying again."
            : " Use a new one."
        if earlier.sourceKey != nil, sourceKey != nil, earlier.sourceKey != sourceKey {
            throw MailWriteError.requestIDReused(
                "The request id \(requestID) was already used for a draft on a different message.\(pendingDetail)"
            )
        }
        guard earlier.fingerprint == fingerprint else {
            throw MailWriteError.requestIDReused(
                "The request id \(requestID) was already used for a different draft.\(pendingDetail)"
            )
        }
        if earlier.state == "done", let payload = earlier.payload {
            return .replay(payload)
        }
        throw MailWriteError.draftStateUncertain(
            "An earlier call with request id \(requestID) started and did not say how it ended, so its draft may already be in Drafts. Look there before making it again, and use a new request id if it is not."
        )
    }

    private enum ClaimAlreadyExists: Error { case alreadyExists }

    /// Creates the claim file only if it does not exist yet, so the claim is
    /// atomic across processes as well as threads.
    private func writeClaim(_ record: Record, to url: URL) throws {
        let data = try JSONEncoder().encode(record)
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            if errno == EEXIST { throw ClaimAlreadyExists.alreadyExists }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [
                    NSLocalizedDescriptionKey: "could not claim the request id: \(String(cString: strerror(errno)))"
                ]
            )
        }
        var succeeded = false
        defer {
            close(descriptor)
            if !succeeded {
                unlink(url.path)
            }
        }
        try data.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: written), buffer.count - written)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else {
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(errno),
                        userInfo: [NSLocalizedDescriptionKey: "could not write the request claim"]
                    )
                }
                written += count
            }
        }
        succeeded = true
    }

    /// Records a finished call's result for replay. The claim on disk must be
    /// the one `begin` wrote for this fingerprint; a claim file that vanished
    /// or rotted is rewritten under the caller's fingerprint, never under an
    /// empty one a replay could not match.
    func finish(requestID: String, fingerprint: String, payload: Value) throws {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL(for: requestID)
        var record: Record
        if let data = try? Data(contentsOf: url), let existing = try? JSONDecoder().decode(Record.self, from: data) {
            guard existing.fingerprint == fingerprint else {
                throw MailWriteError.draftStateUncertain(
                    "The saved request record for \(requestID) does not match this draft, so iMCP+ cannot record the outcome safely. The draft was made; a retry with the same id will report it as uncertain rather than make another."
                )
            }
            record = existing
        } else {
            record = Record(
                state: "pending",
                fingerprint: fingerprint,
                sourceKey: nil,
                payload: nil,
                startedAt: Date().timeIntervalSince1970
            )
        }
        record.state = "done"
        record.payload = payload
        try write(record, to: url)
    }

    /// Forgets a claim whose call provably made nothing, so the id can be used again.
    func release(requestID: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL(for: requestID))
    }

    private func write(_ record: Record, to url: URL) throws {
        let data = try JSONEncoder().encode(record)
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// The source message of a reply or forward, as the index reads it.
struct MailSourceContent {
    let headers: [(name: String, value: String)]
    let body: String
    let attachmentNames: [String]
    /// Downloaded original attachments ready to be re-attached when `forward-draft`
    /// sets the message body (which causes Mail to drop auto-carried attachments).
    let originalAttachments: [MailDecodedAttachment]
    /// Per-name reasons why an original attachment could not be re-attached.
    let originalAttachmentReasons: [String: String]

    init(
        headers: [(name: String, value: String)],
        body: String,
        attachmentNames: [String],
        originalAttachments: [MailDecodedAttachment] = [],
        originalAttachmentReasons: [String: String] = [:]
    ) {
        self.headers = headers
        self.body = body
        self.attachmentNames = attachmentNames
        self.originalAttachments = originalAttachments
        self.originalAttachmentReasons = originalAttachmentReasons
    }

    init(content: Envelope.Content) {
        self.init(
            headers: content.headers.map { (name: $0.name, value: $0.value) },
            body: content.body,
            attachmentNames: content.attachments.enumerated().map { index, attachment in
                attachment.filename ?? "attachment \(index + 1)"
            }
        )
    }

    func value(_ name: String) -> String? {
        headers.first { $0.name.lowercased() == name.lowercased() }?.value
    }
}

/// Reply and forward text composition.
///
/// Ported from MailCTL by Federico Viticci (MIT licensed): `compose_text`,
/// `_when`, and `delivered_to` (engine/drafts.py). Mail writes a quoted
/// original only into a compose window, and these tools never open one, so
/// the quote is made here in plain text; threading headers are Mail's own,
/// set by its reply verb, never composed here.
enum MailComposeText {
    static let quoteMaximumCharacters = 100_000

    static func compose(
        verb: String,
        body: String?,
        source: MailSourceContent,
        original: String?
    ) -> String {
        var parts: [String] = []
        if let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(body.trimmingCharacters(in: .whitespacesAndNewlines) + "\n")
        }
        if let original {
            let text =
                original
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if verb == "reply-draft" {
                let sender = source.value("From") ?? "the sender"
                let quoted = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.isEmpty ? ">" : "> \($0)" }
                    .joined(separator: "\n")
                parts.append("On \(when(source.value("Date"))), \(sender) wrote:\n\n\(quoted)\n")
            } else {
                var lines = ["Begin forwarded message:", ""]
                for name in ["From", "Subject", "Date", "To", "Cc", "Reply-To"] {
                    if let value = source.value(name) {
                        lines.append(
                            "\(name): \(value.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " "))"
                        )
                    }
                }
                parts.append(lines.joined(separator: "\n") + "\n\n" + text + "\n")
            }
        }
        return parts.joined(separator: "\n")
    }

    /// The attribution date, as the engine's `_when` formats it; the raw
    /// header when it cannot be parsed.
    static func when(_ dateHeader: String?) -> String {
        guard let dateHeader else { return "" }
        let formatters = [
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "d MMM yyyy HH:mm:ss Z",
            "dd MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss zzz",
            "EEE, d MMM yyyy HH:mm:ss (Z)",
        ]
        for format in formatters {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.dateFormat = format
            if let date = parser.date(from: dateHeader) {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US")
                formatter.dateFormat = "MMM d, yyyy, 'at' HH:mm"
                return formatter.string(from: date)
            }
        }
        return dateHeader.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The addresses a message was delivered to, which are the reader's own:
    /// `Original-Recipient: rfc822;<address>`, `Delivered-To`, `X-Original-To`.
    static func deliveredTo(_ source: MailSourceContent) -> [String] {
        var found: [String] = []
        for name in ["Original-Recipient", "Delivered-To", "X-Original-To"] {
            guard let raw = source.value(name) else { continue }
            for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
                var candidate = String(line)
                if candidate.lowercased().hasPrefix("rfc822"), let semicolon = candidate.firstIndex(of: ";") {
                    candidate = String(candidate[candidate.index(after: semicolon)...])
                }
                for piece in candidate.split(separator: ",") {
                    let address = MailAddressing.extract(String(piece)).lowercased()
                    if address.contains("@"), !found.contains(address) {
                        found.append(address)
                    }
                }
            }
        }
        return found
    }
}

/// The three draft verbs: a new message, a reply, or a forward, saved in Mail
/// and never sent. Everything checkable is checked before Mail is asked
/// anything; attachments are staged under Application Support for Mail to
/// read; a `request_id` claim is taken before the saving script runs and
/// released only when the failure proves no draft was made.
enum MailDraftWrites {
    /// Staged copies outlive their call by this much when the outcome is
    /// unknown, as the engine keeps them (its one-hour staging TTL).
    static let stagingTTLSeconds: TimeInterval = 60 * 60

    /// The outcome of resolving a reply or forward source inside Mail.
    private struct ResolvedSource {
        let scriptAccount: MailScriptAccount
        let allAccounts: [MailScriptAccount]
        let mailID: Int64
    }

    // MARK: - draft-create

    static func create(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        fields: MailDraftFields,
        attachments: [MailAttachmentSpec],
        stagingDirectory: URL,
        requestStore: MailDraftRequestStore,
        findDraftID: (String, Date) async -> String?
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        let built = try MailDraftBuilder.build(fields)
        let decoded = try MailDraftBuilder.decode(attachments)
        let startedAt = Date()

        var sender = ""
        if let token = built.accountToken {
            let rows = try MailScriptAccount.list(
                from: try await runner.run(MailScript.source, calling: MailScript.listAccounts())
            )
            let account = try MailScriptAccounts.matchToken(token, in: rows)
            guard let address = account.addresses.first else {
                throw MailWriteError.accountHasNoAddress(
                    "The account \(account.name) has no address to write from."
                )
            }
            sender = address
        }

        // Purge before staging, so this call's fresh folder can never be the
        // one a same-call purge removes; a concurrent call's in-flight folder
        // is safe for the same reason (it is younger than the TTL cutoff).
        purgeStaleStaging(stagingDirectory)
        let stage = try stage(decoded, in: stagingDirectory)
        let fingerprint = MailDraftRequestStore.fingerprint(
            verb: "draft-create",
            to: built.to,
            cc: built.cc,
            bcc: built.bcc,
            subject: built.subject,
            body: built.body,
            account: built.accountToken,
            attachmentSHA256s: decoded.map(\.sha256),
            sourceKey: nil
        )
        if let requestID = fields.requestID {
            let cachedReplay: Value?
            do {
                if case .replay(let payload) = try requestStore.begin(
                    requestID: requestID,
                    fingerprint: fingerprint,
                    sourceKey: nil
                ) {
                    cachedReplay = payload
                } else {
                    cachedReplay = nil
                }
            } catch {
                cleanup(stage.directory)
                throw error
            }
            if let payload = cachedReplay {
                cleanup(stage.directory)
                return replayed(payload)
            }
        }
        let readBack: MailOutgoingReadBack
        do {
            let scriptFields = try await runner.run(
                MailScript.source,
                calling: MailScript.makeDraft(
                    subject: built.subject,
                    content: built.body,
                    sender: sender,
                    to: built.to,
                    cc: built.cc,
                    bcc: built.bcc,
                    attachments: stage.paths
                )
            )
            readBack = try checkedReadBack(scriptFields)
        } catch {
            if let requestID = fields.requestID, errorAsMailWrite(error).isProvablyNothing {
                requestStore.release(requestID: requestID)
                cleanup(stage.directory)
                throw error
            }
            if let requestID = fields.requestID {
                throw unknownDraftError(requestID: requestID, error: error)
            }
            cleanup(stage.directory)
            throw error
        }

        var warnings: [String] = []
        let verified =
            readBack.subject == built.subject
            && MailOutgoingReadBack.contentMatches(readBack.content, expected: built.body)
            && MailOutgoingReadBack.recipientsMatch(readBack.to, expected: built.to)
            && MailOutgoingReadBack.recipientsMatch(readBack.cc, expected: built.cc)
            && MailOutgoingReadBack.recipientsMatch(readBack.bcc, expected: built.bcc)
            && decoded.allSatisfy { item in
                readBack.attachmentNames.contains(where: { $0.lowercased() == item.name.lowercased() })
            }
        if !verified {
            warnings.append(
                "The draft was saved, but reading it back did not confirm it (subject, content, recipients, or attachments differ). Look in Drafts before relying on it."
            )
        }
        var payload: [String: Value] = [
            "status": .string(verified ? "ok" : "partial"),
            "verb": .string("draft-create"),
            "draft": [
                "to": .array(readBack.to.map(Value.string)),
                "cc": .array(readBack.cc.map(Value.string)),
                "bcc": .array(readBack.bcc.map(Value.string)),
                "subject": .string(readBack.subject),
                "account": .string(sender),
            ],
            "mailbox": .string("Drafts"),
            "verified": .bool(verified),
            "attachments": .array(decoded.map(\.reportValue)),
        ]
        payload["draftId"] = await findDraftID(built.subject, startedAt).map(Value.string) ?? .null
        if let templateName = built.templateInfoName {
            payload["template"] = [
                "name": .string(templateName),
                "variables": .array(built.templateVariables.map(Value.string)),
            ]
        }
        if !warnings.isEmpty {
            payload["status"] = .string("partial")
            payload["warnings"] = .array(warnings.map(Value.string))
        }
        if let requestID = fields.requestID {
            payload["requestId"] = .string(requestID)
            if !finishClaim(
                requestStore: requestStore,
                requestID: requestID,
                fingerprint: fingerprint,
                payload: .object(payload),
                warnings: &warnings
            ) {
                payload["status"] = .string("partial")
                payload["warnings"] = .array(warnings.map(Value.string))
            }
        }
        cleanup(stage.directory)
        return .object(payload)
    }

    // MARK: - reply-draft

    static func reply(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        context: MailWriteContext,
        snapshot: MailMessageSnapshot,
        source: MailSourceContent,
        body: String?,
        replyAll: Bool,
        cc: [String],
        bcc: [String],
        attachments: [MailAttachmentSpec],
        accountToken: String?,
        requestID: String?,
        expectation: MailExpectation?,
        stagingDirectory: URL,
        requestStore: MailDraftRequestStore,
        findDraftID: (String, Date) async -> String?
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        try refuseDraftSource(snapshot)
        if let expectation,
            let detail = expectation.mismatch(snapshot: snapshot, mailboxes: context.mailboxes)
        {
            throw MailWriteError.expectationFailed(
                "The message is not the one expected (\(detail)). Read the message again, then repeat the command. Nothing was changed."
            )
        }
        let extraCC = try MailAddressing.validated(cc, field: "cc")
        let extraBCC = try MailAddressing.validated(bcc, field: "bcc")
        if let body, body.count > MailDraftBuilder.maximumBodyCharacters {
            throw MailError.invalidArgument(
                "body is longer than \(MailDraftBuilder.maximumBodyCharacters) characters"
            )
        }
        if let body {
            try MailDraftBuilder.refuseControlCharacters(body, field: "body", allowNewlines: true)
        }
        let decoded = try MailDraftBuilder.decode(attachments)
        let resolved = try await resolveSource(
            runner: runner,
            context: context,
            snapshot: snapshot,
            accountToken: accountToken
        )

        let cut = MailTextTruncation.truncated(source.body, maxChars: MailComposeText.quoteMaximumCharacters)
        let original: String? = cut.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cut.text
        var warnings: [String] = []
        if original == nil {
            warnings.append(
                "The original's text is empty in the local index, so the draft does not quote it."
            )
        } else if cut.truncated {
            warnings.append(
                "The original is longer than \(MailComposeText.quoteMaximumCharacters) characters; the draft carries the first \(MailComposeText.quoteMaximumCharacters)."
            )
        }
        let content = MailComposeText.compose(verb: "reply-draft", body: body, source: source, original: original)

        var own: Set<String> = []
        for account in resolved.allAccounts {
            own.formUnion(account.addresses.map { $0.lowercased() })
        }
        own.formUnion(MailComposeText.deliveredTo(source))

        // Purge before staging, so this call's fresh folder can never be the
        // one a same-call purge removes; a concurrent call's in-flight folder
        // is safe for the same reason (it is younger than the TTL cutoff).
        purgeStaleStaging(stagingDirectory)
        let stage = try stage(decoded, in: stagingDirectory)
        let fingerprint = MailDraftRequestStore.fingerprint(
            verb: "reply-draft",
            variant: replyAll ? "all" : "single",
            to: [],
            cc: extraCC,
            bcc: extraBCC,
            subject: "",
            body: content,
            account: accountToken,
            attachmentSHA256s: decoded.map(\.sha256),
            sourceKey: snapshot.sourceKey
        )
        if let requestID {
            let cachedReplay: Value?
            do {
                if case .replay(let payload) = try requestStore.begin(
                    requestID: requestID,
                    fingerprint: fingerprint,
                    sourceKey: snapshot.sourceKey
                ) {
                    cachedReplay = payload
                } else {
                    cachedReplay = nil
                }
            } catch {
                cleanup(stage.directory)
                throw error
            }
            if let payload = cachedReplay {
                cleanup(stage.directory)
                return replayed(payload)
            }
        }
        let startedAt = Date()
        let readBack: MailOutgoingReadBack
        do {
            let scriptFields = try await runner.run(
                MailScript.source,
                calling: MailScript.reply(
                    account: resolved.scriptAccount.name,
                    path: snapshot.mailboxPathText,
                    id: resolved.mailID,
                    replyAll: replyAll,
                    exclude: replyAll ? own.sorted() : [],
                    content: content,
                    cc: extraCC,
                    bcc: extraBCC,
                    attachments: stage.paths
                )
            )
            readBack = try checkedReadBack(scriptFields)
        } catch {
            if let requestID, errorAsMailWrite(error).isProvablyNothing {
                requestStore.release(requestID: requestID)
                cleanup(stage.directory)
                throw error
            }
            if let requestID {
                throw unknownDraftError(requestID: requestID, error: error)
            }
            cleanup(stage.directory)
            throw error
        }

        let contentVerified = MailOutgoingReadBack.contentMatches(readBack.content, expected: content)
        let threaded = threadedStatus(readBack: readBack, snapshot: snapshot, source: source)
        if threaded == false {
            warnings.append("The draft does not name the original in In-Reply-To, so it may not thread.")
        } else if threaded == nil {
            warnings.append(
                "The saved draft's source could not be read, so its threading headers (In-Reply-To, References) cannot be verified. It was made with Mail's own reply, which sets them."
            )
        }
        for address in (readBack.to + readBack.cc).map(MailAddressing.extract) where own.contains(address.lowercased())
        {
            warnings.append("Mail kept your own address \(address) in the reply.")
        }
        let verified = contentVerified
        if !verified {
            warnings.append(
                "The draft was saved, but reading its content back did not confirm it. Look in Drafts before relying on it."
            )
        }

        var payload: [String: Value] = [
            "status": .string("ok"),
            "verb": .string("reply-draft"),
            "draft": [
                "to": .array(readBack.to.map(Value.string)),
                "cc": .array(readBack.cc.map(Value.string)),
                "bcc": .array(readBack.bcc.map(Value.string)),
                "subject": .string(readBack.subject),
            ],
            "mailbox": .string("Drafts"),
            "verified": .bool(verified),
            "threaded": threaded.map { Value.bool($0) } ?? .null,
            "source": sourceValue(snapshot: snapshot),
            "attachments": .array(decoded.map(\.reportValue)),
        ]
        payload["draftId"] = await findDraftID(readBack.subject, startedAt).map(Value.string) ?? .null
        if !warnings.isEmpty {
            payload["status"] = .string("partial")
            payload["warnings"] = .array(warnings.map(Value.string))
        }
        if let requestID {
            payload["requestId"] = .string(requestID)
            if !finishClaim(
                requestStore: requestStore,
                requestID: requestID,
                fingerprint: fingerprint,
                payload: .object(payload),
                warnings: &warnings
            ) {
                payload["status"] = .string("partial")
                payload["warnings"] = .array(warnings.map(Value.string))
            }
        }
        cleanup(stage.directory)
        return .object(payload)
    }

    // MARK: - forward-draft

    static func forward(
        runner: any MailScriptRunning,
        writesEnabled: Bool,
        context: MailWriteContext,
        snapshot: MailMessageSnapshot,
        source: MailSourceContent,
        to: [String],
        cc: [String],
        bcc: [String],
        body: String?,
        attachments: [MailAttachmentSpec],
        accountToken: String?,
        requestID: String?,
        expectation: MailExpectation?,
        stagingDirectory: URL,
        requestStore: MailDraftRequestStore,
        findDraftID: (String, Date) async -> String?
    ) async throws -> Value {
        guard writesEnabled else { throw WritesDisabledError(tool: "mail write") }
        try refuseDraftSource(snapshot)
        if let expectation,
            let detail = expectation.mismatch(snapshot: snapshot, mailboxes: context.mailboxes)
        {
            throw MailWriteError.expectationFailed(
                "The message is not the one expected (\(detail)). Read the message again, then repeat the command. Nothing was changed."
            )
        }
        let recipients = try MailAddressing.validated(to, field: "to")
        guard !recipients.isEmpty else {
            throw MailError.invalidArgument("forward-draft needs at least one to address")
        }
        let extraCC = try MailAddressing.validated(cc, field: "cc")
        let extraBCC = try MailAddressing.validated(bcc, field: "bcc")
        if let body, body.count > MailDraftBuilder.maximumBodyCharacters {
            throw MailError.invalidArgument(
                "body is longer than \(MailDraftBuilder.maximumBodyCharacters) characters"
            )
        }
        if let body {
            try MailDraftBuilder.refuseControlCharacters(body, field: "body", allowNewlines: true)
        }
        let decoded = try MailDraftBuilder.decode(attachments)
        let resolved = try await resolveSource(
            runner: runner,
            context: context,
            snapshot: snapshot,
            accountToken: accountToken
        )

        let cut = MailTextTruncation.truncated(source.body, maxChars: MailComposeText.quoteMaximumCharacters)
        let original: String? = cut.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cut.text
        var warnings: [String] = []
        if original == nil {
            warnings.append(
                "The original's text is empty in the local index, so the draft does not repeat it; its attachments are still forwarded."
            )
        } else if cut.truncated {
            warnings.append(
                "The original is longer than \(MailComposeText.quoteMaximumCharacters) characters; the draft carries the first \(MailComposeText.quoteMaximumCharacters)."
            )
        }
        let content = MailComposeText.compose(verb: "forward-draft", body: body, source: source, original: original)
        let setContent = !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        // When setting content on a forward, Mail drops the attachments its
        // `forward` command carried; stage downloaded original attachments so
        // they are re-attached alongside any caller-supplied attachments.
        var reattachedOriginals: [MailDecodedAttachment] = []
        var extraOriginalReasons = source.originalAttachmentReasons
        if setContent, !source.originalAttachments.isEmpty {
            var remainingSlots = max(0, MailDraftBuilder.maximumAttachments - decoded.count)
            var remainingBytes = max(0, MailDraftBuilder.maximumTotalBytes - decoded.reduce(0) { $0 + $1.bytes })
            for originalAttachment in source.originalAttachments {
                let reportKey = originalAttachment.sourceName ?? originalAttachment.name
                if remainingSlots <= 0 {
                    extraOriginalReasons[reportKey] =
                        "Re-attaching this file would exceed the \(MailDraftBuilder.maximumAttachments)-attachment limit."
                    continue
                }
                if originalAttachment.bytes > remainingBytes {
                    extraOriginalReasons[reportKey] =
                        "Re-attaching this file would exceed the \(MailDraftBuilder.maximumTotalBytes)-byte total attachment limit."
                    continue
                }
                reattachedOriginals.append(originalAttachment)
                remainingSlots -= 1
                remainingBytes -= originalAttachment.bytes
            }
        }
        // Deduplicate filenames across re-attached originals and caller attachments (case-insensitively on APFS)
        // so staging never overwrites one file with another.
        var usedStageNames: Set<String> = []
        func uniqueStaged(_ items: [MailDecodedAttachment]) -> [MailDecodedAttachment] {
            items.map { item in
                var candidate = item.name
                var suffix = 2
                while usedStageNames.contains(candidate.lowercased()) {
                    let stem = (item.name as NSString).deletingPathExtension
                    let ext = (item.name as NSString).pathExtension
                    candidate = ext.isEmpty || stem.isEmpty ? "\(item.name)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
                    suffix += 1
                }
                usedStageNames.insert(candidate.lowercased())
                guard candidate != item.name else { return item }
                return MailDecodedAttachment(
                    name: candidate,
                    data: item.data,
                    sha256: item.sha256,
                    sourceName: item.sourceName
                )
            }
        }
        reattachedOriginals = uniqueStaged(reattachedOriginals)
        let uniqueDecoded = uniqueStaged(decoded)
        let stagedAttachments = reattachedOriginals + uniqueDecoded

        // Purge before staging, so this call's fresh folder can never be the
        // one a same-call purge removes; a concurrent call's in-flight folder
        // is safe for the same reason (it is younger than the TTL cutoff).
        purgeStaleStaging(stagingDirectory)
        let stage = try stage(stagedAttachments, in: stagingDirectory)
        let fingerprint = MailDraftRequestStore.fingerprint(
            verb: "forward-draft",
            to: recipients,
            cc: extraCC,
            bcc: extraBCC,
            subject: "",
            body: content,
            account: accountToken,
            attachmentSHA256s: stagedAttachments.map(\.sha256),
            sourceKey: snapshot.sourceKey
        )
        if let requestID {
            let cachedReplay: Value?
            do {
                if case .replay(let payload) = try requestStore.begin(
                    requestID: requestID,
                    fingerprint: fingerprint,
                    sourceKey: snapshot.sourceKey
                ) {
                    cachedReplay = payload
                } else {
                    cachedReplay = nil
                }
            } catch {
                cleanup(stage.directory)
                throw error
            }
            if let payload = cachedReplay {
                cleanup(stage.directory)
                return replayed(payload)
            }
        }
        let startedAt = Date()
        let readBack: MailOutgoingReadBack
        do {
            let scriptFields = try await runner.run(
                MailScript.source,
                calling: MailScript.forward(
                    account: resolved.scriptAccount.name,
                    path: snapshot.mailboxPathText,
                    id: resolved.mailID,
                    to: recipients,
                    cc: extraCC,
                    bcc: extraBCC,
                    attachments: stage.paths,
                    setContent: setContent,
                    content: content
                )
            )
            readBack = try checkedReadBack(scriptFields)
        } catch {
            if let requestID, errorAsMailWrite(error).isProvablyNothing {
                requestStore.release(requestID: requestID)
                cleanup(stage.directory)
                throw error
            }
            if let requestID {
                throw unknownDraftError(requestID: requestID, error: error)
            }
            cleanup(stage.directory)
            throw error
        }

        // Per-file carry report for the original's attachments. When `setContent`
        // is true, downloaded originals were staged and re-attached above;
        // read-back confirms which arrived.
        var reattachedByLowerName: [String: [MailDecodedAttachment]] = [:]
        for item in reattachedOriginals {
            let key = (item.sourceName ?? item.name).lowercased()
            reattachedByLowerName[key, default: []].append(item)
        }
        var attachmentRows: [Value] = []
        var droppedOriginals: [String] = []
        for name in source.attachmentNames {
            if setContent {
                let lookupKey = name.lowercased()
                let reattached: MailDecodedAttachment?
                if var list = reattachedByLowerName[lookupKey], !list.isEmpty {
                    reattached = list.removeFirst()
                    reattachedByLowerName[lookupKey] = list
                } else {
                    reattached = nil
                }
                if let reattached {
                    let carried = readBack.attachmentNames.contains(where: {
                        $0.lowercased() == reattached.name.lowercased()
                    })
                    var row: [String: Value] = [
                        "name": .string(name),
                        "carried": .bool(carried),
                        "forwarded": .bool(true),
                    ]
                    if !carried {
                        row["reason"] = .string(
                            "The original attachment was staged and re-attached, but the saved draft does not name it on read-back."
                        )
                        droppedOriginals.append(name)
                    }
                    attachmentRows.append(.object(row))
                } else {
                    droppedOriginals.append(name)
                    attachmentRows.append([
                        "name": .string(name),
                        "carried": .bool(false),
                        "forwarded": .bool(true),
                        "reason": .string(
                            extraOriginalReasons[name]
                                ?? "Mail drops the attachments its forward carried when the forward's text is set, and no local bytes were available to re-attach it."
                        ),
                    ])
                }
            } else if readBack.attachmentNames.contains(where: { $0.lowercased() == name.lowercased() }) {
                attachmentRows.append([
                    "name": .string(name),
                    "carried": .bool(true),
                    "forwarded": .bool(true),
                ])
            } else {
                attachmentRows.append([
                    "name": .string(name),
                    "carried": .bool(false),
                    "forwarded": .bool(true),
                    "reason": .string("Mail's forward did not carry this attachment into the draft."),
                ])
            }
        }
        for item in uniqueDecoded {
            let carried = readBack.attachmentNames.contains(where: { $0.lowercased() == item.name.lowercased() })
            var row = item.reportValue.objectValue ?? [:]
            row["carried"] = .bool(carried)
            row["forwarded"] = .bool(false)
            if !carried {
                row["reason"] = .string("The saved draft does not name this attachment on read-back.")
                warnings.append("The attachment \(item.name) was not confirmed in the saved draft.")
            }
            attachmentRows.append(.object(row))
        }
        if !droppedOriginals.isEmpty {
            warnings.append(
                "Mail has not carried these attachments of the original into the forward: \(droppedOriginals.joined(separator: ", "))."
            )
        }

        let verified =
            MailOutgoingReadBack.recipientsMatch(readBack.to, expected: recipients)
            && MailOutgoingReadBack.recipientsMatch(readBack.cc, expected: extraCC)
            && MailOutgoingReadBack.recipientsMatch(readBack.bcc, expected: extraBCC)
            && (!setContent || MailOutgoingReadBack.contentMatches(readBack.content, expected: content))
        if !verified {
            warnings.append(
                "The draft was saved, but reading it back did not confirm it. Look in Drafts before relying on it."
            )
        }

        var payload: [String: Value] = [
            "status": .string("ok"),
            "verb": .string("forward-draft"),
            "draft": [
                "to": .array(readBack.to.map(Value.string)),
                "cc": .array(readBack.cc.map(Value.string)),
                "bcc": .array(readBack.bcc.map(Value.string)),
                "subject": .string(readBack.subject),
            ],
            "mailbox": .string("Drafts"),
            "verified": .bool(verified),
            "source": sourceValue(snapshot: snapshot),
            "attachments": .array(attachmentRows),
        ]
        payload["draftId"] = await findDraftID(readBack.subject, startedAt).map(Value.string) ?? .null
        if !warnings.isEmpty {
            payload["status"] = .string("partial")
            payload["warnings"] = .array(warnings.map(Value.string))
        }
        if let requestID {
            payload["requestId"] = .string(requestID)
            if !finishClaim(
                requestStore: requestStore,
                requestID: requestID,
                fingerprint: fingerprint,
                payload: .object(payload),
                warnings: &warnings
            ) {
                payload["status"] = .string("partial")
                payload["warnings"] = .array(warnings.map(Value.string))
            }
        }
        cleanup(stage.directory)
        return .object(payload)
    }

    // MARK: - shared

    /// Refuses a draft or outbox source, as the engine refuses replying to a draft.
    static func refuseDraftSource(_ snapshot: MailMessageSnapshot) throws {
        guard snapshot.mailboxRole != .drafts, snapshot.mailboxRole != .outbox else {
            throw MailWriteError.sourceIsDraft(
                "The message \(snapshot.envelopeID) is a draft. Mail cannot reply to or forward a draft. Edit the draft in Mail instead. Nothing was changed."
            )
        }
    }

    /// Accounts, the source's scripting account, the account-token check, and
    /// the source's resolution inside Mail — all before any draft script runs.
    private static func resolveSource(
        runner: any MailScriptRunning,
        context: MailWriteContext,
        snapshot: MailMessageSnapshot,
        accountToken: String?
    ) async throws -> ResolvedSource {
        let rows = try MailScriptAccount.list(
            from: try await runner.run(MailScript.source, calling: MailScript.listAccounts())
        )
        let scriptAccount = try MailScriptAccounts.match(
            indexAccountID: snapshot.accountID,
            email: snapshot.accountEmail,
            in: rows
        )
        if let accountToken, !accountToken.isEmpty {
            let byScript = MailScriptAccounts.tokenMatches(accountToken, account: scriptAccount)
            var byIndex = false
            if let resolution = try? MailSearchScope.resolve(
                account: accountToken,
                mailbox: nil,
                mailboxes: context.mailboxes.map { $0.scopeRow() }
            ), let wanted = resolution.accountID, let actual = snapshot.accountID {
                byIndex = actual.lowercased() == wanted.lowercased()
            }
            guard byScript || byIndex else {
                throw MailWriteError.accountMismatch(
                    "The message \(snapshot.envelopeID) is in the account \(scriptAccount.name), not \(accountToken). Mail answers from the account that received the message. Nothing was changed."
                )
            }
        }
        let mailID = try await MailMessageWrites.resolveInMail(
            runner: runner,
            snapshot: snapshot,
            accountName: scriptAccount.name
        )
        return ResolvedSource(scriptAccount: scriptAccount, allAccounts: rows, mailID: mailID)
    }

    /// Whether the saved draft threads to the original, when both Message-IDs
    /// are known and the draft's source could be read. Nil is unknown, never guessed.
    static func threadedStatus(
        readBack: MailOutgoingReadBack,
        snapshot: MailMessageSnapshot,
        source: MailSourceContent
    ) -> Bool? {
        guard let expected = snapshot.messageID, MailMessageID.looksLikeHeader(expected) else {
            return nil
        }
        let sourceText = readBack.source
        guard !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let normalizedExpected = MailMessageID.normalized(expected)
        for name in ["In-Reply-To", "References"] {
            if let value = MailMessageID.headerValue(in: sourceText, name: name) {
                if value.lowercased().contains(normalizedExpected) {
                    return true
                }
            }
        }
        // A readable source with neither header naming the original: not threaded.
        if MailMessageID.headerValue(in: sourceText, name: "In-Reply-To") != nil
            || MailMessageID.headerValue(in: sourceText, name: "References") != nil
        {
            return false
        }
        return nil
    }

    private static func sourceValue(snapshot: MailMessageSnapshot) -> Value {
        [
            "id": .string(snapshot.envelopeID),
            "messageId": snapshot.messageID.map(Value.string) ?? .null,
        ]
    }

    private static func checkedReadBack(_ fields: [String]) throws -> MailOutgoingReadBack {
        guard let status = fields.first else {
            throw MailWriteError.scriptFailed("Mail returned no draft answer")
        }
        if status == "notfound" {
            throw MailWriteError.messageNotFound(
                "Mail no longer has that message, so no draft was saved. Read it again before writing."
            )
        }
        if status == "savefailed" {
            throw MailWriteError.outcomeUnknown(
                "Mail did not save the draft (its save failed), so the draft may not exist in Drafts. Look there before trying again."
            )
        }
        guard status == "ok" else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected draft answer")
        }
        return try MailOutgoingReadBack.parse(fields: fields)
    }

    private static func errorAsMailWrite(_ error: Error) -> MailWriteError {
        (error as? MailWriteError) ?? .scriptFailed(String(describing: error))
    }

    private static func unknownDraftError(requestID: String, error: Error) -> Error {
        MailWriteError.outcomeUnknown(
            "The draft may exist. Look in Drafts before trying again. (\(error.localizedDescription)) The request id \(requestID) stays claimed, so a retry reports this draft as uncertain rather than making another."
        )
    }

    private static func replayed(_ payload: Value) -> Value {
        guard var object = payload.objectValue else { return payload }
        object["replayed"] = .bool(true)
        return .object(object)
    }

    /// Finishes a claim; on failure warns (the draft exists, the record does not).
    /// Returns false when the record could not be written.
    private static func finishClaim(
        requestStore: MailDraftRequestStore,
        requestID: String,
        fingerprint: String,
        payload: Value,
        warnings: inout [String]
    ) -> Bool {
        do {
            try requestStore.finish(requestID: requestID, fingerprint: fingerprint, payload: payload)
            return true
        } catch {
            warnings.append(
                "The draft was saved, and iMCP+ could not record the request id (\(error.localizedDescription)). A retry with the same id will report the draft as uncertain rather than make another."
            )
            return false
        }
    }

    /// Writes decoded attachments into a fresh staging folder (0700 folder,
    /// 0600 files) and returns the folder and the paths Mail attaches by.
    private static func stage(
        _ decoded: [MailDecodedAttachment],
        in root: URL
    ) throws -> (directory: URL, paths: [String]) {
        // The returned folder is always a fresh subfolder, so cleanup can never
        // remove the staging root (or another call's files) with it.
        guard !decoded.isEmpty else { return (root.appendingPathComponent(UUID().uuidString), []) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let directory = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var paths: [String] = []
        do {
            for item in decoded {
                let url = directory.appendingPathComponent(item.name)
                try item.data.write(to: url)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                paths.append(url.path)
            }
        } catch {
            // A write that fails partway leaves the earlier files behind; the
            // caller never learns this folder's path, so remove it here.
            cleanup(directory)
            throw error
        }
        return (directory, paths)
    }

    private static func cleanup(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Removes staging folders older than the TTL. Runs before each draft
    /// stages and on `mail_status`, so folders an uncertain outcome retained
    /// do not sit in Application Support until the next draft happens.
    static func purgeStaleStaging(_ root: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        let cutoff = Date().timeIntervalSince1970 - stagingTTLSeconds
        for name in names {
            let url = root.appendingPathComponent(name)
            if let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate]
                as? Date,
                modified.timeIntervalSince1970 < cutoff
            {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
