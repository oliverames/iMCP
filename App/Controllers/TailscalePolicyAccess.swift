import Foundation
import OSLog
import Security

// MARK: - Policy edit

/// The one change that iMCP makes to a Tailscale policy file: a `nodeAttrs` entry that gives this Mac
/// the `funnel` attribute, which is what allows a public address.
///
/// Works on both plain JSON and Tailscale's HuJSON (comments and trailing commas),
/// inserting the entry surgically so existing comments and formatting stay intact.
enum TailscalePolicyEdit {
    static let attribute = "funnel"

    enum Failure: Error, Equatable, LocalizedError {
        /// The policy is not a valid JSON or HuJSON object.
        case notPlainJSON
        /// `nodeAttrs` exists but is not a list, or could not be edited safely.
        case unexpectedShape

        var errorDescription: String? {
            switch self {
            case .notPlainJSON:
                "iMCP+ couldn't read your Tailscale policy. Use the Tailscale page instead."
            case .unexpectedShape:
                "Your Tailscale policy has a nodeAttrs section that iMCP+ does not understand. Use the Tailscale page instead."
            }
        }
    }

    enum Outcome: Equatable {
        /// Public addresses are already allowed for this target.
        case alreadyAllowed
        /// The policy to send, with the entry added.
        case updated(Data)
    }

    /// The entry that iMCP adds.
    static func entry(target: String) -> [String: Any] {
        ["target": [target], "attr": [attribute]]
    }

    /// The entry as it is shown in the disclosure.
    static func entryText(target: String) -> String {
        """
        {
          "target": ["\(target)"],
          "attr": ["funnel"]
        }
        """
    }

    /// Whether the policy already gives `target` the `funnel` attribute, by its address, `*`, or every member.
    static func allows(policy: Data, target: String) -> Bool {
        guard let root = parsePolicyObject(policy),
            let entries = root["nodeAttrs"] as? [[String: Any]]
        else { return false }
        let wide: Set<String> = [target, "*", "autogroup:member"]
        return entries.contains { entry in
            let attrs = entry["attr"] as? [String] ?? []
            let targets = entry["target"] as? [String] ?? []
            return attrs.contains(attribute) && !wide.isDisjoint(with: targets)
        }
    }

    /// Adds the entry once. Everything else in the policy, including HuJSON comments, keeps its value.
    static func apply(to policy: Data, target: String) throws -> Outcome {
        guard let text = String(data: policy, encoding: .utf8),
            let root = parsePolicyObject(policy)
        else {
            throw Failure.notPlainJSON
        }
        if allows(policy: policy, target: target) { return .alreadyAllowed }

        let hasNodeAttrs: Bool
        switch root["nodeAttrs"] {
        case nil: hasNodeAttrs = false
        case is [Any]: hasNodeAttrs = true
        default: throw Failure.unexpectedShape
        }

        let updatedText: String
        if hasNodeAttrs {
            guard let patched = insertIntoNodeAttrs(in: text, target: target) else {
                throw Failure.unexpectedShape
            }
            updatedText = patched
        } else {
            guard let patched = insertNewNodeAttrs(in: text, target: target) else {
                throw Failure.unexpectedShape
            }
            updatedText = patched
        }

        let updatedData = Data(updatedText.utf8)
        guard parsePolicyObject(updatedData) != nil, allows(policy: updatedData, target: target) else {
            throw Failure.unexpectedShape
        }
        return .updated(updatedData)
    }

    // MARK: - HuJSON parsing & surgical edits

    /// Parses JSON or HuJSON (// comments, /* */ comments, trailing commas) into a top-level dictionary.
    static func parsePolicyObject(_ data: Data) -> [String: Any]? {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return object
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let stripped = stripHuJSON(text)
        return (try? JSONSerialization.jsonObject(with: Data(stripped.utf8))) as? [String: Any]
    }

    /// Strips HuJSON comments and trailing commas outside string literals so `JSONSerialization` can parse it.
    static func stripHuJSON(_ text: String) -> String {
        let chars = Array(text)
        var withoutComments: [Character] = []
        withoutComments.reserveCapacity(chars.count)

        var index = 0
        var inString = false
        var escaped = false

        while index < chars.count {
            let char = chars[index]
            if inString {
                withoutComments.append(char)
                if escaped {
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
                index += 1
                continue
            }

            if char == "\"" {
                inString = true
                withoutComments.append(char)
                index += 1
            } else if char == "/", index + 1 < chars.count, chars[index + 1] == "/" {
                index += 2
                while index < chars.count, !chars[index].isNewline {
                    index += 1
                }
            } else if char == "/", index + 1 < chars.count, chars[index + 1] == "*" {
                index += 2
                while index + 1 < chars.count, !(chars[index] == "*" && chars[index + 1] == "/") {
                    index += 1
                }
                index = min(index + 2, chars.count)
            } else {
                withoutComments.append(char)
                index += 1
            }
        }

        // Remove trailing commas before `]` or `}` outside strings.
        var output: [Character] = []
        output.reserveCapacity(withoutComments.count)
        index = 0
        inString = false
        escaped = false

        while index < withoutComments.count {
            let char = withoutComments[index]
            if inString {
                output.append(char)
                if escaped {
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
                index += 1
                continue
            }
            if char == "\"" {
                inString = true
                output.append(char)
                index += 1
                continue
            }
            if char == "," {
                var lookahead = index + 1
                while lookahead < withoutComments.count, withoutComments[lookahead].isWhitespace {
                    lookahead += 1
                }
                if lookahead < withoutComments.count,
                    withoutComments[lookahead] == "]" || withoutComments[lookahead] == "}"
                {
                    index += 1
                    continue
                }
            }
            output.append(char)
            index += 1
        }
        return String(output)
    }

    private struct Token {
        enum Kind {
            case leftBrace, rightBrace, leftBracket, rightBracket, colon, comma, string(String), other
        }
        let kind: Kind
        let start: Int
        let end: Int  // exclusive index in `chars`
    }

    /// Tokenizes HuJSON, skipping whitespace and comments.
    private static func tokenize(_ chars: [Character]) -> [Token] {
        var tokens: [Token] = []
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if char.isWhitespace {
                index += 1
            } else if char == "/", index + 1 < chars.count, chars[index + 1] == "/" {
                index += 2
                while index < chars.count, !chars[index].isNewline { index += 1 }
            } else if char == "/", index + 1 < chars.count, chars[index + 1] == "*" {
                index += 2
                while index + 1 < chars.count, !(chars[index] == "*" && chars[index + 1] == "/") { index += 1 }
                index = min(index + 2, chars.count)
            } else if char == "\"" {
                let start = index
                index += 1
                var value = ""
                var escaped = false
                while index < chars.count {
                    let current = chars[index]
                    index += 1
                    if escaped {
                        value.append(current)
                        escaped = false
                    } else if current == "\\" {
                        escaped = true
                    } else if current == "\"" {
                        break
                    } else {
                        value.append(current)
                    }
                }
                tokens.append(Token(kind: .string(value), start: start, end: index))
            } else if char == "{" {
                tokens.append(Token(kind: .leftBrace, start: index, end: index + 1))
                index += 1
            } else if char == "}" {
                tokens.append(Token(kind: .rightBrace, start: index, end: index + 1))
                index += 1
            } else if char == "[" {
                tokens.append(Token(kind: .leftBracket, start: index, end: index + 1))
                index += 1
            } else if char == "]" {
                tokens.append(Token(kind: .rightBracket, start: index, end: index + 1))
                index += 1
            } else if char == ":" {
                tokens.append(Token(kind: .colon, start: index, end: index + 1))
                index += 1
            } else if char == "," {
                tokens.append(Token(kind: .comma, start: index, end: index + 1))
                index += 1
            } else {
                let start = index
                while index < chars.count,
                    !chars[index].isWhitespace,
                    !"{}[]:,\"/".contains(chars[index])
                {
                    index += 1
                }
                // Consume a standalone `/` that wasn't `//` or `/*` so the tokenizer always advances.
                if index == start {
                    index += 1
                }
                tokens.append(Token(kind: .other, start: start, end: index))
            }
        }
        return tokens
    }

    private static func insertIntoNodeAttrs(in text: String, target: String) -> String? {
        let chars = Array(text)
        let tokens = tokenize(chars)
        var depth = 0
        var i = 0
        while i < tokens.count {
            switch tokens[i].kind {
            case .leftBrace, .leftBracket:
                depth += 1
            case .rightBrace, .rightBracket:
                depth -= 1
            case .string("nodeAttrs") where depth == 1:
                guard i + 1 < tokens.count, case .colon = tokens[i + 1].kind else { break }
                guard i + 2 < tokens.count, case .leftBracket = tokens[i + 2].kind else { return nil }
                // Find the matching closing bracket for this array.
                var arrayDepth = 0
                var closeIdx: Int?
                for j in (i + 2) ..< tokens.count {
                    switch tokens[j].kind {
                    case .leftBracket, .leftBrace: arrayDepth += 1
                    case .rightBracket, .rightBrace:
                        arrayDepth -= 1
                        if arrayDepth == 0 {
                            closeIdx = j
                        }
                    default: break
                    }
                    if closeIdx != nil { break }
                }
                guard let closeIdx else { return nil }
                let closeToken = tokens[closeIdx]
                let prevToken = tokens[closeIdx - 1]
                let isEmpty: Bool
                if case .leftBracket = prevToken.kind { isEmpty = true } else { isEmpty = false }
                let needsComma: Bool
                if isEmpty {
                    needsComma = false
                } else if case .comma = prevToken.kind {
                    needsComma = false
                } else {
                    needsComma = true
                }
                let formattedEntry = "\n    {\"target\": [\"\(target)\"], \"attr\": [\"\(attribute)\"]}\n  "
                var result = chars
                result.insert(contentsOf: formattedEntry, at: closeToken.start)
                if needsComma {
                    result.insert(",", at: prevToken.end)
                }
                return String(result)
            default:
                break
            }
            i += 1
        }
        return nil
    }

    private static func insertNewNodeAttrs(in text: String, target: String) -> String? {
        let chars = Array(text)
        let tokens = tokenize(chars)
        guard let first = tokens.first, case .leftBrace = first.kind,
            let last = tokens.last, case .rightBrace = last.kind,
            tokens.count >= 2
        else { return nil }
        let prevToken = tokens[tokens.count - 2]
        let isEmpty: Bool
        if case .leftBrace = prevToken.kind { isEmpty = true } else { isEmpty = false }
        let needsComma: Bool
        if isEmpty {
            needsComma = false
        } else if case .comma = prevToken.kind {
            needsComma = false
        } else {
            needsComma = true
        }
        let section =
            "\n  \"nodeAttrs\": [\n    {\"target\": [\"\(target)\"], \"attr\": [\"\(attribute)\"]}\n  ]\n"
        var result = chars
        result.insert(contentsOf: section, at: last.start)
        if needsComma {
            result.insert(",", at: prevToken.end)
        }
        return String(result)
    }
}

// MARK: - Credential

/// What the person pasted: an API access token, or the secret of an OAuth client.
enum TailscaleCredential: Equatable, Sendable {
    case accessToken(String)
    /// `secret` looks like `tskey-client-<id>-<rest>`. The client ID is the part after the prefix.
    case oauthClient(id: String, secret: String)

    static let oauthPrefix = "tskey-client-"

    /// Reads pasted text. Returns nil for empty text.
    init?(pasted text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix(Self.oauthPrefix) {
            let rest = trimmed.dropFirst(Self.oauthPrefix.count)
            if let dash = rest.firstIndex(of: "-"), dash != rest.startIndex {
                self = .oauthClient(id: String(rest[..<dash]), secret: trimmed)
                return
            }
        }
        self = .accessToken(trimmed)
    }

    /// The text that goes in the Keychain.
    var stored: String {
        switch self {
        case .accessToken(let token): token
        case .oauthClient(_, let secret): secret
        }
    }
}

// MARK: - Storage

/// Raw secret bytes in one place. The Keychain is the real one; tests use memory.
protocol SecretBytesStore: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
    func delete() throws
}

final class InMemorySecretBytesStore: SecretBytesStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    init(data: Data? = nil) { self.data = data }
    func read() throws -> Data? { lock.withLock { data } }
    func write(_ data: Data) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }
}

/// A generic password in this app's Keychain.
struct KeychainSecretBytesStore: SecretBytesStore {
    static let tailscaleService = "iMCP Tailscale API token"

    let service: String
    let account: String

    init(service: String = Self.tailscaleService, account: String = "tailscale-api") {
        self.service = service
        self.account = account
    }

    private var baseQuery: [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        if KeychainClientRecordStorage.usesDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain] = true
        }
        return query
    }

    func read() throws -> Data? {
        var query = baseQuery
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
        guard let data = result as? Data else { throw KeychainClientRecordStorage.Error.status(errSecDecode) }
        return data
    }

    func write(_ data: Data) throws {
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = baseQuery
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            item.merge(attributes) { $1 }
            if KeychainClientRecordStorage.usesDataProtectionKeychain {
                item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainClientRecordStorage.Error.status(status)
        }
    }
}

/// Keeps the Tailscale credential in a secret store. Nothing here logs the value.
struct TailscaleCredentialVault: Sendable {
    let store: any SecretBytesStore

    init(store: any SecretBytesStore = KeychainSecretBytesStore()) {
        self.store = store
    }

    func load() throws -> TailscaleCredential? {
        guard let data = try store.read(), let text = String(data: data, encoding: .utf8) else { return nil }
        return TailscaleCredential(pasted: text)
    }

    @discardableResult
    func save(pasted text: String) throws -> TailscaleCredential? {
        guard let credential = TailscaleCredential(pasted: text) else { return nil }
        try store.write(Data(credential.stored.utf8))
        return credential
    }

    func remove() throws { try store.delete() }
}

// MARK: - Tailscale API

struct TailscalePolicySnapshot: Equatable, Sendable {
    let data: Data
    /// The `ETag` that Tailscale sent with it, quotes included.
    let etag: String
}

enum TailscaleAPIError: Error, Equatable, LocalizedError, Sendable {
    case rejectedCredential
    case missingPermission
    /// Someone saved the policy after iMCP read it.
    case policyChanged
    case invalidPolicy(String)
    case unexpected(status: Int, message: String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .rejectedCredential:
            "Tailscale did not accept this token. It may have expired or been revoked."
        case .missingPermission:
            "This token cannot read and change your Tailscale access controls. Create one with that permission."
        case .policyChanged:
            "Your Tailscale policy changed while you were looking. Nothing was saved. Try again."
        case .invalidPolicy(let message):
            "Tailscale did not accept the change: \(message)"
        case .unexpected(let status, let message):
            message.isEmpty ? "Tailscale answered with an error (HTTP \(status))." : "Tailscale said: \(message)"
        case .invalidResponse:
            "Tailscale sent an answer that iMCP+ could not read."
        }
    }
}

/// The two calls that iMCP needs. A fake stands in for them in tests.
protocol TailscalePolicyService: Sendable {
    func fetchPolicy() async throws -> TailscalePolicySnapshot
    /// Saves `policy` only if the stored policy still has the `etag` that was read.
    func replacePolicy(_ policy: Data, ifMatch etag: String) async throws
}

/// The Tailscale REST API: `GET` and `POST https://api.tailscale.com/api/v2/tailnet/-/acl`.
/// `-` is the tailnet that the credential belongs to.
struct TailscaleAPIClient: TailscalePolicyService {
    typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let baseURL = URL(string: "https://api.tailscale.com/api/v2")!
    static let policyURL = baseURL.appending(path: "tailnet/-/acl")
    static let oauthTokenURL = baseURL.appending(path: "oauth/token")

    let credential: TailscaleCredential
    let transport: HTTPTransport

    init(
        credential: TailscaleCredential,
        transport: @escaping HTTPTransport = { try await URLSession.shared.data(for: $0) }
    ) {
        self.credential = credential
        self.transport = transport
    }

    func fetchPolicy() async throws -> TailscalePolicySnapshot {
        var request = URLRequest(url: Self.policyURL)
        request.httpMethod = "GET"
        // HuJSON keeps comments. The plain JSON answer would hide them, and iMCP must know.
        request.setValue("application/hujson", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(try await bearer())", forHTTPHeaderField: "Authorization")
        let (data, http) = try await send(request)
        try Self.check(http, data: data)
        guard let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty else {
            throw TailscaleAPIError.invalidResponse
        }
        return TailscalePolicySnapshot(data: data, etag: etag)
    }

    func replacePolicy(_ policy: Data, ifMatch etag: String) async throws {
        var request = URLRequest(url: Self.policyURL)
        request.httpMethod = "POST"
        request.setValue("application/hujson", forHTTPHeaderField: "Content-Type")
        request.setValue(etag, forHTTPHeaderField: "If-Match")
        request.setValue("Bearer \(try await bearer())", forHTTPHeaderField: "Authorization")
        request.httpBody = policy
        let (data, http) = try await send(request)
        try Self.check(http, data: data)
    }

    // MARK: Private

    private func bearer() async throws -> String {
        switch credential {
        case .accessToken(let token): return token
        case .oauthClient(let id, let secret): return try await exchange(id: id, secret: secret)
        }
    }

    /// Trades an OAuth client for a short-lived access token that can edit the policy file.
    private func exchange(id: String, secret: String) async throws -> String {
        var request = URLRequest(url: Self.oauthTokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "client_id", value: id),
            URLQueryItem(name: "client_secret", value: secret),
            URLQueryItem(name: "grant_type", value: "client_credentials"),
            URLQueryItem(name: "scope", value: "policy_file"),
        ]
        request.httpBody = form.percentEncodedQuery.map { Data($0.utf8) }
        let (data, http) = try await send(request)
        if http.statusCode == 400 || http.statusCode == 401 { throw TailscaleAPIError.rejectedCredential }
        try Self.check(http, data: data)
        struct Answer: Decodable { let access_token: String }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data), !answer.access_token.isEmpty else {
            throw TailscaleAPIError.invalidResponse
        }
        return answer.access_token
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw TailscaleAPIError.invalidResponse }
        return (data, http)
    }

    /// Maps a failed answer to a reason. The message is Tailscale's, never the request.
    static func check(_ http: HTTPURLResponse, data: Data) throws {
        guard !(200 ..< 300).contains(http.statusCode) else { return }
        struct Failure: Decodable { let message: String? }
        let message = (try? JSONDecoder().decode(Failure.self, from: data))?.message ?? ""
        switch http.statusCode {
        case 401: throw TailscaleAPIError.rejectedCredential
        case 403: throw TailscaleAPIError.missingPermission
        case 412: throw TailscaleAPIError.policyChanged
        case 400: throw TailscaleAPIError.invalidPolicy(message.isEmpty ? "the policy was not valid" : message)
        default: throw TailscaleAPIError.unexpected(status: http.statusCode, message: message)
        }
    }
}

// MARK: - Controller

/// The "Let iMCP turn this on for me" flow: read the policy, show the change, apply it on a confirmation,
/// then read it back to check.
@MainActor
final class TailscaleAccessController: ObservableObject {
    /// What will change, ready to show.
    struct Plan: Equatable {
        let target: String
        let newPolicy: Data
        let etag: String
        /// One plain line.
        var summary: String { "Allow public addresses for this Mac." }
        var entryText: String { TailscalePolicyEdit.entryText(target: target) }
    }

    enum Phase: Equatable {
        case idle
        case working(String)
        /// Waiting for the person to confirm.
        case review(Plan)
        case done
        /// Nothing to change: the policy already allows it.
        case alreadyAllowed
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasCredential: Bool

    private let vault: TailscaleCredentialVault
    private let makeService: @Sendable (TailscaleCredential) -> any TailscalePolicyService
    private let log = Logger(subsystem: "com.amesconsulting.imcp.mac", category: "tailscale.policy")

    init(
        vault: TailscaleCredentialVault = TailscaleCredentialVault(),
        makeService: @escaping @Sendable (TailscaleCredential) -> any TailscalePolicyService = {
            TailscaleAPIClient(credential: $0)
        }
    ) {
        self.vault = vault
        self.makeService = makeService
        self.hasCredential = ((try? vault.load()) ?? nil) != nil
    }

    /// Saves what the person pasted, then reads the policy and shows the change.
    func useCredential(_ pasted: String, target: String) async {
        do {
            guard try vault.save(pasted: pasted) != nil else {
                phase = .failed("Paste a Tailscale access token first.")
                return
            }
            hasCredential = true
        } catch {
            phase = .failed("iMCP could not save the token in the Keychain.")
            return
        }
        await prepare(target: target)
    }

    /// Reads the policy and works out the change. Nothing is written.
    func prepare(target: String) async {
        guard let credential = try? vault.load() else {
            hasCredential = false
            phase = .failed("Paste a Tailscale access token first.")
            return
        }
        phase = .working("Reading your Tailscale policy…")
        do {
            let snapshot = try await makeService(credential).fetchPolicy()
            switch try TailscalePolicyEdit.apply(to: snapshot.data, target: target) {
            case .alreadyAllowed: phase = .alreadyAllowed
            case .updated(let data): phase = .review(Plan(target: target, newPolicy: data, etag: snapshot.etag))
            }
        } catch {
            fail(error)
        }
    }

    /// Writes the reviewed change, then reads the policy again to confirm it took.
    func confirm() async {
        guard case .review(let plan) = phase else { return }
        guard let credential = try? vault.load() else {
            hasCredential = false
            phase = .failed("Could not read your Tailscale access token from the Keychain.")
            return
        }
        phase = .working("Saving…")
        let service = makeService(credential)
        do {
            try await service.replacePolicy(plan.newPolicy, ifMatch: plan.etag)
            let again = try await service.fetchPolicy()
            guard TailscalePolicyEdit.allows(policy: again.data, target: plan.target) else {
                phase = .failed("Tailscale saved the policy but the change is not in it. Check the Tailscale page.")
                return
            }
            phase = .done
        } catch {
            fail(error)
        }
    }

    func cancelReview() { phase = .idle }

    func removeCredential() {
        try? vault.remove()
        hasCredential = false
        phase = .idle
    }

    private func fail(_ error: Error) {
        // The reason is Tailscale's or ours. The credential is never part of it.
        log.error("Tailscale policy step failed: \(error.localizedDescription, privacy: .public)")
        phase = .failed(error.localizedDescription)
    }
}
