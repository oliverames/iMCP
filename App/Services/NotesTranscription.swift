import AVFoundation
import Foundation
import MCP
import Speech

/// Live transcription of a note's audio attachments with Apple's Speech framework, on this Mac.
///
/// This is the live half of the Notes engine's `notes_transcribe` tool (`notes_stored_transcript` is its
/// stored half): where Notes has not made a transcript, the recording's own file is transcribed here.
/// Behavior follows the engine helper's documented contract — SpeechAnalyzer with a SpeechTranscriber
/// (`.transcription` preset) on macOS 26, an SFSpeechRecognizer fallback before it, a per-recording time
/// budget of 8× its duration plus 30 seconds clamped to 60–600 seconds, and the helper's error codes
/// (`asset_unavailable`, `file_not_found`, `unsupported_audio`, `transcription_failed`, plus the CLI's
/// `transcription_timeout`). No code from the engine helper is used.
///
/// Speech Recognition permission is only ever read, never requested: a tool call must not prompt modally
/// (the same rule the database-access alert follows), so an undecided or refused grant is a precise
/// refusal that tells the person where to grant it.
enum NotesTranscription {
    /// An error with a stable code, in the engine helper's vocabulary where it maps.
    struct Failure: LocalizedError, Equatable, Sendable {
        let code: String
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: - Permission

    /// The Speech Recognition grant as this process holds it, without asking for it.
    enum Authorization: Equatable, Sendable {
        case authorized
        case notDetermined
        case denied
        case restricted
    }

    /// The grant as it stands now. Reading the status shows no prompt.
    static func liveAuthorization() -> Authorization {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        default: return .denied
        }
    }

    /// The refusal for a grant that is not authorized, or nil when transcription may run. Never a prompt:
    /// the person grants Speech Recognition to iMCP+ in System Settings (or the permissions flow in
    /// iMCP+ Settings), and `notes_stored_transcript` needs no grant at all.
    static func authorizationFailure(_ authorization: Authorization) -> Failure? {
        switch authorization {
        case .authorized:
            return nil
        case .notDetermined:
            return Failure(
                code: "speech_recognition_not_determined",
                message:
                    "Speech Recognition has not been decided for iMCP+, so live transcription cannot run. iMCP+ does not ask during a tool call: grant Speech Recognition to iMCP+ in System Settings > Privacy & Security > Speech Recognition (or through iMCP+ Settings), then try again. For transcripts Notes already stored, use notes_stored_transcript, which needs no grant."
            )
        case .denied, .restricted:
            return Failure(
                code: "speech_recognition_not_authorized",
                message:
                    "Speech Recognition is not authorized for iMCP+, so live transcription cannot run. Turn it on for iMCP+ in System Settings > Privacy & Security > Speech Recognition (or through iMCP+ Settings), then try again. For transcripts Notes already stored, use notes_stored_transcript, which needs no grant."
            )
        }
    }

    // MARK: - Locale and time budget

    /// The engine's `--locale` default.
    static let defaultLocale = "en-US"

    /// A BCP-47-ish language tag (the forms Speech locales take), or the default when none was given.
    /// Underscores are read as hyphens, as the Notes engine's helper took the tag into
    /// `Locale(identifier:)` unchecked, where `en_US` names the same locale as `en-US`.
    static func validatedLocale(_ raw: String?) throws -> String {
        guard let raw else { return defaultLocale }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-")
        guard !text.isEmpty else { return defaultLocale }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        let valid =
            text.count <= 35
            && parts.allSatisfy({ part in
                (2 ... 8).contains(part.count) && part.allSatisfy { $0.isASCII && $0.isLetter || $0.isNumber }
            })
            && (2 ... 3).contains(parts.first?.count ?? 0)
            && parts.first?.allSatisfy({ $0.isASCII && $0.isLetter }) == true
        guard valid else {
            throw Failure(code: "invalid_locale", message: "locale must be a language tag such as en-US or it-IT.")
        }
        return text
    }

    /// How long one recording may take: 8× its duration plus 30 seconds, clamped to 60–600 seconds (the
    /// engine helper's budget; 600 is also the engine CLI's per-recording process timeout). An unknown
    /// duration gets the full 600.
    static func timeoutSeconds(forDuration duration: Double?) -> Double {
        guard let duration, duration.isFinite, duration > 0 else { return 600 }
        return min(600, max(60, duration * 8 + 30))
    }

    // MARK: - One recording at a time

    /// One audio attachment to transcribe: its identifier, and its file when one is on this Mac.
    struct AttachmentInput: Equatable, Sendable {
        var identifier: String
        var fileURL: URL?
    }

    /// What the transcriber produced for one recording.
    struct Output: Equatable, Sendable {
        var transcript: String
        var duration: Double?
    }

    /// Runs speech recognition on one audio file. `LiveTranscriber` is the Speech framework; tests use a
    /// stand-in, so no real recognition runs there.
    protocol Transcriber: Sendable {
        func transcribe(fileURL: URL, locale: String) async throws -> Output
    }

    /// One recording's result, in the engine's per-attachment shape.
    struct AttachmentResult: Equatable, Sendable {
        var attachment: String
        var status: String
        var transcript: String?
        var locale: String?
        var duration: Double?
        var code: String?
        var message: String?

        static func ok(attachment: String, transcript: String, locale: String, duration: Double?) -> AttachmentResult {
            AttachmentResult(
                attachment: attachment,
                status: "ok",
                transcript: transcript,
                locale: locale,
                duration: duration
            )
        }

        static func error(attachment: String, code: String, message: String) -> AttachmentResult {
            AttachmentResult(attachment: attachment, status: "error", code: code, message: message)
        }

        /// The result as clients see it.
        var value: Value {
            var object: [String: Value] = ["attachment": .string(attachment), "status": .string(status)]
            if let transcript { object["transcript"] = .string(transcript) }
            if let locale { object["locale"] = .string(locale) }
            if let duration { object["duration"] = .double(duration) }
            if let code { object["code"] = .string(code) }
            if let message { object["message"] = .string(message) }
            return .object(object)
        }
    }

    /// The engine's top-level status: ok when every recording did, partial when some did, error when none.
    static func overallStatus(_ results: [AttachmentResult]) -> String {
        let succeeded = results.filter { $0.status == "ok" }.count
        if succeeded == results.count { return "ok" }
        return succeeded > 0 ? "partial" : "error"
    }

    /// The seconds of audio in a file, or nil when it cannot be read as audio.
    static func liveAudioDuration(of url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// Transcribes the recordings one at a time, in order, each under its own time budget. Test stand-ins
    /// replace the transcriber, the duration probe, and the clock, so no real recognition runs in tests.
    static func transcribeAll(
        _ inputs: [AttachmentInput],
        locale: String,
        transcriber: any Transcriber,
        durationProbe: @Sendable (URL) -> Double? = { NotesTranscription.liveAudioDuration(of: $0) },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> [AttachmentResult] {
        var results: [AttachmentResult] = []
        for input in inputs {
            // A cancelled caller stops between recordings instead of running
            // the remaining budgets (up to the per-recording limit each).
            if Task.isCancelled { break }
            results.append(
                await transcribeOne(
                    input,
                    locale: locale,
                    transcriber: transcriber,
                    durationProbe: durationProbe,
                    sleep: sleep
                )
            )
        }
        return results
    }

    static func transcribeOne(
        _ input: AttachmentInput,
        locale: String,
        transcriber: any Transcriber,
        durationProbe: @Sendable (URL) -> Double?,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) async -> AttachmentResult {
        guard let url = input.fileURL else {
            return .error(
                attachment: input.identifier,
                code: "asset_unavailable",
                message: "no asset file on disk"
            )
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue
        else {
            return .error(
                attachment: input.identifier,
                code: "file_not_found",
                message: "The audio file for this attachment is not on this Mac."
            )
        }
        let probed = durationProbe(url)
        do {
            let output = try await withTimeout(seconds: timeoutSeconds(forDuration: probed), sleep: sleep) {
                try await transcriber.transcribe(fileURL: url, locale: locale)
            }
            return .ok(
                attachment: input.identifier,
                transcript: output.transcript,
                locale: locale,
                duration: output.duration ?? probed
            )
        } catch let failure as Failure {
            return .error(attachment: input.identifier, code: failure.code, message: failure.message)
        } catch {
            return .error(
                attachment: input.identifier,
                code: "transcription_failed",
                message: error.localizedDescription
            )
        }
    }

    // MARK: - Timeout

    /// Lets exactly one of the operation and its timer resume the caller.
    private final class TimeoutGate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        var isClaimed: Bool { lock.withLock { claimed } }

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    /// Runs `operation`, or fails with `transcription_timeout` after `seconds`: the timeout returns at once
    /// and cancels the operation, so work that ignores cancellation cannot hold the call past its budget.
    /// The clock is injected, so tests decide which side wins without waiting.
    private final class TimeoutTaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var tasks: [() -> Void] = []
        private var cancelled = false

        func add(_ cancel: @escaping () -> Void) {
            lock.lock()
            let alreadyCancelled = cancelled
            if !alreadyCancelled { tasks.append(cancel) }
            lock.unlock()
            if alreadyCancelled { cancel() }
        }

        func cancelAll() {
            lock.lock()
            cancelled = true
            let list = tasks
            tasks.removeAll()
            lock.unlock()
            for cancel in list { cancel() }
        }
    }

    /// Stores the timeout continuation so the cancellation handler can resume
    /// it: without this, an operation that ignores cancellation hangs the call
    /// forever once the outer task is cancelled, because the timer and the
    /// work both stop and nobody is left to resume.
    private final class ContinuationBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?

        func store(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        func resume(returning value: T) {
            lock.lock()
            let stored = continuation
            continuation = nil
            lock.unlock()
            stored?.resume(returning: value)
        }

        func resume(throwing error: Error) {
            lock.lock()
            let stored = continuation
            continuation = nil
            lock.unlock()
            stored?.resume(throwing: error)
        }
    }

    static func withTimeout<T: Sendable>(
        seconds: Double,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = TimeoutGate()
        let box = TimeoutTaskBox()
        let contBox = ContinuationBox<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                contBox.store(continuation)
                if gate.isClaimed {
                    // Cancelled (or timed out) before the continuation was
                    // stored: route through contBox so a concurrent onCancel
                    // cannot resume the continuation twice.
                    contBox.resume(throwing: CancellationError())
                    return
                }
                let work = Task {
                    do {
                        let value = try await operation()
                        if gate.claim() {
                            box.cancelAll()
                            contBox.resume(returning: value)
                        }
                    } catch {
                        if gate.claim() {
                            box.cancelAll()
                            contBox.resume(throwing: error)
                        }
                    }
                }
                let timer = Task {
                    // Let the operation run first: it may finish without suspending, and the
                    // timer must not win that race merely by being scheduled first (a test
                    // clock that returns at once would otherwise always time out). With a real
                    // clock the yields cost microseconds against a budget of seconds.
                    for _ in 0 ..< 100 {
                        if gate.isClaimed || Task.isCancelled { return }
                        await Task.yield()
                    }
                    let pause = Duration.seconds(max(0, seconds))
                    do {
                        try await sleep(pause)
                    } catch {
                        return
                    }
                    if !Task.isCancelled, gate.claim() {
                        work.cancel()
                        contBox.resume(
                            throwing: Failure(
                                code: "transcription_timeout",
                                message: "transcription timed out after \(Int(seconds)) seconds"
                            )
                        )
                    }
                }
                box.add { work.cancel() }
                box.add { timer.cancel() }
            }
        } onCancel: {
            // Claim the gate and resume here: cancelling the work and timer
            // is not enough, because an operation that ignores cancellation
            // would never resume the continuation and the caller would hang
            // past its own cancellation.
            if gate.claim() {
                box.cancelAll()
                contBox.resume(throwing: CancellationError())
            }
        }
    }
}

// MARK: - The Speech framework

/// Transcribes with SpeechAnalyzer on macOS 26 and later, and with SFSpeechRecognizer before it. Both run
/// on-device when the system offers it; the first run for a locale may install that locale's speech model.
struct LiveNotesTranscriber: NotesTranscription.Transcriber {
    func transcribe(fileURL: URL, locale: String) async throws -> NotesTranscription.Output {
        let duration = try Self.openAudioFile(fileURL).duration
        if #available(macOS 26, *) {
            return try await Self.transcribeWithAnalyzer(fileURL: fileURL, localeID: locale, duration: duration)
        }
        return try await Self.transcribeWithRecognizer(fileURL: fileURL, localeID: locale, duration: duration)
    }

    private static func openAudioFile(_ url: URL) throws -> (file: AVAudioFile, duration: Double) {
        do {
            let file = try AVAudioFile(forReading: url)
            let rate = file.fileFormat.sampleRate
            return (file, rate > 0 ? Double(file.length) / rate : 0)
        } catch {
            throw NotesTranscription.Failure(
                code: "unsupported_audio",
                message: "Could not read audio file: \(error.localizedDescription)"
            )
        }
    }

    @available(macOS 26, *)
    private static func transcribeWithAnalyzer(
        fileURL: URL,
        localeID: String,
        duration: Double
    ) async throws -> NotesTranscription.Output {
        let transcriber = SpeechTranscriber(locale: Locale(identifier: localeID), preset: .transcription)
        guard SpeechTranscriber.isAvailable else {
            throw NotesTranscription.Failure(
                code: "asset_unavailable",
                message: "Speech recognition is not available on this system for locale \(localeID)."
            )
        }
        try await ensureSpeechAssets(for: transcriber, localeID: localeID)
        let audioFile = try openAudioFile(fileURL).file
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () throws -> String in
            var segments: [String] = []
            for try await result in transcriber.results where result.isFinal {
                let chunk = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !chunk.isEmpty { segments.append(chunk) }
            }
            return segments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        do {
            _ = try await analyzer.analyzeSequence(from: audioFile)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            await analyzer.cancelAndFinishNow()
            collector.cancel()
            throw NotesTranscription.Failure(
                code: "transcription_failed",
                message: error.localizedDescription
            )
        }
        do {
            return NotesTranscription.Output(transcript: try await collector.value, duration: duration)
        } catch {
            throw NotesTranscription.Failure(
                code: "transcription_failed",
                message: error is CancellationError ? "Transcription was cancelled" : error.localizedDescription
            )
        }
    }

    @available(macOS 26, *)
    private static func ensureSpeechAssets(
        for transcriber: SpeechTranscriber,
        localeID: String
    ) async throws {
        func unavailable(_ message: String) -> NotesTranscription.Failure {
            NotesTranscription.Failure(code: "asset_unavailable", message: message)
        }
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            return
        case .unsupported:
            throw unavailable("Speech assets are not supported for locale \(localeID)")
        case .supported, .downloading:
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else {
                if await AssetInventory.status(forModules: [transcriber]) == .installed { return }
                throw unavailable("Speech language assets are not installed for locale \(localeID)")
            }
            do {
                _ = try await NotesTranscription.withTimeout(seconds: 45, sleep: { try await Task.sleep(for: $0) }) {
                    try await request.downloadAndInstall()
                }
            } catch let failure as NotesTranscription.Failure where failure.code == "transcription_timeout" {
                throw unavailable("Timed out installing speech assets for locale \(localeID)")
            } catch let failure as NotesTranscription.Failure {
                throw failure
            } catch {
                throw unavailable(
                    "Could not install speech assets for locale \(localeID): \(error.localizedDescription)"
                )
            }
            guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
                throw unavailable("Speech language assets remain unavailable for locale \(localeID)")
            }
        @unknown default:
            throw unavailable("Unknown speech asset status for locale \(localeID)")
        }
    }

    private static func transcribeWithRecognizer(
        fileURL: URL,
        localeID: String,
        duration: Double
    ) async throws -> NotesTranscription.Output {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeID)), recognizer.isAvailable else {
            throw NotesTranscription.Failure(
                code: "asset_unavailable",
                message: "Speech recognition is not available for locale \(localeID) on this Mac."
            )
        }
        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        let collector = RecognitionCollector()
        do {
            let transcript = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                    collector.start(continuation) {
                        recognizer.recognitionTask(with: request, delegate: collector)
                    }
                }
            } onCancel: {
                collector.cancel()
            }
            return NotesTranscription.Output(transcript: transcript, duration: duration)
        } catch let failure as NotesTranscription.Failure {
            throw failure
        } catch {
            throw NotesTranscription.Failure(
                code: "transcription_failed",
                message: error.localizedDescription
            )
        }
    }

    /// Collects the recognizer's final transcription behind a one-shot continuation.
    private final class RecognitionCollector: NSObject, SFSpeechRecognitionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Error>?
        private var recognitionTask: SFSpeechRecognitionTask?
        private var pendingResult: Result<String, Error>?
        private var finished = false

        func start(
            _ continuation: CheckedContinuation<String, Error>,
            launch: () -> SFSpeechRecognitionTask
        ) {
            lock.lock()
            if let early = pendingResult {
                finished = true
                pendingResult = nil
                lock.unlock()
                continuation.resume(with: early)
                return
            }
            self.continuation = continuation
            lock.unlock()
            let task = launch()
            lock.lock()
            if finished {
                lock.unlock()
                task.cancel()
            } else {
                self.recognitionTask = task
                lock.unlock()
            }
        }

        func cancel() {
            lock.lock()
            let task = recognitionTask
            recognitionTask = nil
            lock.unlock()
            task?.cancel()
            resume(
                .failure(
                    NotesTranscription.Failure(code: "transcription_failed", message: "Transcription was cancelled")
                )
            )
        }

        private func resume(_ result: Result<String, Error>) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            if let continuation {
                finished = true
                self.continuation = nil
                self.recognitionTask = nil
                lock.unlock()
                continuation.resume(with: result)
            } else {
                pendingResult = result
                lock.unlock()
            }
        }

        func speechRecognitionTask(
            _ task: SFSpeechRecognitionTask,
            didFinishRecognition result: SFSpeechRecognitionResult
        ) {
            resume(.success(result.bestTranscription.formattedString))
        }

        func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishSuccessfully successfully: Bool) {
            if successfully {
                resume(.success(""))
            } else {
                let message = task.error?.localizedDescription ?? "Speech recognition failed"
                resume(.failure(NotesTranscription.Failure(code: "transcription_failed", message: message)))
            }
        }

        func speechRecognitionTaskWasCancelled(_ task: SFSpeechRecognitionTask) {
            resume(
                .failure(
                    NotesTranscription.Failure(code: "transcription_failed", message: "Transcription was cancelled")
                )
            )
        }
    }
}
