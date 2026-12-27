import SwiftUI
import UIKit

func shutterText(_ s: Double) -> String {
    guard s > 0 else { return "--" }
    return s >= 0.5 ? String(format: "%.1f\"", s) : "1/\(Int((1 / s).rounded()))"
}

// MARK: - Settings sheet: decoupled from 30Hz live sensor updates so native Liquid Glass Pickers never flicker

struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var pipeline: Pipeline
    @Binding var stack: StackMode
    @Binding var mirrorFront: Bool
    let available: Set<Pipeline>
    let maxBracket: Int
    let isFront: Bool
    let supportsControls: Bool
    let aspectRatio: CGFloat
    @Binding var dev: DevelopSettings
    @Binding var uiLayout: UILayoutStyle
    @Binding var shutterStyle: ShutterStyle
    @Binding var topBarItemsRaw: String
    var onResetApp: () -> Void = {}
    @AppStorage("hapticsEnabled") private var hapticsEnabled = true
    @AppStorage("cameraControlSliders") private var cameraControlSliders = true
    @AppStorage("autoFocusPeakingOnMF") private var autoFocusPeakingOnMF = true
    @AppStorage("highlightPreviewEnabled") private var highlightPreviewEnabled = false
    @AppStorage("photoAspect") private var photoAspect: PhotoAspect = .ratio3x2
    @AppStorage("enabledPhotoAspects") private var enabledPhotoAspectsRaw: String = PhotoAspect.defaultEnabledRaw
    @AppStorage("galleryStyle") private var galleryStyle: GalleryStyle = .grid
    @State private var showAdvanced = false
    @State private var confirmReset = false
    @State private var showTopBarEditor = false

    var body: some View {
        NavigationStack {
            Form {
                // 1. 拍摄与画质
                Section {
                    Picker("成像管线", selection: $pipeline) {
                        ForEach(Pipeline.allCases.filter { available.contains($0) }) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    Picker("画幅比例", selection: $photoAspect) {
                        ForEach(PhotoAspect.allCases) { a in
                            Text(a.title).tag(a)
                        }
                    }
                    if pipeline == .raw {
                        Picker("高光堆栈", selection: $stack) {
                            ForEach(StackMode.allCases) { Text($0.title).tag($0) }
                        }
                        .disabled(maxBracket < 2)
                    }
                    Toggle("HDR 输出", isOn: $dev.hdr)
                    Toggle("高光过曝预览（斑马纹）", isOn: $highlightPreviewEnabled)
                    if dev.hdr && pipeline.isRAW {
                        HDRControl(settings: $dev)
                    }
                    if pipeline.isRAW || dev.look != .natural || dev.grain > 0 {
                        HEIFControl(settings: $dev)
                    }
                    Toggle("前置自拍镜像", isOn: $mirrorFront)
                } header: {
                    Text("拍摄与画质")
                } footer: {
                    if pipeline == .raw && maxBracket >= 2 {
                        Text("\(pipeline.detail)。高光堆栈会在亮部溢出时自动加拍欠曝帧并在线性空间合成。")
                    } else {
                        Text(pipeline.detail)
                    }
                }

                // 2. RAW 冲洗默认
                if pipeline.isRAW {
                    Section {
                        HighlightControls(settings: $dev, front: isFront)
                        Toggle("自适应降噪与高光保护", isOn: $dev.adaptive)
                        DisclosureGroup("高级选项", isExpanded: $showAdvanced) {
                            Toggle("镜头畸变校正", isOn: $dev.lensCorrection)
                            PLSliderRow(
                                title: "色彩降噪",
                                value: $dev.colorNR,
                                range: 0...1,
                                step: 0.05,
                                format: { "\(Int(($0 * 100).rounded()))" }
                            )
                            Button("恢复默认冲洗参数", role: .destructive) {
                                let k = DevelopSettings()
                                dev.exposure = k.exposure; dev.saturation = k.saturation; dev.contrast = k.contrast
                                dev.sharpness = k.sharpness; dev.luminanceNR = k.luminanceNR; dev.colorNR = k.colorNR
                                dev.adaptive = k.adaptive; dev.highlights = k.highlights; dev.defringe = k.defringe
                                dev.portraitFill = k.portraitFill; dev.lensCorrection = k.lensCorrection
                            }
                            .tint(.orange)
                        }
                    } header: {
                        Text("RAW 冲洗默认")
                    }
                }

                // 3. 操控与外观
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("界面布局")
                        LayoutOptionPicker(selection: $uiLayout, cardHeight: 168)
                    }
                    .padding(.vertical, 4)

                    Picker("照片库样式", selection: $galleryStyle) {
                        ForEach(GalleryStyle.allCases) { st in
                            Text(st.title).tag(st)
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("快门样式")
                        HStack(spacing: 10) {
                            ForEach(ShutterStyle.allCases) { st in
                                let sel = shutterStyle == st
                                Button {
                                    PLHaptics.impact(.light)
                                    shutterStyle = st
                                } label: {
                                    VStack(spacing: 6) {
                                        ShutterButtonFace(style: st, scale: 0.64)
                                            .frame(width: 52, height: 52)
                                        Text(st.title)
                                            .font(.system(size: 11, weight: sel ? .bold : .medium))
                                            .foregroundStyle(sel ? .yellow : .white.opacity(0.75))
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(sel ? Color.yellow.opacity(0.14) : Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(sel ? Color.yellow : Color.clear, lineWidth: 1.25))
                                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    Button {
                        showTopBarEditor = true
                    } label: {
                        HStack {
                            Text("顶部工具栏与参数").foregroundStyle(.white)
                            Spacer()
                            Text("长按顶栏也可打开").font(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)

                    Toggle("触感反馈", isOn: $hapticsEnabled)
                    Toggle(isOn: $autoFocusPeakingOnMF) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("手动对焦自动开启峰值对焦")
                            Text("切入 MF 时自动在取景框高亮合焦边缘，也可在对焦波轮旁随时手动开关")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if supportsControls {
                        Toggle(isOn: $cameraControlSliders) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("相机按键调节参数")
                                Text("轻按并滑动相机控制键调节 EV、焦段与风格；关闭后仅保留重按拍照")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("操控与外观")
                }

                // 4. 存储与重置
                Section {
                    Toggle("存入系统相册", isOn: $dev.saveToPhotos)
                    if pipeline.isRAW {
                        Toggle("保留原始 DNG", isOn: $dev.saveDNG)
                        Toggle(isOn: $dev.keepApplePhoto) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("同时保存系统对照图")
                                Text("同步保存 Apple ISP 成片，便于画质与色彩标定")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button("恢复应用初始状态（保留图库）", role: .destructive) {
                        confirmReset = true
                    }
                } header: {
                    Text("存储与重置")
                } footer: {
                    Text("恢复初始状态将重置全部设置并重新进入引导，不会删除已拍摄的照片与 DNG。PixelLab · GR 风格基于 GR Color Engine by callmeSeva（PolyForm Noncommercial 1.0.0）")
                }
            }
            .sheet(isPresented: $showTopBarEditor) {
                TopBarCustomizerSheet(
                    rawSelection: $topBarItemsRaw,
                    pipeline: $pipeline,
                    stack: $stack,
                    available: available,
                    maxBracket: maxBracket,
                    dev: $dev,
                    aspectRatio: aspectRatio
                )
                .presentationDetents([.height(460), .large])
            }
            .confirmationDialog("恢复应用初始状态？", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("确认恢复（保留图库）", role: .destructive) {
                    onResetApp()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将重置界面布局、拍摄与冲洗设置为初始状态，并重新展示启动引导。图库中已保存的照片不会被删除。")
            }
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .tint(.yellow)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                        .tint(.yellow)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
        .tint(.yellow)
    }
}
