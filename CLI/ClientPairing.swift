import CryptoKit
import Darwin
import Foundation
import Security

// Fork-only: pairing replaces upstream's "Add a Credential" window.
// `imcp-server` keeps its own credential and offers it with a six-digit code,
// so the person compares two codes instead of copying a secret into the client's settings.

/// A six-digit code that a person compares on two screens.
enum ConfirmationCode {
    static let digitCount = 6

    /// The largest multiple of 1,000,000 that fits in a `UInt32`.
    /// Larger random values are redrawn, so every code is equally likely.
    private static let unbiasedLimit: UInt32 = 4_294_000_000

    /// Returns six random digits.
    static func random() -> String {
        var value: UInt32 = 0
        repeat {
            let status = withUnsafeMutableBytes(of: &value) {
                SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
            }
            precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        } while value >= unbiasedLimit
        return digits(value)
    }

    /// Returns the last six decimal digits of `value`, with leading zeros.
    static func digits(_ value: UInt32) -> String {
        let number = String(value % 1_000_000)
        return String(repeating: "0", count: digitCount - number.count) + number
    }

    /// Whether `code` is exactly six ASCII digits.
    static func isWellFormed(_ code: String) -> Bool {
        code.utf8.count == digitCount && code.utf8.allSatisfy { (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }
    }

    /// The code with a space in the middle, which is easier to compare: "123 456".
    static func grouped(_ code: String) -> String {
        guard isWellFormed(code) else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }
}

/// What `imcp-server` sends so that one approval can pair it with iMCP.
///
/// The code derives from the credential that `imcp-server` presents, a random nonce, and the time,
/// so only a process that holds the credential can make an offer whose code checks out.
/// Each connection gets a new nonce, and so a new code.
/// iMCP accepts an offer once, and only while it's fresh.
struct PairingOffer: Codable, Equatable, Sendable {
    /// How long an offer stays valid after `imcp-server` makes it.
    ///
    /// It covers the approval window, which expires after two minutes,
    /// plus the moments before the client sends `initialize`.
    static let lifetime: TimeInterval = 150

    /// How far ahead of iMCP's clock an offer's time can be.
    static let allowedClockSkew: TimeInterval = 5

    static let nonceByteCount = 16

    /// A random value, base64url-encoded without padding.
    var nonce: String
    /// When `imcp-server` made the offer, in milliseconds since 1970.
    var issuedAt: Int64
    /// The six-digit code that `imcp-server` shows.
    var code: String

    /// Why iMCP refused an offer. Every failure leaves the client unpaired.
    enum Failure: Swift.Error, Equatable, CustomStringConvertible {
        /// The offer, or the credential it's for, isn't in the expected format.
        case malformed
        /// The code doesn't match the credential, nonce, and time.
        case mismatch
        /// The offer is too old, or from too far in the future.
        case expired
        /// iMCP already accepted an offer with this nonce.
        case replayed

        var description: String {
            switch self {
            case .malformed: "the pairing offer isn't valid"
            case .mismatch: "the pairing code doesn't match"
            case .expired: "the pairing code expired"
            case .replayed: "the pairing code was already used"
            }
        }
    }

    /// Makes an offer for `credential` with a new nonce.
    static func make(credential: String, now: Date = Date()) -> PairingOffer {
        var bytes = [UInt8](repeating: 0, count: nonceByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        let nonce = PairingEncoding.base64URL(Data(bytes))
        let issuedAt = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        return PairingOffer(
            nonce: nonce,
            issuedAt: issuedAt,
            code: code(credential: credential, nonce: nonce, issuedAt: issuedAt)
        )
    }

    /// Returns the code for an offer, from an HMAC-SHA256 keyed with the credential,
    /// truncated to six digits as in HOTP (RFC 4226).
    static func code(credential: String, nonce: String, issuedAt: Int64) -> String {
        let key = SymmetricKey(data: Data(credential.utf8))
        let message = Data("imcp-pairing-v1\n\(nonce)\n\(issuedAt)".utf8)
        let mac = Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
        let offset = Int(mac[mac.count - 1] & 0x0f)
        let value =
            UInt32(mac[offset] & 0x7f) << 24
            | UInt32(mac[offset + 1]) << 16
            | UInt32(mac[offset + 2]) << 8
            | UInt32(mac[offset + 3])
        return ConfirmationCode.digits(value)
    }

    /// When the offer stops being valid.
    var expiresAt: Date {
        Date(timeIntervalSince1970: Double(issuedAt) / 1000 + Self.lifetime)
    }

    /// Checks the offer against the credential that came with it, and returns its code.
    ///
    /// This doesn't check that the offer is new; ``PairingLedger`` does.
    func verify(credential: String, now: Date) throws(Failure) -> String {
        guard PairingEncoding.base64URLDecoded(nonce)?.count == Self.nonceByteCount,
            ConfirmationCode.isWellFormed(code),
            !credential.isEmpty
        else { throw .malformed }
        guard Self.code(credential: credential, nonce: nonce, issuedAt: issuedAt) == code else {
            throw .mismatch
        }
        let issued = Double(issuedAt) / 1000
        let current = now.timeIntervalSince1970
        guard current >= issued - Self.allowedClockSkew, current <= issued + Self.lifetime else {
            throw .expired
        }
        return code
    }
}

/// The nonces of the offers that iMCP accepted, so that each offer works once.
struct PairingLedger: Equatable {
    private(set) var used: [String: Date] = [:]

    /// Records that iMCP accepted `offer`,
    /// or returns `false` if it accepted an offer with the same nonce before.
    mutating func claim(_ offer: PairingOffer, now: Date) -> Bool {
        // An expired offer fails verification anyway, so its nonce can be forgotten.
        used = used.filter { $0.value >= now }
        guard used[offer.nonce] == nil else { return false }
        used[offer.nonce] = offer.expiresAt
        return true
    }
}

/// The credential that `imcp-server` keeps for each client app, in a file only the person can read.
///
/// The person never sees or copies it.
/// iMCP stores only its hash, after the person allows the client and chooses to always allow it.
struct PairingCredentialFile {
    /// The folder that holds one file per client.
    let directory: URL

    /// `~/Library/Application Support/imcp-server/clients`.
    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/imcp-server/clients", isDirectory: true)
    }

    static let credentialPrefix = "imcp_"
    static let credentialByteCount = 32

    /// Returns a new credential in the format that iMCP's `ClientCredential` reads: 256 random bits.
    static func generateCredential() -> String {
        var bytes = [UInt8](repeating: 0, count: credentialByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return credentialPrefix + PairingEncoding.base64URL(Data(bytes))
    }

    static func isWellFormed(_ credential: String) -> Bool {
        credential.hasPrefix(credentialPrefix)
            && PairingEncoding.base64URLDecoded(String(credential.dropFirst(credentialPrefix.count)))?.count
                == credentialByteCount
    }

    /// The file name for a client: its signing identifier, or `default` for a client without one.
    static func fileName(forClient identifier: String?) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        let safe = String((identifier ?? "").filter { allowed.contains($0) }.prefix(100))
        let name = safe.isEmpty || safe.allSatisfy({ $0 == "." }) ? "default" : safe
        return name + ".credential"
    }

    enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case posix(call: String, code: Int32)

        var description: String {
            switch self {
            case .posix(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    /// Returns the client's credential, and makes one the first time.
    ///
    /// A file that isn't a regular file owned by the person, readable only by them,
    /// and holding a credential, is replaced.
    func credential(forClient identifier: String?) throws -> String {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let path = directory.appendingPathComponent(Self.fileName(forClient: identifier)).path
        // Two copies of `imcp-server` can start at once, so the loser of the race reads the winner's file.
        for _ in 0 ..< 2 {
            if let existing = Self.read(path) { return existing }
            let credential = Self.generateCredential()
            if try Self.create(path, contents: credential) { return credential }
        }
        throw Error.posix(call: "link", code: EEXIST)
    }

    /// Reads a credential from a file that only the person can read, or returns `nil`.
    static func read(_ path: String) -> String? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
            status.st_mode & S_IFMT == S_IFREG,
            status.st_uid == getuid(),
            status.st_mode & 0o077 == 0,
            status.st_size > 0, status.st_size <= 256
        else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(status.st_size))
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        guard count == buffer.count else { return nil }
        let credential = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return isWellFormed(credential) ? credential : nil
    }

    /// Writes `contents` to a new file at `path` that only the person can read.
    ///
    /// - Returns: `false` if another process created a valid file at `path` first.
    private static func create(_ path: String, contents: String) throws -> Bool {
        let temporary = "\(path).\(UUID().uuidString).tmp"
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Error.posix(call: "open", code: errno) }
        defer { unlink(temporary) }
        let bytes = Array((contents + "\n").utf8)
        let written = write(descriptor, bytes, bytes.count)
        let writeError = errno
        close(descriptor)
        guard written == bytes.count else { throw Error.posix(call: "write", code: writeError) }

        // `link` refuses to replace a file, unlike `rename`.
        if link(temporary, path) == 0 { return true }
        guard errno == EEXIST else { throw Error.posix(call: "link", code: errno) }
        if read(path) != nil { return false }
        // The file in the way isn't a valid credential file, so replace it.
        guard unlink(path) == 0 || errno == ENOENT else { throw Error.posix(call: "unlink", code: errno) }
        guard link(temporary, path) == 0 else {
            if errno == EEXIST { return false }
            throw Error.posix(call: "link", code: errno)
        }
        return true
    }
}

enum PairingEncoding {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecoded(_ string: String) -> Data? {
        guard !string.isEmpty,
            string.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        var base64 = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

/// The name under which `imcp-server` keeps a client's credential.
///
/// A client signed by a team keeps its signing identifier, which survives updates.
/// An unsigned or ad hoc signed client is often an interpreter that many clients share, such as Python or Node,
/// and an ad hoc identifier can end in the code hash, which changes with every update.
/// For those, the key is the identifier without that hash, plus a hash of the script the interpreter runs,
/// so two scripts don't share one credential and an interpreter update keeps the pairing.
enum PairingClientKey {
    /// Returns the key, or `nil` if nothing identifies the client well enough to keep a credential for it.
    ///
    /// - Parameters:
    ///   - identifier: The client's signing identifier.
    ///   - team: The client's team identifier, or `nil` for ad hoc and Apple platform code.
    ///   - commandLine: The client's arguments, starting with the command it was run as,
    ///     or `nil` if they can't be read.
    static func key(identifier: String?, team: String?, commandLine: [String]?) -> String? {
        if let identifier, !identifier.isEmpty, team != nil {
            return identifier
        }
        // Fail closed: without its command line, an unsigned client could share another's credential.
        guard let commandLine, let command = commandLine.first else { return nil }
        guard let stem = stem(identifier: identifier, command: command) else { return nil }
        guard let script = commandLine.dropFirst().first(where: { !$0.hasPrefix("-") && !$0.isEmpty }) else {
            return stem
        }
        let digest = SHA256.hash(data: Data(script.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(stem).\(digest)"
    }

    /// The identifier without an ad hoc code hash suffix, or else the command's name without a version.
    static func stem(identifier: String?, command: String) -> String? {
        if let identifier, !identifier.isEmpty {
            // An ad hoc signature without an identifier gets "<name>-<40 hexadecimal digits>".
            let parts = identifier.split(separator: "-")
            if parts.count > 1, let last = parts.last, last.count == 40, last.allSatisfy(\.isHexDigit) {
                return parts.dropLast().joined(separator: "-")
            }
            return identifier
        }
        let name = (command as NSString).lastPathComponent
        let stem = name.trimmingCharacters(in: CharacterSet(charactersIn: "0123456789."))
        return stem.isEmpty ? nil : stem
    }
}

/// Reads another process's command line, which `imcp-server` can do for the person's own processes.
enum ProcessCommandLine {
    /// Returns the arguments of `pid`, starting with the command it was run as, or `nil`.
    ///
    /// The arguments can hold anything, so callers only hash them and never log them.
    static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        // The buffer holds the argument count, the executable's path, padding, then the arguments.
        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < count, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start ..< index], as: UTF8.self))
            index += 1
        }
        return arguments.count == count && count > 0 ? arguments : nil
    }
}

/// Runs an action once, after a delay, unless it's cancelled first.
///
/// `imcp-server` uses it to print the pairing code only when iMCP doesn't answer the client at once,
/// which is when iMCP may be showing the approval window.
/// The window keeps Allow off for its first second, so a delay under a second prints the code in time.
final class DelayedNotice: @unchecked Sendable {
    private let delay: Duration
    private let action: @Sendable () -> Void
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var isFinished = false

    init(delay: Duration, action: @escaping @Sendable () -> Void) {
        self.delay = delay
        self.action = action
    }

    /// Starts the delay the first time it's called.
    func arm() {
        lock.withLock {
            guard !isFinished, task == nil else { return }
            task = Task { [delay] in
                guard (try? await Task.sleep(for: delay)) != nil else { return }
                self.fire()
            }
        }
    }

    /// Makes sure the action never runs.
    func cancel() {
        lock.withLock {
            isFinished = true
            task?.cancel()
        }
    }

    private func fire() {
        let shouldRun = lock.withLock {
            guard !isFinished else { return false }
            isFinished = true
            return true
        }
        if shouldRun { action() }
    }
}
