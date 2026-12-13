import AudioToolbox
import AVFoundation
import CoreHaptics
import Foundation
import UIKit

enum PLHaptics {
    @MainActor private static var engine: CHHapticEngine?

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "hapticsEnabled") as? Bool ?? true
    }

    @MainActor private static func ensureEngine() -> CHHapticEngine? {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return nil }
        if engine == nil {
            if let e = try? CHHapticEngine() {
                e.playsHapticsOnly = true
                e.isAutoShutdownEnabled = true
                e.resetHandler = { Task { @MainActor in try? engine?.start() } }
                engine = e
            }
        }
        try? engine?.start()
        return engine
    }

    @MainActor private static func playTransient(intensity: Float, sharpness: Float) {
        guard enabled else { return }
        if let e = ensureEngine() {
            let ev = CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
                ],
                relativeTime: 0
            )
            if let pattern = try? CHHapticPattern(events: [ev], parameters: []),
               let player = try? e.makePlayer(with: pattern) {
                try? player.start(atTime: CHHapticTimeImmediate)
                return
            }
        }
        AudioServicesPlaySystemSound(1519)
    }

    @MainActor static func prepareSelection() {
        guard enabled else { return }
        _ = ensureEngine()
    }

    @MainActor static func selection() {
        playTransient(intensity: 0.42, sharpness: 0.85)
    }

    @MainActor static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        switch style {
        case .medium: playTransient(intensity: 0.72, sharpness: 0.65)
        default: playTransient(intensity: 0.52, sharpness: 0.75)
        }
    }
}

// MARK: - What the shutter produces
//
// Two independent choices, shown as two rows in the UI:
//   1. Pipeline: who turns sensor data into an image.
//   2. HDR: whether the saved HEIF carries highlight headroom (gain map) or is SDR only.
// Every combination is valid; the UI states exactly what each one is.

enum Pipeline: String, CaseIterable, Identifiable, Sendable {
    /// Bayer sensor data, demosaiced and developed in this app. No Apple denoise/sharpen/fusion.
    case raw
    /// Apple ProRAW: Apple's multi-frame fusion, saved as linear DNG, developed in this app.
    case proRAW
    /// Apple's camera ISP (Deep Fusion, Smart HDR, noise reduction). Same as the system camera.
    case system
    /// Apple's ISP at speed priority: single frame, lighter processing.
    case systemLight

    var id: String { rawValue }
    var title: String {
        switch self {
        case .raw: "RAW"
        case .proRAW: "ProRAW"
        case .system: "系统"
        case .systemLight: "系统·轻"
        }
    }
    var detail: String {
        switch self {
        case .raw: "传感器原始数据，本机冲洗，无系统降噪、锐化、多帧合成"
        case .proRAW: "苹果多帧合成的线性 RAW，本机冲洗"
        case .system: "系统相机同款 ISP：多帧合成、降噪、锐化"
        case .systemLight: "系统 ISP 单帧快速处理，涂抹更少"
        }
    }
    var isRAW: Bool { self == .raw || self == .proRAW }
    /// RAW development sliders apply.
    var developsInApp: Bool { isRAW }
}

/// Front sensor is square; like the system camera it can be cropped to a portrait or landscape frame.
enum FrontFrame: String, CaseIterable, Identifiable, Sendable {
    case portrait, landscape
    var id: String { rawValue }
    var aspect: AVCaptureDevice.AspectRatio { self == .portrait ? .ratio3x4 : .ratio4x3 }
    /// width / height of the saved photo
    var ratio: CGFloat { self == .portrait ? 3.0 / 4.0 : 4.0 / 3.0 }
}

struct Lens: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let type: AVCaptureDevice.DeviceType
    let position: AVCaptureDevice.Position
    /// Digital crop of the main sensor (2× on Air). Bayer RAW forbids zoom, so it's applied in development.
    let cropZoom: CGFloat

    var isFront: Bool { position == .front }

    static let back1x = Lens(id: "back1x", label: "1×", type: .builtInWideAngleCamera, position: .back, cropZoom: 1)
    static let back2x = Lens(id: "back2x", label: "2×", type: .builtInWideAngleCamera, position: .back, cropZoom: 2)
    /// Center Stage front camera. Its square sensor appears as an "ultra wide" device.
    static let front = Lens(id: "front", label: "前置", type: .builtInUltraWideCamera, position: .front, cropZoom: 1)
    static let frontFallback = Lens(id: "frontW", label: "前置", type: .builtInWideAngleCamera, position: .front, cropZoom: 1)
    static let back: [Lens] = [.back1x, .back2x]
}

enum StackMode: String, CaseIterable, Identifiable, Sendable {
    case off, auto, ev2, ev3
    var id: String { rawValue }
    var title: String { switch self { case .off: "关"; case .auto: "自动"; case .ev2: "2 档"; case .ev3: "3 档" } }
    func offsets(clipped: Float, capacity: Int) -> [Float] {
        guard capacity >= 2, self != .off else { return [0] }
        if self == .auto && clipped <= 0.002 { return [0] }
        if capacity >= 3 && (self == .ev3 || (self == .auto && clipped >= 0.006)) {
            return [0, -1.5, -3]
        }
        return [0, -2]
    }
}

// MARK: - Look and development

enum Look: Codable, Hashable, Identifiable, Sendable {
    case natural
    case gr(String)
    var id: String { switch self { case .natural: "natural"; case .gr(let s): "gr:" + s } }
    var label: String {
        switch self {
        case .natural: "自然"
        case .gr(let s): GRLooks.shared.label(s)
        }
    }
}

enum HEIFQuality: String, Codable, CaseIterable, Sendable {
    case fine, balanced, compact

    var quality: Double {
        switch self { case .fine: 0.95; case .balanced: 0.85; case .compact: 0.75 }
    }
    var label: String {
        switch self { case .fine: "精细 · 95%"; case .balanced: "均衡 · 85%"; case .compact: "节省空间 · 75%" }
    }
}

struct DevelopSettings: Codable, Sendable, Equatable {
    var look: Look = .natural
    var hdr = true
    // Optional so recipes from earlier versions remain decodable.
    var heifQuality: HEIFQuality? = .balanced
    var outputQuality: HEIFQuality { heifQuality ?? .fine }
    static let defaultPeak: Float = 4.8
    // Missing in v1.1 JSON: keep the old development until the user opts in.
    var hdrPeak: Float? = Self.defaultPeak
    var hdrAmount: Float = 1          // v1.1 CIRAWFilter strength, not display headroom
    var exposure: Float = 0           // EV on top of auto-matched exposure
    var saturation: Float = 1.12      // fitted to Apple's renders (see RAWColor)
    var contrast: Float = 0           // -1…1
    var adaptive = true
    var portraitFill: Bool? = true
    // Optional for recipes written before v1.3. Missing means use the original rendering.
    var highlights: Float? = 0.75
    var defringe: Bool? = true
    var sharpness: Float = 0
    var luminanceNR: Float = 0.1
    var colorNR: Float = 0.4
    var grain: Float = 0
    var lensCorrection = true
    var saveDNG = true
    var keepApplePhoto = false
    var saveToPhotos = true
}


extension Pipeline {
    func hardwareZoom(_ lens: Lens) -> CGFloat { isRAW ? 1 : lens.cropZoom }
    func previewZoom(_ lens: Lens) -> CGFloat { isRAW ? lens.cropZoom : 1 }
}

extension DevelopSettings {
    func noise(iso: Float) -> Float {
        guard adaptive, iso > 0 else { return luminanceNR }
        return min(1, luminanceNR * min(3.5, max(0.4, sqrt(iso / 400))))
    }
}
