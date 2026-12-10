import AVFoundation
import Foundation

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
    var offsets: [Float] {
        switch self {
        case .off: [0]
        case .auto, .ev2: [0, -2]
        case .ev3: [0, -1.5, -3]
        }
    }
}

// MARK: - Look and development

enum Look: Hashable, Identifiable, Sendable {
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

struct DevelopSettings: Sendable, Equatable {
    var look: Look = .natural
    var hdr = true
    var hdrAmount: Float = 1          // headroom strength 0…2
    var exposure: Float = 0           // EV on top of auto-matched exposure
    var saturation: Float = 1.12      // fitted to Apple's renders (see RAWColor)
    var contrast: Float = 0           // -1…1
    var sharpness: Float = 0
    var luminanceNR: Float = 0.1
    var colorNR: Float = 0.4
    var grain: Float = 0
    var lensCorrection = true
    var saveDNG = true
    var keepApplePhoto = false
    var saveToPhotos = true
}
