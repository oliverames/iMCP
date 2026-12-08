import Foundation

/// Offers the Mac's approvals to a paired iPhone or iPad, and applies the phone's answers.
///
/// Every approval still shows on the Mac. The first answer, from either device, wins:
/// the Mac withdraws the request from the phone when it answers first,
/// and the Mac closes its window when the phone answers first.
@MainActor
final class RemoteApprovals {
    static let shared = RemoteApprovals()

    /// The "Approve on iPhone" setting. It's on unless the person turns it off.
    nonisolated static let defaultsKey = "approveOnIPhone"
    /// The "Let iPhone approvals grant full access" setting. It's off unless the person turns it on:
    /// an app's approval on the phone is read-only until then.
    nonisolated static let fullAccessDefaultsKey = "iPhoneApprovalsGrantFullAccess"
    private static let interval: Duration = .seconds(1)

    nonisolated static var allowsFullAccess: Bool {
        allowsFullAccess(in: .standard)
    }

    nonisolated static func allowsFullAccess(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: fullAccessDefaultsKey) as? Bool ?? false
    }

    nonisolated static var isEnabled: Bool {
        isEnabled(in: .standard)
    }

    nonisolated static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    private let broker: ApprovalBroker
    private var acknowledgements = Set<String>()
    private var loop: Task<Void, Never>?

    private init() {
        broker = ApprovalBroker(isPaired: { MobileService.shared.isPaired($0) })
    }

    /// Shows `request` on the paired phone, if "Approve on iPhone" is on and a phone is paired.
    /// `onResolved` runs on the main actor if the phone answers or the request expires there first.
    func offer(
        _ request: RemoteApprovalRequest,
        onResolved: @escaping @MainActor (RemoteApprovalOutcome) -> Void
    ) {
        offer(request) { outcome, _ in onResolved(outcome) }
    }

    /// Like ``offer(_:onResolved:)``, but also passes on the code that the phone sent with an approval.
    func offer(
        _ request: RemoteApprovalRequest,
        onAnswer: @escaping @MainActor (RemoteApprovalOutcome, String?) -> Void
    ) {
        guard Self.isEnabled, MobileService.shared.hasPairedDevice else { return }
        broker.open(request) { outcome, code in
            Task { @MainActor in onAnswer(outcome, code) }
        }
        startLoop()
    }

    /// Removes `id` from the phone after the Mac answered or closed it.
    func withdraw(_ id: String) {
        guard broker.withdraw(id) else { return }
        startLoop()
    }

    private func startLoop() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled, let self {
                await self.tick()
                if !self.broker.hasPending && self.acknowledgements.isEmpty { break }
                try? await Task.sleep(for: Self.interval)
            }
            self?.loop = nil
        }
    }

    private func tick() async {
        let pending = broker.pending()
        let ack = acknowledgements
        guard let (device, answers) = await MobileService.shared.syncApprovals(pending: pending, ack: Array(ack))
        else {
            // Nothing is connected, so there is nothing to clear; open requests expire on their own.
            acknowledgements.subtract(ack)
            return
        }
        acknowledgements.subtract(ack)
        for answer in answers {
            _ = broker.receive(answer, from: device)
            acknowledgements.insert(answer.id)
        }
    }
}

/// Ties each phone callback to the one request it was offered for.
///
/// An approval key can be reused by a later request, so a late answer for an earlier one
/// must not resolve it: a callback counts only while its ID is the one registered for the key.
@MainActor
struct PhoneApprovalBindings {
    private var ids: [String: String] = [:]

    /// Registers a new ID for `key`, replacing any earlier one.
    mutating func register(_ key: String) -> String {
        let id = UUID().uuidString
        ids[key] = id
        return id
    }

    /// Removes the binding for `key` and returns its ID.
    mutating func remove(_ key: String) -> String? {
        ids.removeValue(forKey: key)
    }

    /// Applies a phone's answer for `id` to `key`, once.
    /// Resolves the request, then closes its window on the Mac.
    /// Does nothing if `id` is no longer the request's ID.
    @discardableResult
    mutating func answer(
        key: String,
        id: String,
        outcome: RemoteApprovalOutcome,
        resolve: (RemoteApprovalOutcome) -> Void,
        closeWindow: () -> Void
    ) -> Bool {
        guard ids[key] == id else { return false }
        ids.removeValue(forKey: key)
        resolve(outcome)
        closeWindow()
        return true
    }
}

extension OAuthApprovalRequest {
    /// What the owner decides when the iPhone answers, with the code typed there.
    /// An approval grants full access only when the Mac's setting allows it, the phone chose it,
    /// and the app didn't ask for read-only. An approval without a code is a denial; the authority checks
    /// the code itself (see ``OAuthAuthority/setDecision(_:for:)``).
    func phoneDecision(for outcome: RemoteApprovalOutcome, code: String?, allowsFullAccess: Bool) -> OAuthDecision {
        guard let code, !code.isEmpty else { return .denied }
        switch outcome {
        case .approved: return .approved(readOnly: true, code: code)
        case .approvedFullAccess: return .approved(readOnly: !(allowsFullAccess && canGrantFullAccess), code: code)
        case .denied, .expired: return .denied
        }
    }

    /// Whether the iPhone prompt offers full access beside read-only.
    func offersFullAccessOnPhone(allowsFullAccess: Bool) -> Bool { allowsFullAccess && canGrantFullAccess }
}
