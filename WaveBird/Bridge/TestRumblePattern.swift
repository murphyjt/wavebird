import Foundation

enum TestRumblePattern: String, CaseIterable, Identifiable, Sendable {
    case both
    case left
    case right
    case alternate
    case ramp

    var id: String { rawValue }
    var label: String {
        switch self {
        case .both:      return String(localized: "Both")
        case .left:      return String(localized: "Left")
        case .right:     return String(localized: "Right")
        case .alternate: return String(localized: "Alternate")
        case .ramp:      return String(localized: "Ramp")
        }
    }
}
