import SwiftUI

/// Timing for user-triggered changes. Continuous input uses no animation.
struct InteractionMotion: DynamicProperty {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var feedback: Animation? { reduceMotion ? nil : .easeOut(duration: 0.12) }
    var presentation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.18) }
}
