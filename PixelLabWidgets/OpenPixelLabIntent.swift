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
    }

    static var title: LocalizedStringResource = "使用 PixelLab 拍照"
    static var description = IntentDescription("通过相机控制按键或锁屏快捷入口快速启动 PixelLab")

    func perform() async throws -> some IntentResult {
        .result()
    }
}
