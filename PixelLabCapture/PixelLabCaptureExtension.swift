import LockedCameraCapture
import SwiftUI

@main
struct PixelLabCaptureExtension: LockedCameraCaptureExtension {
    var body: some LockedCameraCaptureExtensionScene {
        LockedCameraCaptureUIScene { session in
            CameraScreen(
                lockedContentURL: session.sessionContentURL,
                onOpenFullApp: {
                    Task {
                        let activity = NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture)
                        try? await session.openApplication(for: activity)
                    }
                }
            )
            .preferredColorScheme(.dark)
            .statusBarHidden()
        }
    }
}
