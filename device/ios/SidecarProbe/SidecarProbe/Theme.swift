import SwiftUI

/// Sidecar design tokens. The palette is the mark's: three colours, each with one job.
enum Theme {
    /// Ground. Never pure black.
    static let ink = Color(red: 14/255, green: 27/255, blue: 44/255)
    /// The bodies. Never pure white.
    static let paper = Color(red: 244/255, green: 241/255, blue: 232/255)
    /// The link. The only saturated colour; it marks what crosses the hitch.
    static let signal = Color(red: 255/255, green: 90/255, blue: 31/255)
    /// A body that exists but holds nothing yet.
    static let surface = Color(red: 34/255, green: 48/255, blue: 66/255)

    static let radius: CGFloat = 14
    static let gap: CGFloat = 20

    static func heroNumeral(_ s: String) -> Text {
        Text(s).font(.system(size: 54, weight: .semibold, design: .rounded).monospacedDigit())
    }
    static func label(_ s: String) -> Text {
        Text(s.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(1.4)
    }
}
