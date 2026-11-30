import EventKit
import Foundation
import Speech
import UIKit

/// The macOS permissions that iMCP Helper's engines need.
///
/// The helper isn't sandboxed, and what it starts runs with its permissions,
/// so these are granted once, to the helper's identity.
enum HelperPermissions {
    static let fullDiskAccessID = "fullDiskAccess"
    static let remindersID = "reminders"
    static let automationID = "automation"
    static let speechID = "speechRecognition"

    private static let fullDiskAccessSettings = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )!

    static func current() -> [HelperPermission] {
        [
            HelperPermission(
                id: fullDiskAccessID,
                name: "Full Disk Access",
                state: hasFullDiskAccess() ? .granted : .denied,
                detail: "Reads the Notes and Reminders databases. In the list, turn on iMCP."
            ),
            HelperPermission(
                id: remindersID,
                name: "Reminders",
                state: remindersState(),
                detail: "Creates and changes reminders."
            ),
            HelperPermission(
                id: automationID,
                name: "Automation",
                state: .askedOnUse,
                detail: "Asks Notes and Reminders to make changes."
            ),
            HelperPermission(
                id: speechID,
                name: "Speech Recognition",
                state: speechState(),
                detail: "Transcribes recordings in notes on this Mac."
            ),
        ]
    }

    /// Whether the Notes database opens. It is only opened, never read.
    static func hasFullDiskAccess() -> Bool {
        let path = NSHomeDirectory() + "/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite"
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    private static func remindersState() -> HelperPermission.State {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess, .authorized: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    private static func speechState() -> HelperPermission.State {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    /// Asks for a permission that macOS prompts for, or opens the setting that the person changes by hand.
    @MainActor
    static func request(_ id: String) async {
        switch id {
        case remindersID where remindersState() == .notDetermined:
            await requestRemindersIfNeeded()
        case speechID where speechState() == .notDetermined:
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { @Sendable _ in continuation.resume() }
            }
        default:
            await UIApplication.shared.open(fullDiskAccessSettings)
        }
    }

    static func requestRemindersIfNeeded() async {
        guard remindersState() == .notDetermined else { return }
        _ = try? await EKEventStore().requestFullAccessToReminders()
    }
}
