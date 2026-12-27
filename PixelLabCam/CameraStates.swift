import Foundation
import Observation
import SwiftUI
import UIKit

/// Isolated high-frequency motion & level state.
/// Using `@Observable` ensures only `LevelMeterOverlay` and rotated icons re-render on tilt,
/// eliminating 90Hz full-screen `CameraScreen.body` rebuilds.
@MainActor
@Observable
final class MotionState {
    var uiRotation: Double = 0
    var levelAngle: Double = 0
    var levelFlat: Bool = false
    var levelBallX: Double = 0
    var levelBallY: Double = 0
    var compassHeading: Double = 0
    var hasCompass: Bool = false
}

/// Isolated high-frequency live histogram & waveform scope state.
/// Only `LiveScopeView` observes this object; `CameraScreen.body` never re-evaluates on scope ticks.
@MainActor
@Observable
final class ScopeState {
    var bins: [Float] = []
    var wave: UIImage? = nil
    var clip: Float = 0
}

/// Isolated high-frequency live camera sensor readouts (KVO / 4Hz meter).
/// Updating these never fires `CameraEngine.objectWillChange`.
@MainActor
@Observable
final class LiveReadoutState {
    var liveISO: Float = 0
    var liveShutter: Double = 0
    var liveKelvin: Float = 5500
    var liveTint: Float = 0
    var liveFocus: Float = 0.5
    var liveMeterEV: Float = 0
}
