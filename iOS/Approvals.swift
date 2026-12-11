import Foundation
import MCP
import OSLog
import SwiftUI
import UIKit
import UserNotifications

/// The approvals that the Mac asks this phone to answer.
///
/// The Mac sends its open requests with `approval_sync` and takes the answers back in the same call.
/// Nothing here is written to disk, so no database lock is held when iOS suspends the app.
@MainActor
final class PhoneApprovals: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = PhoneApprovals()

    static let category = "co.dododo.iMCP.approval"
    // The notification hides the request's details, so it offers only Deny.
    // Approving happens in the app, where the details are shown and, for a sign-in, the person types the code
    // from their browser; a notification button can't take that code, so it can never approve.
    private static let denyAction = "deny"

    @Published private(set) var requests: [RemoteApprovalRequest] = []

    let inbox = ApprovalInbox()
    private let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "approvals")

    /// Registers the notification buttons. Call once at launch.
    func configureNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let deny = UNNotificationAction(
            identifier: Self.denyAction,
            title: "Deny",
            options: [.destructive]
        )
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.category,
                actions: [deny],
                intentIdentifiers: [],
                options: []
            )
        ])
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Handles the Mac's `approval_sync` call.
    func sync(_ request: RemoteApprovalSyncRequest) -> RemoteApprovalSyncResponse {
        let result = inbox.sync(pending: request.pending, ack: request.ack)
        refresh()
        if UIApplication.shared.applicationState != .active {
            for added in result.added { notify(added) }
        }
        if !result.removed.isEmpty {
            let ids = result.removed.map(Self.notificationID)
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: ids)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
        return RemoteApprovalSyncResponse(answers: result.answers)
    }

    /// Records the person's answer from the app, with the code typed for a sign-in.
    func answer(_ id: String, _ decision: RemoteApprovalDecision, code: String? = nil) {
        inbox.answer(id, decision, code: code)
        refresh()
        let ids = [Self.notificationID(id)]
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    /// Drops requests that expired while the app was open.
    func refresh() {
        let visible = inbox.visible()
        if requests != visible {
            requests = visible
        }
    }

    private static func notificationID(_ id: String) -> String { "approval-\(id)" }

    private func notify(_ request: RemoteApprovalRequest) {
        let content = UNMutableNotificationContent()
        // The lock screen shows no recipients or message text. Details appear only in the unlocked app.
        content.title = "iMCP+ needs your approval"
        content.body = "Open iMCP+ to review the request."
        content.categoryIdentifier = Self.category
        content.userInfo = ["id": request.id]
        content.sound = .default
        content.interruptionLevel = .active
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.notificationID(request.id), content: content, trigger: nil)
        ) { [log] error in
            if let error { log.error("Couldn't post the approval: \(error.localizedDescription, privacy: .public)") }
        }
    }

    // MARK: - Notification buttons

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let id = response.notification.request.content.userInfo["id"] as? String else { return }
        let decision: RemoteApprovalDecision
        switch response.actionIdentifier {
        case Self.denyAction: decision = .deny
        default: return  // The person opened the app; the request is on screen.
        }
        // Keep the app awake until the Mac has the answer, then let go.
        await BackgroundWork.run("Deliver approval") {
            let inbox = await MainActor.run { PhoneApprovals.shared.inbox }
            await MainActor.run {
                PhoneApprovals.shared.inbox.answerFromNotification(id, decision)
                PhoneApprovals.shared.refresh()
                PhoneConnection.shared.start()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while ContinuousClock.now < deadline, !Task.isCancelled {
                if !inbox.hasUndeliveredAnswers { break }
                try? await Task.sleep(for: .milliseconds(300))
            }
            await MainActor.run {
                if UIApplication.shared.applicationState != .active {
                    PhoneConnection.shared.stop()
                }
            }
        }
    }
}

extension PhoneBackend {
    /// The tool that the Mac calls to show approvals here and collect the answers.
    nonisolated var approvalTool: Tool {
        Tool(
            name: RemoteApprovalLink.syncTool,
            description: "Show the Mac's open approvals and return the answers given here.",
            inputSchema: .object(properties: [:], additionalProperties: true),
            annotations: .init(readOnlyHint: false, openWorldHint: false)
        ) { input in
            let request = try MobileCoding.decoder.decode(
                RemoteApprovalSyncRequest.self,
                from: JSONEncoder().encode(input)
            )
            let response = await BackgroundWork.run("Sync approvals") {
                await PhoneApprovals.shared.sync(request)
            }
            return try JSONDecoder().decode(Value.self, from: MobileCoding.encoder.encode(response))
        }
    }
}

// MARK: - Views

/// The approvals waiting for an answer, at the top of the Mac tab.
struct ApprovalsSection: View {
    @ObservedObject var approvals: PhoneApprovals
    @State private var confirming: RemoteApprovalRequest?

    var body: some View {
        if !approvals.requests.isEmpty {
            Section {
                ForEach(approvals.requests) { request in
                    ApprovalRow(request: request, onApprove: { confirming = request }) {
                        approvals.answer(request.id, .deny)
                    }
                }
            } header: {
                Text("Waiting for You")
            } footer: {
                Text("The first answer from here or the Mac counts. A request nobody answers is denied.")
            }
            .sheet(item: $confirming) { request in
                ApprovalConfirmation(request: request) { approvals.answer(request.id, $0, code: $1) }
            }
        }
    }
}

/// Approve stays off for a moment after a row appears,
/// so a tap aimed at something else can't approve.
private let approveDelay: Duration = .milliseconds(500)

private struct ApprovalRow: View {
    let request: RemoteApprovalRequest
    let onApprove: () -> Void
    let onDeny: () -> Void
    @State private var canApprove = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ApprovalDetails(request: request)
            HStack(spacing: 10) {
                Button(role: .destructive, action: onDeny) {
                    Text("Deny").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .foregroundStyle(.red)
                Button(action: onApprove) {
                    Text("Review…").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(!canApprove)
            }
            .controlSize(.large)
        }
        .padding(.vertical, 4)
        .task {
            guard (try? await Task.sleep(for: approveDelay)) != nil else { return }
            canApprove = true
        }
    }
}

private struct ApprovalDetails: View {
    let request: RemoteApprovalRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                SettingsIcon(symbol: "hand.raised.fill", color: .purple)
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Expires \(request.expiresAt, style: .relative)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(request.details, id: \.self) {
                Text($0)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let body = request.body {
                Text(body)
                    .font(.callout)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }
}

/// Approving asks once more, showing the whole request, one request at a time.
/// A sign-in (an OAuth request) also needs the six-digit code from the browser that started it: the Mac checks
/// it, and the phone never receives it, so a sign-in someone else started can't be approved from here.
private struct ApprovalConfirmation: View {
    let request: RemoteApprovalRequest
    /// The decision, and the typed code for a sign-in.
    let onApprove: (RemoteApprovalDecision, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var canApprove = false
    @State private var code = ""

    private var needsCode: Bool { request.kind == .oauth }
    private var codeIsComplete: Bool { code.count == 6 }
    private var approveEnabled: Bool { canApprove && (!needsCode || codeIsComplete) }
    private var typedCode: String? { needsCode ? code : nil }

    var body: some View {
        NavigationStack {
            List {
                ApprovalDetails(request: request).padding(.vertical, 4)
                if needsCode {
                    Section {
                        TextField("Six-digit code", text: $code)
                            .keyboardType(.numberPad)
                            .font(.title2.monospacedDigit())
                            .onChange(of: code) { _, newValue in
                                let digits = String(newValue.filter(\.isASCII).filter(\.isNumber).prefix(6))
                                if digits != newValue { code = digits }
                            }
                    } header: {
                        Text("Code From Your Browser")
                    } footer: {
                        Text("Type the code that your browser shows. If no browser of yours is showing one, deny.")
                    }
                }
            }
            .navigationTitle("Review Request")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if request.offersFullAccess == true {
                        // The request lets the person choose how much to allow.
                        Menu("Approve") {
                            Button("Allow Reading Only") {
                                onApprove(.approve, typedCode)
                                dismiss()
                            }
                            Button("Allow Full Access") {
                                onApprove(.approveFull, typedCode)
                                dismiss()
                            }
                        }
                        .disabled(!approveEnabled)
                    } else {
                        Button("Approve") {
                            onApprove(.approve, typedCode)
                            dismiss()
                        }
                        .disabled(!approveEnabled)
                    }
                }
            }
            .task {
                guard (try? await Task.sleep(for: approveDelay)) != nil else { return }
                canApprove = true
            }
        }
        .interactiveDismissDisabled(false)
    }
}
