import Foundation
import SQLite3
import os

/// Shared C-API helpers for SQLite readers across services and mobile storage.
enum SQLiteHelpers {
    /// `SQLITE_TRANSIENT` destructor asking SQLite to copy bound text/blob bytes immediately.
    static let transient: sqlite3_destructor_type = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func string(_ statement: OpaquePointer?, at column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
            let pointer = sqlite3_column_text(statement, column)
        else { return nil }
        return String(cString: pointer)
    }

    static func int64(_ statement: OpaquePointer?, at column: Int32) -> Int64? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, column)
    }

    static func double(_ statement: OpaquePointer?, at column: Int32) -> Double? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(statement, column)
    }

    static func blob(_ statement: OpaquePointer?, at column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: count)
    }
}

extension FileManager {
    /// The user's home folder, read from the password database.
    ///
    /// In the App Sandbox,
    /// `NSHomeDirectory()` and `homeDirectoryForCurrentUser` return the app's container,
    /// and the home folder is not always `/Users/<name>`:
    /// it can be moved, for example to another volume.
    static let userHomeDirectoryURL = URL(
        fileURLWithPath: getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) } ?? "/Users/\(NSUserName())",
        isDirectory: true
    )
}

extension String {
    /// Whether a name comes before another in the order that Finder uses,
    /// which is the order of `localizedStandardCompare(_:)`.
    ///
    /// When the names compare as equal,
    /// the tie-breakers decide the order with `<`,
    /// so give each item a tie-breaker that doesn't change between launches,
    /// such as its identifier.
    static func localizedStandardPrecedes(
        _ lhs: (name: String, tieBreaker: String),
        _ rhs: (name: String, tieBreaker: String)
    ) -> Bool {
        switch lhs.name.localizedStandardCompare(rhs.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs.tieBreaker < rhs.tieBreaker
        }
    }
}

extension Sequence {
    /// Returns the elements in the order that Finder uses for their names.
    ///
    /// See ``Swift/String/localizedStandardPrecedes(_:_:)``.
    func sorted(
        byLocalizedName name: (Element) -> String,
        tieBreaker: (Element) -> String
    ) -> [Element] {
        sorted {
            String.localizedStandardPrecedes(
                (name: name($0), tieBreaker: tieBreaker($0)),
                (name: name($1), tieBreaker: tieBreaker($1))
            )
        }
    }
}

extension ISO8601DateFormatter {
    /// Attempts to parse a date string using common ISO 8601 variants,
    /// falling back to local-time parsing when no timezone is present.
    /// - Parameters:
    ///   - dateString: The string representation of the date.
    /// - Returns: A `Date` object if parsing is successful with any format, otherwise `nil`.
    static func lenientDate(fromISO8601String dateString: String) -> Date? {
        let formatter = ISO8601DateFormatter()

        let optionsToTry: [ISO8601DateFormatter.Options] = [
            // `yyyy-MM-dd'T'HH:mm:ss.SSSZ`, `yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ`
            [.withInternetDateTime, .withFractionalSeconds],

            // `yyyy-MM-dd'T'HH:mm:ssZ`, `yyyy-MM-dd'T'HH:mm:ssZZZZZ`
            [.withInternetDateTime],

            // `yyyy-MM-dd'T'HH:mm:ss.SSS` (no timezone)
            [.withFullDate, .withFullTime, .withFractionalSeconds],

            // `yyyy-MM-dd'T'HH:mm:ss` (no timezone)
            [.withFullDate, .withFullTime],

            // `yyyy-MM-dd HH:mm:ss.SSSZZZZZ`
            [.withFullDate, .withFullTime, .withSpaceBetweenDateAndTime, .withFractionalSeconds],

            // `yyyy-MM-dd HH:mm:ssZZZZZ`
            [.withFullDate, .withFullTime, .withSpaceBetweenDateAndTime],
        ]

        for options in optionsToTry {
            formatter.formatOptions = options
            if let date = formatter.date(from: dateString) {
                return date
            }
        }

        // If the string already includes a timezone suffix on a *time* component,
        // don't guess with local-time parsing. We must NOT run this check on a
        // bare `yyyy-MM-dd` because the trailing `-DD` would match the
        // `[+-]\d{2}` branch of this regex and falsely classify the day as a
        // timezone offset, causing the parser to bail before trying the
        // `yyyy-MM-dd` fallback below.
        let hasTimeZoneInfo =
            dateString.count > 10
            && dateString.range(
                of: #"([Zz]|[+-]\d{2}(:?\d{2})?)$"#,
                options: .regularExpression
            ) != nil
        guard !hasTimeZoneInfo else {
            return dateWithoutSeconds(from: dateString)
        }

        // Fall back to local-time parsing for timezone-less inputs.
        let fallbackFormats = [
            "yyyy-MM-dd'T'HH:mm:ss.SSS",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss.SSS",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd",
        ]

        let fallbackFormatter = DateFormatter()
        fallbackFormatter.locale = Locale(identifier: "en_US_POSIX")
        fallbackFormatter.timeZone = TimeZone.current

        for format in fallbackFormats {
            fallbackFormatter.dateFormat = format
            if let date = fallbackFormatter.date(from: dateString) {
                return date
            }
        }

        return dateWithoutSeconds(from: dateString)
    }

    /// Parses `yyyy-MM-dd'T'HH:mm` or `yyyy-MM-dd HH:mm`,
    /// in local time or with `Z` or a numeric offset.
    ///
    /// `ISO8601DateFormatter` can't parse these strings with a `:00` added,
    /// because with a time zone it reads February 30 as March 2,
    /// and an offset that's out of range as local time.
    private static func dateWithoutSeconds(from dateString: String) -> Date? {
        let pattern =
            #/([0-9]{4}-[0-9]{2}-[0-9]{2})[T ]([0-9]{2}:[0-9]{2})(?:\x20?(?:([Zz])|([+-])([0-9]{2})(?::?([0-9]{2}))?))?/#
        guard let match = dateString.wholeMatch(of: pattern) else { return nil }
        let (_, day, time, utc, sign, hours, minutes) = match.output

        var offset: TimeInterval = 0
        if let sign, let hours = hours.flatMap({ Int($0) }) {
            let minutes = minutes.flatMap { Int($0) } ?? 0
            guard hours < 24, minutes < 60 else { return nil }
            offset = TimeInterval((sign == "-" ? -1 : 1) * (hours * 60 + minutes) * 60)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc == nil && sign == nil ? .current : .gmt
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: "\(day) \(time)")?.addingTimeInterval(-offset)
    }

    /// Attempts to parse a date string using common ISO 8601 variants,
    /// falling back to local-time parsing when no timezone is present.
    /// - Parameters:
    ///   - dateString: The string representation of the date.
    /// - Returns: A tuple containing the `Date` object and a boolean indicating if the date is date-only.
    static func parsedLenientISO8601Date(
        fromISO8601String dateString: String
    ) -> (date: Date, isDateOnly: Bool)? {
        let isDateOnly = isDateOnlyISO8601String(dateString)
        guard let date = lenientDate(fromISO8601String: dateString) else {
            return nil
        }
        return (date, isDateOnly)
    }

    /// Checks if a date string is a date-only ISO 8601 string.
    /// - Parameters:
    ///   - dateString: The string representation of the date.
    /// - Returns: A boolean indicating if the date is date-only.
    static func isDateOnlyISO8601String(_ dateString: String) -> Bool {
        dateString.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }
}

extension Calendar {
    /// Normalizes a start date to ensure it is a date-only date.
    /// - Parameters:
    ///   - date: The date to normalize.
    ///   - isDateOnly: A boolean indicating if the date is date-only.
    /// - Returns: The normalized date.
    func normalizedStartDate(from date: Date, isDateOnly: Bool) -> Date {
        isDateOnly ? startOfDay(for: date) : date
    }

    /// Normalizes an end date to ensure it is a date-only date.
    /// - Parameters:
    ///   - date: The date to normalize.
    ///   - isDateOnly: A boolean indicating if the date is date-only.
    /// - Returns: The normalized date.
    func normalizedEndDate(from date: Date, isDateOnly: Bool) -> Date {
        guard isDateOnly else { return date }
        let startOfDay = startOfDay(for: date)
        return self.date(byAdding: .day, value: 1, to: startOfDay) ?? startOfDay
    }
}

#if os(macOS)
    extension NSAppleScript {
        /// An AppleScript compilation or execution error.
        struct ExecutionError: Error, Equatable, Sendable {
            /// The AppleScript error number, such as -1743 when the user has not allowed
            /// iMCP to send Apple events to the target app.
            let number: Int?
            let message: String

            init(number: Int?, message: String) {
                self.number = number
                self.message = message
            }

            init(errorInfo: NSDictionary?) {
                number = (errorInfo?[NSAppleScript.errorNumber] as? NSNumber)?.intValue
                message =
                    errorInfo?[NSAppleScript.errorMessage] as? String
                    ?? errorInfo.map { String(describing: $0) }
                    ?? "unknown error"
            }
        }

        /// Creates and runs each script in one block, off the main thread.
        /// Script objects are not shared between queue blocks.
        /// Tests hold this queue to keep a script waiting.
        static let executionQueue = DispatchQueue(label: "me.mattt.iMCP.AppleScript")

        /// A call to a handler that a script defines, with its arguments.
        ///
        /// Values passed this way reach the script as Apple event descriptors,
        /// never as source text,
        /// so no value can change what the script does,
        /// whatever characters it contains.
        /// Prefer this to building a script from a template that interpolates a value.
        struct Subroutine: Equatable, Sendable {
            /// An argument of a handler.
            enum Parameter: Equatable, Sendable {
                case string(String)
                case boolean(Bool)
                /// A list of strings, as an AppleScript list.
                case strings([String])
                /// An enumerator of a scripting dictionary, by its four-character code.
                case enumCode(FourCharCode)
                /// A file, as a file URL (`«class furl»`, what `POSIX file` gives in a script).
                case file(URL)
            }

            /// The handler's name, as the script declares it.
            let name: String
            let parameters: [Parameter]

            init(_ name: String, _ parameters: [Parameter]) {
                self.name = name
                self.parameters = parameters
            }

            /// The Apple event that makes a script run the handler,
            /// as `osascript` sends one for a script's `on <name>` handler.
            func event() -> NSAppleEventDescriptor {
                // The four-character codes of the AppleScript suite:
                // `kASAppleScriptSuite`, `kASSubroutineEvent`, `keyASSubroutineName`.
                let event = NSAppleEventDescriptor(
                    eventClass: 0x6173_6372,  // 'ascr'
                    eventID: 0x7073_6272,  // 'psbr'
                    targetDescriptor: .currentProcess(),
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID)
                )
                // AppleScript looks up handlers by their lowercased names.
                event.setParam(
                    NSAppleEventDescriptor(string: name.lowercased()),
                    forKeyword: 0x736E_616D  // 'snam'
                )
                let arguments = NSAppleEventDescriptor.list()
                for (index, parameter) in parameters.enumerated() {
                    arguments.insert(parameter.descriptor, at: index + 1)
                }
                event.setParam(arguments, forKeyword: AEKeyword(keyDirectObject))
                return event
            }
        }

        /// Compiles `source` and runs it on a serial queue, off the main thread.
        ///
        /// A task cancelled before its script starts runs nothing:
        /// cancellation is checked before the script is queued
        /// and again on the queue, after compiling and before any Apple event is sent.
        /// A script that has started runs to the end.
        ///
        /// `beforeSending` runs on the queue after that last check,
        /// immediately before the script runs;
        /// when it throws, the script doesn't run and its error is rethrown.
        ///
        /// - Parameters:
        ///   - source: The script's source. Pass a fixed script, not one built from untrusted text.
        ///   - subroutine: A handler of the script to run in place of the script's own `run` handler.
        ///   - beforeSending: A check that runs right before the script, on the queue.
        /// - Returns: The result of the script.
        /// - Throws: ``ExecutionError`` when the script does not compile or fails,
        ///   `CancellationError` when the task is cancelled before the script starts,
        ///   or the error from `beforeSending`.
        static func execute(
            _ source: String,
            calling subroutine: Subroutine? = nil,
            beforeSending: @escaping @Sendable () throws -> Void = {}
        ) async throws -> NSAppleEventDescriptor {
            try Task.checkCancellation()
            let isCancelled = OSAllocatedUnfairLock(initialState: false)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    executionQueue.async {
                        if isCancelled.withLock({ $0 }) {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        guard let script = NSAppleScript(source: source) else {
                            continuation.resume(
                                throwing: ExecutionError(number: nil, message: "the script could not be loaded")
                            )
                            return
                        }
                        var errorInfo: NSDictionary?
                        guard script.compileAndReturnError(&errorInfo) else {
                            continuation.resume(throwing: ExecutionError(errorInfo: errorInfo))
                            return
                        }
                        errorInfo = nil
                        // The last point before an Apple event can be sent.
                        if isCancelled.withLock({ $0 }) {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        do {
                            try beforeSending()
                        } catch {
                            continuation.resume(throwing: error)
                            return
                        }
                        // The hook may have run for a while: a task cancelled
                        // during it must not start the script.
                        if isCancelled.withLock({ $0 }) {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        let result =
                            if let subroutine {
                                script.executeAppleEvent(subroutine.event(), error: &errorInfo)
                            } else {
                                script.executeAndReturnError(&errorInfo)
                            }
                        if errorInfo != nil {
                            continuation.resume(throwing: ExecutionError(errorInfo: errorInfo))
                        } else {
                            continuation.resume(returning: result)
                        }
                    }
                }
            } onCancel: {
                isCancelled.withLock { $0 = true }
            }
        }
    }

    extension NSAppleScript.Subroutine.Parameter {
        fileprivate var descriptor: NSAppleEventDescriptor {
            switch self {
            case .string(let value):
                return NSAppleEventDescriptor(string: value)
            case .boolean(let value):
                return NSAppleEventDescriptor(boolean: value)
            case .strings(let values):
                let list = NSAppleEventDescriptor.list()
                for (index, value) in values.enumerated() {
                    list.insert(NSAppleEventDescriptor(string: value), at: index + 1)
                }
                return list
            case .enumCode(let code):
                return NSAppleEventDescriptor(enumCode: code)
            case .file(let url):
                return NSAppleEventDescriptor(fileURL: url)
            }
        }
    }

    /// Runs a JSON-encoded Objective-C private-framework bridge request (`perform:`) on a dispatch queue
    /// with cancellation support, a watchdog timeout, and prompt autoreleasepool draining so bridged
    /// `NSString` buffers are copied before the pool drains.
    enum PrivateBridgeRunner {
        static func perform(
            className: String,
            json: String,
            queue: DispatchQueue,
            timeout: Duration = .seconds(120),
            missingError: @Sendable () -> any Error,
            timeoutError: @escaping @Sendable () -> any Error
        ) async throws -> String {
            guard let bridge = NSClassFromString(className) as AnyObject? else {
                throw missingError()
            }
            let holder = ResumeHolder()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let box = ResumeBox(continuation)
                    guard holder.store(box) else {
                        box.resume(throwing: CancellationError())
                        return
                    }
                    let watchdog = Task {
                        try? await Task.sleep(for: timeout)
                        box.resume(throwing: timeoutError())
                    }
                    box.setWatchdog(watchdog)
                    queue.async {
                        // perform: returns an alloc-init string which the Swift perform wrapper autoreleases
                        // into the active pool: copy UTF-8 bytes out before draining so no bridged Swift
                        // string can dangle past pool teardown.
                        let reply: String = autoreleasepool {
                            let unmanaged = bridge.perform(Selector(("perform:")), with: json)
                            return (unmanaged?.takeUnretainedValue() as? NSString)
                                .flatMap { $0.utf8String }
                                .map { String(cString: $0) } ?? ""
                        }
                        box.resume(returning: reply)
                    }
                }
            } onCancel: {
                holder.cancel()?.resume(throwing: CancellationError())
            }
        }

        private final class ResumeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<String, Error>?
            private var watchdog: Task<Void, Never>?

            init(_ continuation: CheckedContinuation<String, Error>) {
                self.continuation = continuation
            }

            func setWatchdog(_ task: Task<Void, Never>) {
                lock.lock()
                let alreadyDone = continuation == nil
                if !alreadyDone { watchdog = task }
                lock.unlock()
                if alreadyDone { task.cancel() }
            }

            func resume(returning value: String) { take()?.resume(returning: value) }

            func resume(throwing error: Error) { take()?.resume(throwing: error) }

            private func take() -> CheckedContinuation<String, Error>? {
                lock.lock()
                let taken = continuation
                let task = watchdog
                continuation = nil
                watchdog = nil
                lock.unlock()
                task?.cancel()
                return taken
            }
        }

        private final class ResumeHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: ResumeBox?
            private var cancelled = false

            func store(_ box: ResumeBox) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if cancelled { return false }
                stored = box
                return true
            }

            func cancel() -> ResumeBox? {
                lock.lock()
                defer { lock.unlock() }
                cancelled = true
                return stored
            }
        }
    }
#endif
