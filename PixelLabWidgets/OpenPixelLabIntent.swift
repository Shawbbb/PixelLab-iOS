import AppIntents
import LockedCameraCapture

struct OpenPixelLabIntent: CameraCaptureIntent {
    struct AppContext: Codable, Sendable {
        var hdr: Bool = true
        var saveDNG: Bool = true
        var keepApplePhoto: Bool = false
        var saveToPhotos: Bool = true
        var heifQuality: String = "balanced"
        var stackMode: String = "auto"
        var mirrorFront: Bool = true
        var hapticsEnabled: Bool = true
        var cameraControlSliders: Bool = true
        var uiLayout: String? = nil
        var watermark: Bool? = nil
        var watermarkStyle: String? = nil
        var watermarkPosition: String? = nil
        var watermarkFont: String? = nil
        var watermarkScale: Double? = nil
        var watermarkShowDevice: Bool? = nil
        var watermarkShowExif: Bool? = nil
        var watermarkShowDate: Bool? = nil
        var shutterStyle: String? = nil
        var gridEnabled: Bool? = nil
        var gridStyle: String? = nil
        var showLevel: Bool? = nil
        var levelTolerance: Double? = nil
        var levelHaptics: Bool? = nil
        var flashMode: String? = nil
        var timerSeconds: Int? = nil
        var showWaveform: Bool? = nil
        var topBarItems: String? = nil
        var topBarOrder: String? = nil
    }

    static var title: LocalizedStringResource = "使用 PixelLab 拍照"
    static var description = IntentDescription("通过相机控制按键或锁屏快捷入口快速启动 PixelLab")

    func perform() async throws -> some IntentResult {
        .result()
    }
}
