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
    /// and says what is known about the cause.
    static func unexplainedRefusal(_ error: NSError) -> HomeError {
        HomeError(
            "\(error.localizedDescription) (\(error.domain) \(error.code)) HomeKit refused this call. It has refused an iMCP+ Helper that had no window, likely because it counted the helper as running in the background. Whether the helper's hidden window prevents this isn't confirmed."
        )
    }

    /// Returns whether HomeKit's error is one of those refusals.
    ///
    /// HomeKit reports them as `HMErrorDomain` code 80
    /// ("Missing entitlement for API.")
    /// or as code 14 in the private `HMFErrorDomain` ("Request not handled.").
    /// A helper with no window got code 80 for a characteristic read
    /// and "Request not handled" for accessory identification.
    /// Scene action edits have been reported to fail the same way.
    /// That the missing window is the cause is an inference.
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
