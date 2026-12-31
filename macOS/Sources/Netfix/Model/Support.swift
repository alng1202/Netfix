import Foundation

/// The last-resort step when Netfix can't fix something. Change it here and every step follows.
enum Support {
    static let contactStep = "Ask someone you trust with computers for help."

    /// "Still not working? Ask someone you trust with computers for help."
    static var stillNotWorking: String { "Still not working? " + contactStep }
}
