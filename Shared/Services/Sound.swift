import Foundation

/// The system sounds the beep tool accepts. Foundation-only so both the macOS
/// app and the iOS app compile it; the macOS side plays them with NSSound.
enum Sound: String, Hashable, CaseIterable {
    static let `default`: Sound = .sosumi

    case basso = "Basso"
    case blow = "Blow"
    case bottle = "Bottle"
    case frog = "Frog"
    case funk = "Funk"
    case glass = "Glass"
    case hero = "Hero"
    case morse = "Morse"
    case ping = "Ping"
    case pop = "Pop"
    case purr = "Purr"
    case sosumi = "Sosumi"
    case submarine = "Submarine"
    case tink = "Tink"
}
