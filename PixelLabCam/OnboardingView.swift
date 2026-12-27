import AVFoundation
import Photos
import SwiftUI

enum UILayoutStyle: String, CaseIterable, Identifiable {
    case island
    case classic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .island: "灵动布局"
        case .classic: "经典布局"
        }
    }

    var subtitle: String {
        switch self {
        case .island: "直方图与参数环绕灵动岛，底部参数栏与硬件圆角同心，快门居中并随波轮弹性上移"
        case .classic: "初版经典排布：顶部功能开关，底部依次为直方图/波轮、参数栏与快门行"
        }
    }
}

struct OnboardingView: View {
    @Binding var uiLayout: UILayoutStyle
    @Binding var saveDNG: Bool
    @Binding var keepApplePhoto: Bool
    @Binding var hdr: Bool
    @Binding var saveToPhotos: Bool
    let onFinish: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var step = 0
    @State private var cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var photoStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)

    private var cameraGranted: Bool {
        cameraStatus == .authorized || AVCaptureDevice.default(for: .video) == nil
    }

    private var photoGranted: Bool {
        photoStatus == .authorized || photoStatus == .limited
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                // Top progress indicator
                HStack(spacing: 8) {
                    ForEach(0..<3, id: \.self) { i in
                        Capsule()
                            .fill(i <= step ? Color.yellow : Color.white.opacity(0.18))
                            .frame(height: 3.5)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 16)
                .padding(.bottom, 12)

                Group {
                    switch step {
                    case 0: permissionsStep
                    case 1: layoutStep
                    default: defaultsStep
                    }
                }
                .animation(.snappy(duration: 0.28), value: step)

                // Bottom navigation controls
                HStack(spacing: 12) {
                    if step > 0 {
                        Button {
                            PLHaptics.impact(.light)
                            withAnimation(.snappy(duration: 0.26)) { step -= 1 }
                        } label: {
                            Text("上一步")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(height: 52)
                                .padding(.horizontal, 22)
                                .background(Color.white.opacity(0.1), in: Capsule())
                        }
                    }

                    Button {
                        PLHaptics.impact(.light)
                        if step < 2 {
                            withAnimation(.snappy(duration: 0.26)) { step += 1 }
                        } else {
                            onFinish()
                        }
                    } label: {
                        Text(primaryButtonTitle)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(primaryButtonEnabled ? Color.yellow : Color.yellow.opacity(0.35), in: Capsule())
                    }
                    .disabled(!primaryButtonEnabled)
                }
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { refreshAuth() }
        .onChange(of: scenePhase) { _, p in
            if p == .active { refreshAuth() }
        }
    }

    private var primaryButtonTitle: String {
        switch step {
        case 0: cameraGranted ? "下一步" : "请先允许相机权限"
        case 1: "下一步"
        default: "开始拍摄"
        }
    }

    private var primaryButtonEnabled: Bool {
        cameraGranted
    }

    // MARK: Step 1 — Permissions

    private var permissionsStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("欢迎使用 PixelLab")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("RAW 摄影与实时直方图需要以下权限，授权后即可开始拍摄。")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.top, 20)

                VStack(spacing: 14) {
                    permissionCard(
                        icon: "camera.fill",
                        title: "相机访问（必需）",
                        detail: "用于实时取景、手动曝光控制与 RAW / ProRAW 拍摄",
                        granted: cameraGranted,
                        denied: cameraStatus == .denied || cameraStatus == .restricted
                    ) {
                        Task {
                            _ = await AVCaptureDevice.requestAccess(for: .video)
                            await MainActor.run { refreshAuth() }
                        }
                    }

                    permissionCard(
                        icon: "photo.on.rectangle.angled",
                        title: "系统相册写入（推荐）",
                        detail: "将冲洗完成的 HDR HEIF、DNG 与对照图同步保存到系统相册",
                        granted: photoGranted,
                        denied: photoStatus == .denied || photoStatus == .restricted
                    ) {
                        Task {
                            _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                            await MainActor.run { refreshAuth() }
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
        }
    }

    private func permissionCard(
        icon: String,
        title: String,
        detail: String,
        granted: Bool,
        denied: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(granted ? .black : .yellow)
                .frame(width: 44, height: 44)
                .background(granted ? Color.yellow : Color.yellow.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.yellow)
            } else if denied {
                Button("去设置") {
                    #if !APP_EXTENSION
                    if let u = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(u)
                    }
                    #endif
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.yellow)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Color.yellow.opacity(0.16), in: Capsule())
            } else {
                Button("授权") {
                    PLHaptics.impact(.light)
                    action()
                }
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Color.yellow, in: Capsule())
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(granted ? Color.yellow.opacity(0.45) : Color.white.opacity(0.1), lineWidth: 1)
        )
    }

    // MARK: Step 2 — Layout Choice

    private var layoutStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("选择取景界面布局")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("两套布局共享全部最新操控与算法，之后随时可在设置中切换。")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.top, 16)

                LayoutOptionPicker(selection: $uiLayout, cardHeight: 230)

                Text(uiLayout.subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .padding(.horizontal, 24)
        }
    }

    // MARK: Step 3 — Basic Defaults

    private var defaultsStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("基础拍摄设置")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("先确认你的常用偏好，之后随时可以在设置页修改。")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.top, 16)

                VStack(spacing: 12) {
                    toggleCard(
                        title: "保留原始 DNG",
                        detail: "拍摄 RAW 时保留未压缩的 Bayer DNG，支持在 App 内反复二次冲洗",
                        isOn: $saveDNG
                    )
                    toggleCard(
                        title: "同时保存系统对照拍摄",
                        detail: "每次拍摄后额外记录一张 Apple 原生 ISP 成片，便于画质与色彩对照",
                        isOn: $keepApplePhoto
                    )
                    toggleCard(
                        title: "HDR 增益图输出",
                        detail: "输出 8-bit Display P3 HEIF + 双增益图，兼容系统相册、微信与小红书",
                        isOn: $hdr
                    )
                    toggleCard(
                        title: "自动存入系统相册",
                        detail: "拍摄完成后自动写入 iPhone 系统相册，同时保留 App 内独立图库",
                        isOn: $saveToPhotos
                    )
                }
            }
            .padding(.horizontal, 24)
        }
    }

    private func toggleCard(title: String, detail: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(.yellow)
        .padding(16)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
    }

    private func refreshAuth() {
        cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
        photoStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    }
}

/// Reusable dual-card visual layout picker shared by Onboarding and Settings.
struct LayoutOptionPicker: View {
    @Binding var selection: UILayoutStyle
    var cardHeight: CGFloat = 176

    var body: some View {
        HStack(spacing: 12) {
            optionCard(.island)
            optionCard(.classic)
        }
    }

    private func optionCard(_ style: UILayoutStyle) -> some View {
        let selected = selection == style
        return Button {
            PLHaptics.impact(.light)
            withAnimation(.snappy(duration: 0.22)) { selection = style }
        } label: {
            VStack(spacing: 10) {
                miniMockup(style)
                    .frame(height: cardHeight)
                HStack(spacing: 5) {
                    Text(style.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(selected ? .yellow : .white)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.yellow)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(selected ? Color.yellow.opacity(0.1) : Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(selected ? Color.yellow : Color.white.opacity(0.12), lineWidth: selected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.borderless)
    }

    private func miniMockup(_ style: UILayoutStyle) -> some View {
        let phoneH = cardHeight
        let phoneW = (phoneH * 420.0 / 912.0).rounded()
        let vfH = (phoneW * 4.0 / 3.0).rounded()
        let topH = (phoneH * 98.0 / 912.0).rounded()
        let scale = phoneW / 92.0

        return ZStack {
            RoundedRectangle(cornerRadius: 18 * scale, style: .continuous)
                .fill(Color.black)

            VStack(spacing: 0) {
                // Top area: identical height in both layouts so viewfinders align 1:1
                VStack(spacing: 3 * scale) {
                    if style == .island {
                        HStack(spacing: 3 * scale) {
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.45)).frame(height: 5.5 * scale)
                            Capsule().fill(Color.white.opacity(0.18)).frame(width: 26 * scale, height: 7.5 * scale)
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.45)).frame(height: 5.5 * scale)
                        }
                        .padding(.horizontal, 6 * scale)
                    } else {
                        Capsule().fill(Color.white.opacity(0.18)).frame(width: 26 * scale, height: 7.5 * scale)
                    }

                    HStack(spacing: 2.5 * scale) {
                        Capsule().fill(Color.orange).frame(width: 12 * scale, height: 4.5 * scale)
                        Capsule().fill(Color.yellow).frame(width: 10 * scale, height: 4.5 * scale)
                        Circle().fill(Color.white.opacity(0.32)).frame(width: 4.5 * scale, height: 4.5 * scale)
                        Circle().fill(Color.white.opacity(0.32)).frame(width: 4.5 * scale, height: 4.5 * scale)
                    }
                }
                .frame(width: phoneW, height: topH, alignment: .bottom)
                .padding(.bottom, 2 * scale)

                // Viewfinder: exact 3:4 full width, identical size & position in both cards
                Rectangle()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: phoneW, height: vfH)
                    .overlay(alignment: .bottom) {
                        Capsule().fill(Color.black.opacity(0.6)).frame(width: 18 * scale, height: 6 * scale).padding(.bottom, 3 * scale)
                    }

                // Bottom area: remaining height
                if style == .island {
                    VStack(spacing: 0) {
                        Spacer(minLength: 1)
                        miniShutterRow(scale: scale)
                        Spacer(minLength: 1)
                        miniParamRow(scale: scale)
                            .padding(.horizontal, 7 * scale)
                            .padding(.bottom, 6 * scale)
                    }
                    .frame(width: phoneW)
                    .frame(maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        Spacer(minLength: 1)
                        HStack(spacing: 4 * scale) {
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.42)).frame(width: 28 * scale, height: 7 * scale)
                            Spacer(minLength: 2)
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.25)).frame(width: 24 * scale, height: 7 * scale)
                        }
                        .padding(.horizontal, 7 * scale)
                        Spacer(minLength: 1)
                        miniParamRow(scale: scale)
                            .padding(.horizontal, 5 * scale)
                        Spacer(minLength: 1)
                        miniShutterRow(scale: scale)
                            .padding(.bottom, 5 * scale)
                    }
                    .frame(width: phoneW)
                    .frame(maxHeight: .infinity)
                }
            }
            .frame(width: phoneW, height: phoneH)
            .clipShape(RoundedRectangle(cornerRadius: 18 * scale, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18 * scale, style: .continuous)
                    .stroke(Color.white.opacity(0.24), lineWidth: 1.5)
            )
        }
        .frame(width: phoneW, height: phoneH)
    }

    private func miniShutterRow(scale: CGFloat) -> some View {
        HStack(spacing: 0) {
            Circle().fill(Color.white.opacity(0.25)).frame(width: 8 * scale, height: 8 * scale)
            Spacer(minLength: 1)
            Circle().fill(Color.white.opacity(0.18)).frame(width: 8 * scale, height: 8 * scale)
            Spacer(minLength: 1)
            Circle().fill(Color.white).frame(width: 12 * scale, height: 12 * scale)
                .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1.5).frame(width: 15.5 * scale, height: 15.5 * scale))
            Spacer(minLength: 1)
            Circle().fill(Color.white.opacity(0.18)).frame(width: 8 * scale, height: 8 * scale)
            Spacer(minLength: 1)
            Circle().fill(Color.white.opacity(0.18)).frame(width: 8 * scale, height: 8 * scale)
        }
        .padding(.horizontal, 6 * scale)
    }

    private func miniParamRow(scale: CGFloat) -> some View {
        HStack(spacing: 3 * scale) {
            Circle().fill(Color.yellow.opacity(0.6)).frame(width: 8.5 * scale, height: 8.5 * scale)
            ForEach(0..<4, id: \.self) { _ in
                Capsule().fill(Color.white.opacity(0.32)).frame(height: 5.5 * scale)
            }
        }
    }
}
