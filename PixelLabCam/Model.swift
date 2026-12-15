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

/// Photo output aspect ratio (default 3:2, plus native 4:3, cinema 16:9 and 21:9).
enum PhotoAspect: String, CaseIterable, Identifiable, Codable, Sendable {
    case ratio3x2 = "3:2"
    case ratio4x3 = "4:3"
    case ratio16x9 = "16:9"
    case ratio21x9 = "21:9"

    var id: String { rawValue }
    var title: String { rawValue }
    /// Portrait width / height ratio (e.g. 2/3 for 3:2, 3/4 for 4:3, 9/16 for 16:9, 9/21 for 21:9).
    var portraitRatio: CGFloat {
        switch self {
        case .ratio3x2: 2.0 / 3.0
        case .ratio4x3: 3.0 / 4.0
        case .ratio16x9: 9.0 / 16.0
        case .ratio21x9: 9.0 / 21.0
        }
    }
    /// Landscape width / height ratio (inverse of portraitRatio).
    var landscapeRatio: CGFloat { 1.0 / portraitRatio }

    static let defaultEnabledRaw: String = allCases.map(\.rawValue).joined(separator: ",")
    static func decodeEnabled(_ raw: String) -> [PhotoAspect] {
        let items = raw.split(separator: ",").compactMap { PhotoAspect(rawValue: String($0)) }
        return items.isEmpty ? allCases : items
    }
    static func encodeEnabled(_ items: [PhotoAspect]) -> String {
        let valid = items.isEmpty ? allCases : items
        return valid.map(\.rawValue).joined(separator: ",")
    }
}

/// Photo library presentation style.
enum GalleryStyle: String, CaseIterable, Identifiable, Sendable {
    case grid
    case filmstrip
    var id: String { rawValue }
    var title: String { self == .grid ? "网格" : "胶卷集" }
}

/// Front sensor is square; like the system camera it can be cropped to a portrait or landscape frame.
enum FrontFrame: String, CaseIterable, Identifiable, Sendable {
    case portrait, landscape
    var id: String { rawValue }
    var aspect: AVCaptureDevice.AspectRatio { self == .portrait ? .ratio3x4 : .ratio4x3 }
    /// width / height of the saved photo
    var ratio: CGFloat { self == .portrait ? 3.0 / 4.0 : 4.0 / 3.0 }
}

enum CameraModel {
    static let identifier: String = {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        #else
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: info.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        #endif
    }()

    static var is15Pro: Bool { identifier == "iPhone16,1" }
    static var displayName: String {
        switch identifier {
        case "iPhone16,1": "iPhone 15 Pro"
        case "iPhone18,4": "iPhone Air"
        default: "iPhone"
        }
    }
}

struct Lens: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let type: AVCaptureDevice.DeviceType
    let position: AVCaptureDevice.Position
    /// Digital crop within a physical camera. Bayer RAW forbids zoom, so it's applied in development.
    let cropZoom: CGFloat

    var isFront: Bool { position == .front }

    static let ultraWide = Lens(id: "back05x", label: "0.5×", type: .builtInUltraWideCamera, position: .back, cropZoom: 1)
    static let tele3x = Lens(id: "back3x", label: "3×", type: .builtInTelephotoCamera, position: .back, cropZoom: 1)
    static let back1x = Lens(id: "back1x", label: "1×", type: .builtInWideAngleCamera, position: .back, cropZoom: 1)
    static let back2x = Lens(id: "back2x", label: "2×", type: .builtInWideAngleCamera, position: .back, cropZoom: 2)
    /// Center Stage front camera. Its square sensor appears as an "ultra wide" device.
    static let front = Lens(id: "front", label: "前置", type: .builtInUltraWideCamera, position: .front, cropZoom: 1)
    static let frontFallback = Lens(id: "frontW", label: "前置", type: .builtInWideAngleCamera, position: .front, cropZoom: 1)
    static let back: [Lens] = [.back1x, .back2x]

    static func rearChoices(ultraWide: Bool, tele3x: Bool) -> [Lens] {
        (ultraWide ? [.ultraWide] : []) + back + (tele3x ? [.tele3x] : [])
    }

    func sharesCamera(with other: Lens) -> Bool {
        position == other.position && type == other.type
    }

    func adjacent(in choices: [Lens], closer: Bool) -> Lens? {
        guard let i = choices.firstIndex(of: self) else { return nil }
        let next = i + (closer ? 1 : -1)
        return choices.indices.contains(next) ? choices[next] : nil
    }
}

enum WBPreset: Int, CaseIterable, Identifiable, Sendable {
    case auto = 0
    case tungsten
    case fluorescent
    case daylight
    case flash
    case cloudy
    case shade

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .auto: "自动"
        case .tungsten: "钨丝"
        case .fluorescent: "荧光"
        case .daylight: "日光"
        case .flash: "闪光"
        case .cloudy: "阴天"
        case .shade: "阴影"
        }
    }
    var icon: String {
        switch self {
        case .auto: "a.circle"
        case .tungsten: "lightbulb"
        case .fluorescent: "lamp.ceiling"
        case .daylight: "sun.max"
        case .flash: "bolt"
        case .cloudy: "cloud"
        case .shade: "house"
        }
    }
    var kelvin: Float? {
        switch self {
        case .auto: nil
        case .tungsten: 3200
        case .fluorescent: 4000
        case .daylight: 5200
        case .flash: 5500
        case .cloudy: 6000
        case .shade: 7200
        }
    }
    var tint: Float {
        switch self {
        case .auto: 0
        case .tungsten: 0
        case .fluorescent: 12
        case .daylight: 0
        case .flash: 4
        case .cloudy: 4
        case .shade: 6
        }
    }
}

enum StackMode: String, CaseIterable, Identifiable, Sendable {
    case off, auto, ev2, ev3
    var id: String { rawValue }
    var title: String { switch self { case .off: "关"; case .auto: "自动"; case .ev2: "2 档"; case .ev3: "3 档" } }
    func offsets(clipped: Float, capacity: Int) -> [Float] {
        guard capacity >= 2, self != .off else { return [0] }
        if self == .auto && clipped <= 0.0008 { return [0] }
        if capacity >= 3 && (self == .ev3 || (self == .auto && clipped >= 0.003)) {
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
    // Signed, scene-linear exposure trims. Missing fields mean neutral in older recipes.
    var highlightEV: Float?
    var shadowEV: Float?
    var whiteEV: Float?
    var blackEV: Float?
    var defringe: Bool? = true
    var sharpness: Float = 0
    var luminanceNR: Float = 0.1
    var colorNR: Float = 0.4
    var grain: Float = 0
    var lensCorrection = true
    var saveDNG = true
    var keepApplePhoto = false
    var saveToPhotos = true
    var watermark: Bool? = false
    var watermarkStyle: WatermarkStyle? = .overlay
    var watermarkPosition: WatermarkPosition? = .split
    var watermarkFont: WatermarkFont? = .sans
    var watermarkScale: Float? = 1.0
    var watermarkShowDevice: Bool? = true
    var watermarkShowExif: Bool? = true
    var watermarkShowDate: Bool? = false
    var watermarkEnabled: Bool { watermark == true }
}

enum FlashMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case off
    case auto
    case on

    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "关闭"
        case .auto: "自动"
        case .on: "开启"
        }
    }
    var icon: String {
        switch self {
        case .off: "bolt.slash"
        case .auto: "bolt.badge.a"
        case .on: "bolt.fill"
        }
    }
    var next: FlashMode {
        switch self {
        case .off: .auto
        case .auto: .on
        case .on: .off
        }
    }
    var avMode: AVCaptureDevice.FlashMode {
        switch self {
        case .off: .off
        case .auto: .auto
        case .on: .on
        }
    }
}

enum LevelSensitivity: String, CaseIterable, Identifiable, Codable, Sendable {
    case tight
    case normal
    case relaxed

    var id: String { rawValue }
    var title: String {
        switch self {
        case .tight: "精密 (±0.6°)"
        case .normal: "标准 (±1.2°)"
        case .relaxed: "宽松 (±2.5°)"
        }
    }
    var threshold: Double {
        switch self {
        case .tight: 0.6
        case .normal: 1.2
        case .relaxed: 2.5
        }
    }
}

enum WatermarkStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case overlay
    case frame

    var id: String { rawValue }
    var title: String {
        switch self {
        case .overlay: "画面叠字"
        case .frame: "底部白框"
        }
    }
}

enum WatermarkPosition: String, CaseIterable, Identifiable, Codable, Sendable {
    case split
    case leading
    case center
    case trailing

    var id: String { rawValue }
    var title: String {
        switch self {
        case .split: "两端"
        case .leading: "靠左"
        case .center: "居中"
        case .trailing: "靠右"
        }
    }
}

enum WatermarkFont: String, CaseIterable, Identifiable, Codable, Sendable {
    case sans
    case mono
    case serif

    var id: String { rawValue }
    var title: String {
        switch self {
        case .sans: "无衬线"
        case .mono: "等宽"
        case .serif: "衬线"
        }
    }
}

enum ShutterStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case classicGlass
    case leicaAmber
    case minimalDial
    case cinemaRed

    var id: String { rawValue }
    var title: String {
        switch self {
        case .classicGlass: "经典玻璃"
        case .leicaAmber: "徕卡琥珀"
        case .minimalDial: "精密表盘"
        case .cinemaRed: "电影红点"
        }
    }
}

enum GridMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case thirds
    case golden
    case diagonal
    case crosshair

    var id: String { rawValue }
    var title: String {
        switch self {
        case .thirds: "九宫格"
        case .golden: "黄金比例"
        case .diagonal: "对角线"
        case .crosshair: "中心十字"
        }
    }
}

enum TopBarItem: String, CaseIterable, Identifiable, Codable, Sendable {
    case pipeline
    case hdr
    case aspect
    case flash
    case timer
    case grid
    case level
    case watermark

    var id: String { rawValue }
    var title: String {
        switch self {
        case .pipeline: "保留 RAW (DNG)"
        case .hdr: "HDR 输出"
        case .aspect: "画幅比例"
        case .flash: "闪光灯"
        case .timer: "倒计时"
        case .grid: "构图分割线"
        case .level: "水平仪"
        case .watermark: "照片水印"
        }
    }
    var shortTitle: String {
        switch self {
        case .pipeline: "RAW"
        case .hdr: "HDR"
        case .aspect: "画幅"
        case .flash: "闪光"
        case .timer: "定时"
        case .grid: "网格"
        case .level: "水平"
        case .watermark: "水印"
        }
    }
    var icon: String {
        switch self {
        case .pipeline: "camera.aperture"
        case .hdr: "sparkles"
        case .aspect: "aspectratio"
        case .flash: "bolt.fill"
        case .timer: "timer"
        case .grid: "grid"
        case .level: "level"
        case .watermark: "text.below.photo"
        }
    }
    static let defaultItems: [TopBarItem] = [.pipeline, .hdr, .aspect, .flash, .timer, .grid, .level, .watermark]

    static func decode(_ raw: String) -> [TopBarItem] {
        let items = raw.split(separator: ",").compactMap { TopBarItem(rawValue: String($0)) }
        return items.isEmpty ? defaultItems : items
    }

    static func decodeOrder(_ raw: String) -> [TopBarItem] {
        var seen = Set<TopBarItem>()
        var result: [TopBarItem] = []
        for item in raw.split(separator: ",").compactMap({ TopBarItem(rawValue: String($0)) }) {
            if seen.insert(item).inserted { result.append(item) }
        }
        for item in defaultItems where seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }

    static func encode(_ items: [TopBarItem]) -> String {
        items.map(\.rawValue).joined(separator: ",")
    }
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
