import Foundation
import MCP
import XCTest

/// Live-transcription policy and shaping, with a stand-in transcriber and clock: no speech recognition
/// runs, and no real recording is touched. The one file on disk is an empty synthetic file a stub reads
/// nothing from.
final class NotesTranscriptionTests: XCTestCase {
    private final class SleepRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _durations: [Duration] = []
        var durations: [Duration] { lock.withLock { _durations } }
        func record(_ duration: Duration) { lock.withLock { _durations.append(duration) } }

        /// Records the budget, then really suspends briefly: an instant-returning fake clock
        /// makes the timeout race scheduling-dependent, so the operation gets a real window
        /// to claim the gate first (and a genuinely slow operation still loses to it).
        func sleep(_ duration: Duration) async throws {
            record(duration)
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private struct StubTranscriber: NotesTranscription.Transcriber {
        var handler: @Sendable (URL) async throws -> NotesTranscription.Output
        func transcribe(fileURL: URL, locale: String) async throws -> NotesTranscription.Output {
            try await handler(fileURL)
        }
    }

    private func temporaryFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-transcription-\(UUID().uuidString).m4a")
        FileManager.default.createFile(atPath: url.path, contents: Data([0]))
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func input(_ identifier: String, _ url: URL?) -> NotesTranscription.AttachmentInput {
        NotesTranscription.AttachmentInput(identifier: identifier, fileURL: url)
    }

    // MARK: Locale

    func testLocaleDefaultsToEnUSAndTrims() throws {
        XCTAssertEqual(try NotesTranscription.validatedLocale(nil), "en-US")
        XCTAssertEqual(try NotesTranscription.validatedLocale(""), "en-US")
        XCTAssertEqual(try NotesTranscription.validatedLocale("  "), "en-US")
        XCTAssertEqual(try NotesTranscription.validatedLocale(" it-IT "), "it-IT")
        XCTAssertEqual(try NotesTranscription.validatedLocale("zh-Hans-CN"), "zh-Hans-CN")
        XCTAssertEqual(try NotesTranscription.validatedLocale("es-419"), "es-419")
        // The engine's helper handed the tag to Locale(identifier:) unchecked, where an
        // underscore names the same locale; the native reader normalizes it the same way.
        XCTAssertEqual(try NotesTranscription.validatedLocale("en_US"), "en-US")
        XCTAssertEqual(try NotesTranscription.validatedLocale("zh_Hans_CN"), "zh-Hans-CN")
    }

    func testMalformedLocalesAreRefused() {
        for locale in ["e", "not a locale", "en-", "-US", "123", "en1", "en--US"] {
            XCTAssertThrowsError(try NotesTranscription.validatedLocale(locale)) { error in
                XCTAssertEqual(
                    error as? NotesTranscription.Failure,
                    NotesTranscription.Failure(
                        code: "invalid_locale",
                        message: "locale must be a language tag such as en-US or it-IT."
                    ),
                    locale
                )
            }
        }
    }

    // MARK: Time budget

    func testTimeoutIsEightTimesTheDurationPlusThirtyClampedToSixtyToSixHundred() {
        XCTAssertEqual(NotesTranscription.timeoutSeconds(forDuration: nil), 600)
        XCTAssertEqual(NotesTranscription.timeoutSeconds(forDuration: 0), 600)
        XCTAssertEqual(NotesTranscription.timeoutSeconds(forDuration: -5), 600)
        XCTAssertEqual(NotesTranscription.timeoutSeconds(forDuration: .nan), 600)
        XCTAssertEqual(NotesTranscription.timeoutSeconds(forDuration: 1), 60)
        XCTAssertEqual(NotesTranscription.timeoutSeconds(forDuration: 10), 110)
        XCTAssertEqual(NotesTranscription.timeoutSeconds(forDuration: 71), 598)
        XCTAssertEqual(NotesTranscription.timeoutSeconds(forDuration: 72), 600)
        XCTAssertEqual(NotesTranscription.timeoutSeconds(forDuration: 3600), 600)
    }

    func testTimeoutReturnsOnCallerCancellationWhenTheOperationIgnoresIt() async throws {
        let started = expectation(description: "operation started")
        let task = Task<String, Error> {
            try await NotesTranscription.withTimeout(
                seconds: 600,
                sleep: { _ in try await Task.sleep(for: .seconds(600)) }
            ) {
                started.fulfill()
                // Ignores cancellation (swallows it and keeps going), then
                // finishes late: the caller must still be freed at cancel
                // time, not when the operation condescends to return.
                for _ in 0 ..< 200 { try? await Task.sleep(for: .milliseconds(10)) }
                return "late"
            }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do {
            let value = try await task.value
            XCTFail("returned \(value) instead of CancellationError")
        } catch is CancellationError {
            // Expected: freed by the cancellation handler, not the operation.
        }
    }

    // MARK: Permission

    func testOnlyAnAuthorizedGrantRuns() {
        XCTAssertNil(NotesTranscription.authorizationFailure(.authorized))
    }

    func testAnUndecidedGrantRefusesWithoutAPrompt() {
        let failure = NotesTranscription.authorizationFailure(.notDetermined)
        XCTAssertEqual(failure?.code, "speech_recognition_not_determined")
        XCTAssertTrue(failure?.message.contains("does not ask during a tool call") == true)
        XCTAssertTrue(failure?.message.contains("notes_stored_transcript") == true)
    }

    func testADeniedOrRestrictedGrantRefusesPrecisely() {
        for authorization in [NotesTranscription.Authorization.denied, .restricted] {
            let failure = NotesTranscription.authorizationFailure(authorization)
            XCTAssertEqual(failure?.code, "speech_recognition_not_authorized")
            XCTAssertTrue(failure?.message.contains("Privacy & Security > Speech Recognition") == true)
        }
    }

    // MARK: One recording

    func testASuccessfulTranscriptionShapesTheEngineResult() async throws {
        let sleeps = SleepRecorder()
        let transcriber = StubTranscriber { _ in
            NotesTranscription.Output(transcript: "hello world", duration: nil)
        }
        let result = await NotesTranscription.transcribeOne(
            input("ATT-1", try temporaryFile()),
            locale: "it-IT",
            transcriber: transcriber,
            durationProbe: { _ in 12.5 },
            sleep: { [sleeps] in try await sleeps.sleep($0) }
        )
        XCTAssertEqual(result.status, "ok")
        XCTAssertEqual(result.transcript, "hello world")
        XCTAssertEqual(result.locale, "it-IT")
        // The transcriber gave no duration, so the probed one is reported.
        XCTAssertEqual(result.duration, 12.5)
        XCTAssertNil(result.code)
        XCTAssertEqual(
            result.value,
            .object([
                "attachment": .string("ATT-1"),
                "status": .string("ok"),
                "transcript": .string("hello world"),
                "locale": .string("it-IT"),
                "duration": .double(12.5),
            ])
        )
    }

    func testTheTranscribersDurationWinsOverTheProbe() async throws {
        let transcriber = StubTranscriber { _ in
            NotesTranscription.Output(transcript: "hi", duration: 3)
        }
        let result = await NotesTranscription.transcribeOne(
            input("ATT-1", try temporaryFile()),
            locale: "en-US",
            transcriber: transcriber,
            durationProbe: { _ in 12.5 },
            sleep: { _ in try await Task.sleep(for: .seconds(2)) }
        )
        XCTAssertEqual(result.duration, 3)
    }

    func testARecordingWithNoFileOnDiskIsAssetUnavailableAndNeverRuns() async {
        let ran = SleepRecorder()
        let transcriber = StubTranscriber { _ in
            ran.record(.zero)
            return NotesTranscription.Output(transcript: "hi", duration: nil)
        }
        let result = await NotesTranscription.transcribeOne(
            input("ATT-1", nil),
            locale: "en-US",
            transcriber: transcriber,
            durationProbe: { _ in 1 },
            sleep: { _ in try await Task.sleep(for: .seconds(2)) }
        )
        XCTAssertEqual(result.status, "error")
        XCTAssertEqual(result.code, "asset_unavailable")
        XCTAssertEqual(result.message, "no asset file on disk")
        XCTAssertTrue(ran.durations.isEmpty)
    }

    func testAMissingAudioFileIsFileNotFound() async {
        let transcriber = StubTranscriber { _ in NotesTranscription.Output(transcript: "hi", duration: nil) }
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-transcription-missing-\(UUID().uuidString).m4a")
        let result = await NotesTranscription.transcribeOne(
            input("ATT-1", missing),
            locale: "en-US",
            transcriber: transcriber,
            durationProbe: { _ in 1 },
            sleep: { _ in try await Task.sleep(for: .seconds(2)) }
        )
        XCTAssertEqual(result.code, "file_not_found")
    }

    func testTranscriberFailuresKeepTheEngineCodes() async throws {
        let unsupported = StubTranscriber { _ in
            throw NotesTranscription.Failure(code: "unsupported_audio", message: "Could not read audio file: bad")
        }
        let first = await NotesTranscription.transcribeOne(
            input("ATT-1", try temporaryFile()),
            locale: "en-US",
            transcriber: unsupported,
            durationProbe: { _ in 1 },
            sleep: { _ in try await Task.sleep(for: .seconds(2)) }
        )
        XCTAssertEqual(first.code, "unsupported_audio")
        XCTAssertEqual(first.message, "Could not read audio file: bad")

        struct Boom: Error {}
        let failing = StubTranscriber { _ in throw Boom() }
        let second = await NotesTranscription.transcribeOne(
            input("ATT-2", try temporaryFile()),
            locale: "en-US",
            transcriber: failing,
            durationProbe: { _ in 1 },
            sleep: { _ in try await Task.sleep(for: .seconds(2)) }
        )
        XCTAssertEqual(second.code, "transcription_failed")
    }

    func testARecordingThatOutrunsItsBudgetTimesOut() async throws {
        let sleeps = SleepRecorder()
        let slow = StubTranscriber { _ in
            try await Task.sleep(for: .seconds(5))
            return NotesTranscription.Output(transcript: "late", duration: nil)
        }
        let result = await NotesTranscription.transcribeOne(
            input("ATT-1", try temporaryFile()),
            locale: "en-US",
            transcriber: slow,
            durationProbe: { _ in 1 },
            sleep: { [sleeps] in try await sleeps.sleep($0) }
        )
        XCTAssertEqual(result.status, "error")
        XCTAssertEqual(result.code, "transcription_timeout")
        // A 1-second recording budgets 60 seconds (8 + 30, clamped up), and the fake clock decided at once.
        XCTAssertEqual(sleeps.durations, [.seconds(60)])
    }

    func testAnInstantTranscriptionBeatsTheTimer() async throws {
        let fast = StubTranscriber { _ in NotesTranscription.Output(transcript: "hi", duration: 2) }
        let result = await NotesTranscription.transcribeOne(
            input("ATT-1", try temporaryFile()),
            locale: "en-US",
            transcriber: fast,
            durationProbe: { _ in 2 },
            sleep: { _ in try await Task.sleep(for: .seconds(2)) }
        )
        XCTAssertEqual(result.status, "ok")
        XCTAssertEqual(result.transcript, "hi")
    }

    // MARK: A note's recordings

    func testAllRecordingsRunInOrderWithPerRecordingResults() async throws {
        let okURL = try temporaryFile()
        let badURL = try temporaryFile()
        let transcriber = StubTranscriber { url in
            if url == okURL { return NotesTranscription.Output(transcript: "yes", duration: 4) }
            throw NotesTranscription.Failure(code: "asset_unavailable", message: "no model")
        }
        let results = await NotesTranscription.transcribeAll(
            [input("A", okURL), input("B", nil), input("C", badURL)],
            locale: "en-US",
            transcriber: transcriber,
            durationProbe: { _ in 4 },
            sleep: { _ in try await Task.sleep(for: .seconds(2)) }
        )
        XCTAssertEqual(results.map(\.attachment), ["A", "B", "C"])
        XCTAssertEqual(results.map(\.status), ["ok", "error", "error"])
        XCTAssertEqual(results.map(\.code), [nil, "asset_unavailable", "asset_unavailable"])
        XCTAssertEqual(NotesTranscription.overallStatus(results), "partial")
        XCTAssertNil(results[1].transcript)
    }

    func testOverallStatusIsOkOnlyWhenEveryRecordingDid() {
        let ok = NotesTranscription.AttachmentResult.ok(attachment: "A", transcript: "x", locale: "en-US", duration: 1)
        let error = NotesTranscription.AttachmentResult.error(attachment: "B", code: "asset_unavailable", message: "no")
        XCTAssertEqual(NotesTranscription.overallStatus([ok]), "ok")
        XCTAssertEqual(NotesTranscription.overallStatus([ok, error]), "partial")
        XCTAssertEqual(NotesTranscription.overallStatus([error]), "error")
    }
}
