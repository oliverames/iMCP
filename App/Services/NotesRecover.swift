import Foundation

/// Takes a note out of Recently Deleted without losing its attachments.
///
/// The Notes scripting `move` marks every attachment of such a note for deletion, and Notes removes the
/// marked rows when it quits (see `NotesAttachmentGuard`). So a note with attachments leaves Recently Deleted
/// through Notes' own code in NotesShared instead (`recover` in `NotesSharedBridge.m`): the folder is set the way
/// the Notes app sets it, and any mark on the attachments is cleared. iMCP then reads the note's attachment rows
/// for about half a minute (`NotesAttachmentGuard.settle`), clears a mark that comes back, and reports an
/// error if a row is missing or still marked at the end. The rows are saved to a backup folder first.
///
/// It needs "Private Notes features" and "Allow tools that make changes", like the other tools that write
/// through NotesShared.
enum NotesRecover {
    static let toolName = "notes_recover"

    /// Where the note goes: a folder named by path, or by its Notes-app id. With neither, its account's default folder.
    struct Destination: Sendable, Equatable {
        var path: String?
        var folderID: String?
        var account: String?

        static let accountDefault = Destination()
    }

    /// What a recover did.
    struct Outcome: Sendable {
        var scriptID: String
        var title: String
        var folder: String
        var account: String?
        var snapshot: NotesAttachmentSnapshot?
        /// Marks cleared in the recover itself, and how many times one had to be cleared again afterwards.
        var marksCleared: Int
        var marksClearedAgain: Int
        var verified: Bool
        var verifyDetail: String?
    }

    static let privateRequired =
        "Moving a note that has attachments out of Recently Deleted uses Notes' own recover code, which needs \"Private Notes features\" turned on in iMCP+ Settings under Notes. They use Apple's unsupported NotesShared framework."

    // MARK: - Running it

    /// Recovers one note. `scriptID` is the note's id as the Notes app has it (`x-coredata://…/ICNote/pN`).
    ///
    /// Nothing is changed unless the settings allow it, the note is in Recently Deleted, and iMCP can read the
    /// Notes database to check its attachments.
    static func recover(
        scriptID: String,
        title knownTitle: String?,
        to destination: Destination,
        expectedHash: String? = nil,
        defaults: UserDefaults,
        bridge: NotesPrivate.Bridge,
        runner: any NotesScriptRunning,
        attachmentGuard: NotesAttachmentGuard
    ) async throws -> Outcome {
        guard NotesPrivate.isEnabled(defaults: defaults) else {
            throw NotesPrivate.Failure(code: "private_disabled", message: privateRequired)
        }
        guard NotesWriteTools.writesEnabled(in: defaults) else {
            throw NotesPrivate.Failure(code: "writes_disabled", message: NotesPrivate.writesDisabledMessage)
        }
        let state: NotesAttachmentState
        do {
            state = try await attachmentGuard.reader.state(ofNote: scriptID)
        } catch {
            throw NotesPrivate.Failure(
                code: "attachments_unreadable",
                message:
                    "iMCP+ could not read the Notes database to check the note's attachments (\(error.localizedDescription)), so nothing was changed. Restore it in the Notes app with Recover."
            )
        }
        guard state.exists else {
            throw NotesPrivate.Failure(code: "not_found", message: "No note with id \(scriptID).")
        }
        guard state.inRecentlyDeleted else {
            throw NotesPrivate.Failure(
                code: "not_in_recently_deleted",
                message: "That note is not in Recently Deleted. Use notes_move to move it."
            )
        }
        let title = knownTitle ?? scriptID
        // The database was read just above; if it can't be read again, nothing is recovered.
        var snapshot = try await attachmentGuard.snapshot(
            scriptID: scriptID,
            title: title,
            action: "recover",
            scriptAttachmentCount: nil
        )

        var args: [String: Any] = ["id": scriptID]
        if let folderID = destination.folderID {
            args["folderID"] = folderID
        } else if let path = destination.path, !path.isEmpty {
            args["folder"] = path
        }
        if let account = destination.account { args["account"] = account }
        var request = NotesPrivate.Request(action: "recover", args: args)
        if let expectedHash { request.expectedHashes = [scriptID: expectedHash] }
        let result = try await bridge(try await NotesPrivate.holdingRevisions(request, bridge: bridge, runner: runner))
        let recoveredID = result["id"] as? String ?? scriptID

        var again = 0
        if let saved = snapshot {
            let settled = try await attachmentGuard.settle(
                saved,
                scriptID: recoveredID,
                title: title,
                action: "Recovering"
            ) {
                _ = try await bridge(NotesPrivate.Request(action: "attachments.unmark", args: ["id": recoveredID]))
            }
            again = settled.repairs
            snapshot?.warning = settled.warning
        }
        return Outcome(
            scriptID: recoveredID,
            title: result["title"] as? String ?? title,
            folder: result["folder"] as? String ?? "",
            account: result["account"] as? String,
            snapshot: snapshot,
            marksCleared: (result["attachmentMarksCleared"] as? Int) ?? 0,
            marksClearedAgain: again,
            verified: NotesPrivate.isVerified(result),
            verifyDetail: result["verifyDetail"] as? String
        )
    }

    // MARK: - The tool

    /// The result of `notes_recover`, as clients see it.
    static func run(
        arguments: [String: Any],
        defaults: UserDefaults,
        bridge: NotesPrivate.Bridge,
        runner: any NotesScriptRunning,
        attachmentGuard: NotesAttachmentGuard
    ) async throws -> [String: Any] {
        try NotesPrivate.reject(arguments, allowed: ["id", "folder", "account", "expectedContentHash"])
        guard let raw = try NotesPrivate.string(arguments, "id", required: true, limit: 600) else {
            throw NotesPrivate.Failure(code: "missing_id", message: "id is required.")
        }
        let id = try NotesPrivate.noteIdentifier(raw)
        let folder = try NotesPrivate.string(arguments, "folder", limit: 2000)
        let account = try NotesPrivate.string(arguments, "account", limit: 200)
        let hash = try NotesPrivate.string(arguments, "expectedContentHash", limit: 200)
        var destination = Destination(path: nil, folderID: nil, account: account)
        if let folder {
            if folder.hasPrefix("x-coredata://") { destination.folderID = folder } else { destination.path = folder }
        }
        guard NotesPrivate.isEnabled(defaults: defaults) else {
            throw NotesPrivate.Failure(code: "private_disabled", message: NotesPrivate.disabledMessage)
        }
        guard NotesWriteTools.writesEnabled(in: defaults) else {
            throw NotesPrivate.Failure(code: "writes_disabled", message: NotesPrivate.writesDisabledMessage)
        }
        // The Notes database is read by the note's Notes-app id, which the bridge gives for any id.
        let known = try await bridge(NotesPrivate.Request(action: "revision", args: ["id": id]))
        guard let scriptID = known["id"] as? String else {
            throw NotesPrivate.Failure(
                code: "bridge_failed",
                message: "The NotesShared bridge gave no id for the note."
            )
        }
        let outcome = try await recover(
            scriptID: scriptID,
            title: nil,
            to: destination,
            expectedHash: hash,
            defaults: defaults,
            bridge: bridge,
            runner: runner,
            attachmentGuard: attachmentGuard
        )
        return shape(outcome)
    }

    static func shape(_ outcome: Outcome) -> [String: Any] {
        var out: [String: Any] = [
            "recovered": true,
            "id": outcome.scriptID,
            "name": outcome.title,
            "folder": outcome.folder,
            "attachmentMarksCleared": outcome.marksCleared,
            "attachmentMarksClearedAgain": outcome.marksClearedAgain,
        ]
        if let account = outcome.account { out["account"] = account }
        if let snapshot = outcome.snapshot {
            out["attachmentsChecked"] = snapshot.rows.count
            out["attachmentBackup"] = snapshot.backup.path
        }
        out["verified"] = outcome.verified
        var warnings: [String] = []
        if !outcome.verified {
            warnings.append(
                outcome.verifyDetail
                    ?? "Notes accepted the change, but reading it back did not confirm it. Check the note in Notes before relying on it."
            )
        }
        if let unchecked = outcome.snapshot?.warning {
            out["attachmentsVerified"] = false
            warnings.append(unchecked)
        }
        if !warnings.isEmpty { out["warning"] = warnings.joined(separator: " ") }
        return out
    }
}

// MARK: - For the tools that move notes

/// Takes a note out of Recently Deleted for `notes_move` and `notes_batch_move`.
protocol NotesRecovering: Sendable {
    func recover(
        scriptID: String,
        title: String,
        to destination: NotesRecover.Destination
    ) async throws -> NotesRecover.Outcome
}

/// For code that has no NotesShared to recover with, such as tests of other behavior.
struct NotesRecoveryUnavailable: NotesRecovering {
    func recover(
        scriptID: String,
        title: String,
        to destination: NotesRecover.Destination
    ) async throws -> NotesRecover.Outcome {
        throw NotesAttachmentGuardError(
            message:
                "\"\(title)\" is in Recently Deleted and has attachments, so it was not moved. \(NotesRecover.privateRequired) Or restore it in the Notes app with Recover."
        )
    }
}

/// Recovers through NotesShared, under the settings as they are when the note is moved.
struct LiveNotesRecovery: NotesRecovering {
    private struct Settings: @unchecked Sendable { let defaults: UserDefaults }
    private let settings: Settings
    let runner: any NotesScriptRunning
    let attachmentGuard: NotesAttachmentGuard

    init(
        defaults: UserDefaults = .standard,
        runner: any NotesScriptRunning,
        attachmentGuard: NotesAttachmentGuard
    ) {
        self.settings = Settings(defaults: defaults)
        self.runner = runner
        self.attachmentGuard = attachmentGuard
    }

    func recover(
        scriptID: String,
        title: String,
        to destination: NotesRecover.Destination
    ) async throws -> NotesRecover.Outcome {
        do {
            let outcome = try await NotesRecover.recover(
                scriptID: scriptID,
                title: title,
                to: destination,
                defaults: settings.defaults,
                bridge: NotesPrivate.perform,
                runner: runner,
                attachmentGuard: attachmentGuard
            )
            NotesUploadNudge.shared.noteWritten(ids: [outcome.scriptID])
            return outcome
        } catch let failure as NotesPrivate.Failure {
            // The move tool's caller sees the reason in the words of a move.
            throw NotesAttachmentGuardError(
                message:
                    "\"\(title)\" is in Recently Deleted and has attachments, so it was not moved. \(failure.message)"
            )
        }
    }
}
