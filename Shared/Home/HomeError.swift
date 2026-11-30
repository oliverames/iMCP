import Foundation

struct HomeError: LocalizedError, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    var description: String { message }
}

extension HomeError {
    /// Returns the error for a call that HomeKit refused without a usable reason.
    ///
    /// The message keeps HomeKit's description, domain, and code,
    /// and suggests restarting iMCP Helper as a possible workaround.
    static func unexplainedRefusal(_ error: NSError) -> HomeError {
        HomeError(
            "\(error.localizedDescription) (\(error.domain) \(error.code)) HomeKit sometimes refuses this call without saying why. Unregistering iMCP Helper in iMCP's Home settings, registering it again, and retrying may help."
        )
    }

    /// Returns whether HomeKit's error is one of those refusals.
    ///
    /// HomeKit reports them as `HMErrorDomain` code 80
    /// ("Missing entitlement for API.")
    /// or as code 14 in the private `HMFErrorDomain` ("Request not handled.").
    /// It has refused characteristic reads, accessory identification,
    /// and scene action edits this way, and the cause isn't confirmed.
    /// The domains are matched by name,
    /// because `HMFErrorDomain` is private
    /// and native macOS targets can't use HomeKit's `HMErrorDomain` constant.
    static func isUnexplainedRefusal(_ error: NSError) -> Bool {
        switch (error.domain, error.code) {
        case ("HMErrorDomain", 80), ("HMFErrorDomain", 14): return true
        default: return false
        }
    }
}
