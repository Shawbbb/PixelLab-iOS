import SwiftUI
import UIKit

struct TopBarCustomizerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var rawSelection: String
    @Binding var pipeline: Pipeline
    @Binding var stack: StackMode
    let available: Set<Pipeline>
    let maxBracket: Int
    @Binding var dev: DevelopSettings
    let aspectRatio: CGFloat
    var initialItem: TopBarItem = .grid

    @AppStorage("topBarOrder") private var orderRaw = TopBarItem.encode(TopBarItem.defaultItems)
    @AppStorage("flashMode") private var flashMode: FlashMode = .off
    @AppStorage("timerSeconds") private var timerSeconds = 0
    @AppStorage("gridStyle") private var gridStyle: GridMode = .thirds
    @AppStorage("levelTolerance") private var levelTolerance: Double = 1.2
    @AppStorage("levelHaptics") private var levelHaptics = true
    @AppStorage("levelBallSensitivity") private var levelBallSensitivity: Double = 1.8
    @AppStorage("levelBallTriggerAngle") private var levelBallTriggerAngle: Double = 18.0
    @AppStorage("watermarkStyle") private var watermarkStyle: WatermarkStyle = .overlay
    @AppStorage("watermarkPosition") private var watermarkPosition: WatermarkPosition = .split
    @AppStorage("watermarkFont") private var watermarkFont: WatermarkFont = .sans
    @AppStorage("watermarkScale") private var watermarkScale: Double = 1.0
    @AppStorage("watermarkShowDevice") private var watermarkShowDevice = true
    @AppStorage("watermarkShowExif") private var watermarkShowExif = true
    @AppStorage("watermarkShowDate") private var watermarkShowDate = false
    @AppStorage("highlightPreviewEnabled") private var highlightPreviewEnabled = false
    @AppStorage("photoAspect") private var photoAspect: PhotoAspect = .ratio3x2
    @AppStorage("enabledPhotoAspects") private var enabledPhotoAspectsRaw: String = PhotoAspect.defaultEnabledRaw

    @State private var allOrder: [TopBarItem] = TopBarItem.defaultItems
    @State private var enabledSet: Set<TopBarItem> = Set(TopBarItem.defaultItems)
    @State private var selected: TopBarItem = .grid
    @State private var draggingItem: TopBarItem? = nil
    @State private var dragStartCenterX: CGFloat = 0
    @State private var dragCurrentCenterX: CGFloat = 0
    @State private var stripWidth: CGFloat = 360

    private var tileSpacing: CGFloat { 6 }
    private var tileWidth: CGFloat {
        let count = CGFloat(max(1, allOrder.count))
        return max(34, (stripWidth - tileSpacing * (count - 1)) / count)
    }
    private var tileStep: CGFloat { tileWidth + tileSpacing }
    private func centerX(forIndex idx: Int) -> CGFloat {
        CGFloat(idx) * tileStep + tileWidth / 2
    }

    private func syncLiveTopBar() {
        orderRaw = TopBarItem.encode(allOrder)
        let activeOrdered = allOrder.filter { enabledSet.contains($0) }
        rawSelection = TopBarItem.encode(activeOrdered.isEmpty ? [.pipeline] : activeOrdered)
    }

    private func toggleEnabled(_ item: TopBarItem, to on: Bool) {
        if on {
            enabledSet.insert(item)
        } else if enabledSet.count > 1 {
            enabledSet.remove(item)
        } else {
            return
        }
        syncLiveTopBar()
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                // Horizontal icon menu: absolute-positioned slots eliminate all swap flicker
                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .topLeading) {
                        ForEach(TopBarItem.allCases) { item in
                            toolStripTile(item)
                        }
                    }
                    .coordinateSpace(name: "toolStripZ")
                    .frame(maxWidth: .infinity)
                    .frame(height: 58)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
                        if w > 100 { stripWidth = w }
                    }
                    .padding(.horizontal, 16)

                    Text("点击图标配置参数 · 长按图标左右拖动实时排序")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .padding(.top, 4)

                // Selected tool detail & visual editor
                ScrollView {
                    VStack(spacing: 12) {
                        // Top-bar visibility toggle card
                        HStack(spacing: 12) {
                            Image(systemName: selected.icon)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.yellow)
                                .frame(width: 34, height: 34)
                                .background(Color.yellow.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(selected.title)
                                    .font(.system(size: 15, weight: .semibold))
                                Text(enabledSet.contains(selected) ? "当前已显示在顶部快捷栏" : "当前已隐藏，不会显示在顶部栏")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { enabledSet.contains(selected) },
                                set: { toggleEnabled(selected, to: $0) }
                            ))
                            .labelsHidden()
                            .tint(.yellow)
                            .disabled(enabledSet.contains(selected) && enabledSet.count <= 1)
                        }
                        .padding(14)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        toolVisualDetail(selected)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("顶部工具栏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("恢复默认") {
                        PLHaptics.impact(.light)
                        withAnimation(.snappy(duration: 0.24)) {
                            allOrder = TopBarItem.defaultItems
                            enabledSet = Set(TopBarItem.defaultItems)
                            syncLiveTopBar()
                        }
                    }
                    .tint(.yellow)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                        .tint(.yellow)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.yellow)
        .onAppear {
            allOrder = TopBarItem.decodeOrder(orderRaw)
            enabledSet = Set(TopBarItem.decode(rawSelection))
            selected = initialItem
        }
    }

    private func toolStripTile(_ item: TopBarItem) -> some View {
        let isSelected = selected == item
        let isEnabled = enabledSet.contains(item)
        let isDragging = draggingItem == item
        let slotIndex = allOrder.firstIndex(of: item) ?? 0
        let posX = isDragging ? dragCurrentCenterX : centerX(forIndex: slotIndex)

        return VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: item.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isSelected ? .yellow : (isEnabled ? .white : .white.opacity(0.35)))
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                Circle()
                    .fill(isEnabled ? Color.yellow : Color.white.opacity(0.18))
                    .frame(width: 5.5, height: 5.5)
                    .padding(4)
            }
            Text(item.shortTitle)
                .font(.system(size: 10, weight: isSelected ? .bold : .medium))
                .foregroundStyle(isSelected ? .yellow : (isEnabled ? .white.opacity(0.85) : .white.opacity(0.35)))
                .lineLimit(1)
        }
        .padding(.vertical, 6)
        .frame(width: tileWidth, height: 56)
        .background(
            isSelected ? Color.yellow.opacity(0.16) : Color.white.opacity(isEnabled ? 0.08 : 0.03),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isSelected ? Color.yellow : Color.white.opacity(isDragging ? 0.45 : 0.1), lineWidth: isSelected ? 1.4 : 0.8)
        )
        .scaleEffect(isDragging ? 1.1 : 1)
        .shadow(color: isDragging ? .black.opacity(0.6) : .clear, radius: 8, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            PLHaptics.selection()
            withAnimation(.snappy(duration: 0.2)) { selected = item }
        }
        .gesture(
            LongPressGesture(minimumDuration: 0.26, maximumDistance: 8)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("toolStripZ")))
                .onChanged { value in
                    guard case .second(true, let drag) = value else { return }
                    if draggingItem == nil {
                        let startIdx = allOrder.firstIndex(of: item) ?? 0
                        let cx = centerX(forIndex: startIdx)
                        draggingItem = item
                        dragStartCenterX = cx
                        dragCurrentCenterX = cx
                        selected = item
                        PLHaptics.impact(.medium)
                    }
                    guard draggingItem == item, let drag else { return }
                    let clampedX = min(max(tileWidth / 2, dragStartCenterX + drag.translation.width), stripWidth - tileWidth / 2)
                    dragCurrentCenterX = clampedX
                    let targetIdx = min(max(0, Int((clampedX / tileStep).rounded(.down))), allOrder.count - 1)
                    if let curIdx = allOrder.firstIndex(of: item), curIdx != targetIdx {
                        allOrder.move(fromOffsets: IndexSet(integer: curIdx), toOffset: targetIdx > curIdx ? targetIdx + 1 : targetIdx)
                        syncLiveTopBar()
                        PLHaptics.selection()
                    }
                }
                .onEnded { _ in
                    draggingItem = nil
                }
        )
        .position(x: posX, y: 29)
        .zIndex(isDragging ? 10 : 0)
        .animation(isDragging ? nil : .snappy(duration: 0.2), value: slotIndex)
        .animation(.snappy(duration: 0.16), value: isDragging)
    }

    // MARK: Per-Tool Visual Editors

    @ViewBuilder
    private func toolVisualDetail(_ item: TopBarItem) -> some View {
        switch item {
        case .grid:
            VStack(alignment: .leading, spacing: 10) {
                Text("分割线样式")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    ForEach(GridMode.allCases) { mode in
                        let sel = gridStyle == mode
                        Button {
                            PLHaptics.selection()
                            withAnimation(.snappy(duration: 0.18)) { gridStyle = mode }
                        } label: {
                            VStack(spacing: 7) {
                                ZStack {
                                    Rectangle().fill(Color(white: 0.26))
                                    CompositionGridOverlay(mode: mode)
                                }
                                .aspectRatio(aspectRatio, contentMode: .fit)
                                .overlay(
                                    Rectangle()
                                        .stroke(sel ? Color.yellow : Color.white.opacity(0.18), lineWidth: sel ? 1.5 : 0.8)
                                )
                                Text(mode.title)
                                    .font(.system(size: 11.5, weight: sel ? .bold : .medium))
                                    .foregroundStyle(sel ? .yellow : .white.opacity(0.75))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .padding(14)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

        case .watermark:
            VStack(alignment: .leading, spacing: 12) {
                // Real-aspect-ratio neutral gray photo preview (no rounded corners, no gradient)
                watermarkLivePreview
                    .frame(maxWidth: .infinity, alignment: .center)

                // Style & Position
                HStack(spacing: 8) {
                    ForEach(WatermarkStyle.allCases) { st in
                        let sel = watermarkStyle == st
                        Button {
                            PLHaptics.selection()
                            withAnimation(.snappy(duration: 0.2)) { watermarkStyle = st }
                        } label: {
                            Text(st.title)
                                .font(.system(size: 13, weight: sel ? .bold : .medium))
                                .foregroundStyle(sel ? .black : .white.opacity(0.85))
                                .frame(maxWidth: .infinity)
                                .frame(height: 34)
                                .background(sel ? Color.yellow : Color.white.opacity(0.09), in: Capsule())
                        }
                        .buttonStyle(.borderless)
                    }
                }

                // Position selector
                VStack(alignment: .leading, spacing: 6) {
                    Text("位置").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(WatermarkPosition.allCases) { pos in
                            let sel = watermarkPosition == pos
                            Button {
                                PLHaptics.selection()
                                withAnimation(.snappy(duration: 0.18)) { watermarkPosition = pos }
                            } label: {
                                Text(pos.title)
                                    .font(.system(size: 12, weight: sel ? .bold : .medium))
                                    .foregroundStyle(sel ? .black : .white.opacity(0.8))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 30)
                                    .background(sel ? Color.yellow : Color.white.opacity(0.08), in: Capsule())
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                // Font selector
                VStack(alignment: .leading, spacing: 6) {
                    Text("字体").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(WatermarkFont.allCases) { f in
                            let sel = watermarkFont == f
                            Button {
                                PLHaptics.selection()
                                withAnimation(.snappy(duration: 0.18)) { watermarkFont = f }
                            } label: {
                                Text(f.title)
                                    .font(watermarkSwiftUIFont(style: f, size: 12, bold: sel))
                                    .foregroundStyle(sel ? .black : .white.opacity(0.8))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 30)
                                    .background(sel ? Color.yellow : Color.white.opacity(0.08), in: Capsule())
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                // Font size continuous slider
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("字号大小").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((watermarkScale * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.yellow)
                    }
                    Slider(value: $watermarkScale, in: 0.7...1.5, step: 0.05)
                }

                // Content toggle pills
                HStack(spacing: 8) {
                    watermarkPill("机型", on: $watermarkShowDevice)
                    watermarkPill("EXIF 参数", on: $watermarkShowExif)
                    watermarkPill("拍摄时间", on: $watermarkShowDate)
                }
            }
            .padding(14)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

        case .level:
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("水平对齐敏感度")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text(String(format: "±%.1f°", levelTolerance))
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.yellow)
                }

                // Live visual tolerance preview
                ZStack {
                    HStack(spacing: 68) {
                        Capsule().fill(Color.white.opacity(0.4)).frame(width: 14, height: 1.5)
                        Capsule().fill(Color.white.opacity(0.4)).frame(width: 14, height: 1.5)
                    }
                    Capsule()
                        .fill(Color.yellow)
                        .frame(width: 64, height: 2)
                        .rotationEffect(.degrees(levelTolerance * 3.2))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 32)

                Slider(value: $levelTolerance, in: 0.3...3.5, step: 0.1)
                HStack {
                    Text("精密 0.3°").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text("宽松 3.5°").font(.caption2).foregroundStyle(.secondary)
                }

                Divider().opacity(0.25)
                HStack {
                    Text("偏心球灵敏度")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer()
                    Text(String(format: "%.1f×", levelBallSensitivity))
                        .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.yellow)
                }
                Slider(value: $levelBallSensitivity, in: 0.8...3.0, step: 0.1)

                HStack {
                    Text("偏心球触发倾角")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer()
                    Text(String(format: "≤ %.0f°", levelBallTriggerAngle))
                        .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.yellow)
                }
                Slider(value: $levelBallTriggerAngle, in: 8...35, step: 1)
                HStack {
                    Text("严格俯仰 8°").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text("易触发 35°").font(.caption2).foregroundStyle(.secondary)
                }

                Divider().opacity(0.25)
                Toggle("水平对齐震动反馈", isOn: $levelHaptics)
                    .font(.system(size: 14, weight: .medium))
                    .tint(.yellow)
            }
            .padding(14)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

        case .flash:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ForEach(FlashMode.allCases) { m in
                        let sel = flashMode == m
                        Button {
                            PLHaptics.selection()
                            withAnimation(.snappy(duration: 0.18)) { flashMode = m }
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: m.icon)
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(sel ? .black : .white)
                                Text(m.title)
                                    .font(.system(size: 12.5, weight: sel ? .bold : .medium))
                                    .foregroundStyle(sel ? .black : .white.opacity(0.8))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(sel ? Color.yellow : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Text("RAW 模式下开启闪光灯会自动切为单帧 RAW 并加强高光保护，支持后置 True Tone 与前置屏幕补光。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

        case .timer:
            HStack(spacing: 10) {
                ForEach([0, 3, 10], id: \.self) { sec in
                    let sel = timerSeconds == sec
                    Button {
                        PLHaptics.selection()
                        withAnimation(.snappy(duration: 0.18)) { timerSeconds = sec }
                    } label: {
                        Text(sec == 0 ? "关闭" : "\(sec) 秒")
                            .font(.system(size: 13.5, weight: sel ? .bold : .medium))
                            .foregroundStyle(sel ? .black : .white.opacity(0.85))
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .background(sel ? Color.yellow : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(14)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

        case .pipeline:
            VStack(alignment: .leading, spacing: 10) {
                Toggle("保留原始 DNG", isOn: $dev.saveDNG)
                    .font(.system(size: 14, weight: .medium))
                    .tint(.yellow)
                    .disabled(!pipeline.isRAW)
                Text(pipeline.isRAW
                     ? "开启后每次 RAW 拍摄将保留未压缩 DNG 以便二次冲洗；具体成像管线（RAW / ProRAW / 系统）请在设置页中切换。"
                     : "当前成像管线为「\(pipeline.title)」，如需拍摄与保留 DNG 请先在「设置 → 拍摄与画质」切换至 RAW / ProRAW。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

        case .aspect:
            let enabledList = PhotoAspect.decodeEnabled(enabledPhotoAspectsRaw)
            VStack(alignment: .leading, spacing: 12) {
                Text("快捷切换包含的比例")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    ForEach(PhotoAspect.allCases) { ratio in
                        let isEnabled = enabledList.contains(ratio)
                        let isCurrent = photoAspect == ratio
                        VStack(spacing: 6) {
                            Button {
                                PLHaptics.selection()
                                withAnimation(.snappy(duration: 0.18)) { photoAspect = ratio }
                            } label: {
                                Text(ratio.title)
                                    .font(.system(size: 13, weight: isCurrent ? .bold : .medium, design: .rounded))
                                    .foregroundStyle(isCurrent ? .black : .white.opacity(0.9))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 34)
                                    .background(isCurrent ? Color.yellow : Color.white.opacity(0.09), in: Capsule())
                            }
                            .buttonStyle(.borderless)

                            Button {
                                PLHaptics.selection()
                                var next = enabledList
                                if isEnabled {
                                    guard next.count > 1 else { return }
                                    next.removeAll { $0 == ratio }
                                } else {
                                    next.append(ratio)
                                    next = PhotoAspect.allCases.filter { next.contains($0) }
                                }
                                enabledPhotoAspectsRaw = PhotoAspect.encodeEnabled(next)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: isEnabled ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 11))
                                    Text(isEnabled ? "显示" : "隐藏")
                                        .font(.system(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(isEnabled ? .yellow : .white.opacity(0.45))
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                Text("点击顶部画幅按钮将按已勾选的比例循环切换；至少保留 1 个比例。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

        case .hdr:
            VStack(alignment: .leading, spacing: 12) {
                Toggle("HDR 双增益图输出", isOn: $dev.hdr)
                    .font(.system(size: 14, weight: .medium))
                    .tint(.yellow)
                Toggle("高光过曝预览（斑马纹）", isOn: $highlightPreviewEnabled)
                    .font(.system(size: 14, weight: .medium))
                    .tint(.yellow)
                if dev.hdr && pipeline.isRAW {
                    Divider().opacity(0.25)
                    HDRControl(settings: $dev)
                }
                Text(dev.hdr
                     ? "输出 8-bit Display P3 HEIF + ISO / Apple 双增益图，兼容相册、微信与小红书。"
                     : "输出 8-bit Display P3 SDR HEIF，不附加增益图。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func watermarkSwiftUIFont(style: WatermarkFont, size: CGFloat, bold: Bool) -> Font {
        let weight: Font.Weight = bold ? .bold : .medium
        switch style {
        case .sans: return .system(size: size, weight: weight)
        case .mono: return .system(size: size, weight: weight, design: .monospaced)
        case .serif: return .system(size: size, weight: weight, design: .serif)
        }
    }

    private var watermarkLivePreview: some View {
        let isFrame = watermarkStyle == .frame
        // Constrain both width and height so portrait 16:9 / 21:9 previews never overflow the 460pt sheet.
        let safeAspect = max(0.25, aspectRatio)
        let previewW: CGFloat = min(300, max(110, 190 * safeAspect)).rounded()
        let previewPhotoH: CGFloat = (previewW / safeAspect).rounded()
        let shortSide = min(previewW, previewPhotoH)
        let sc = CGFloat(watermarkScale)
        let barH: CGFloat = (shortSide * (isFrame ? 0.085 : 0.060) * max(0.88, sc)).rounded()
        let padX: CGFloat = (shortSide * 0.036).rounded()
        let fontSize: CGFloat = max(4.5, shortSide * (isFrame ? 0.017 : 0.0155) * sc)

        let rightParts: [String] = [
            watermarkShowExif ? "26mm  f/1.6  1/60s  ISO 400" : nil,
            watermarkShowDate ? "26.12.14 01:28" : nil,
        ].compactMap { $0 }
        let rightText = rightParts.joined(separator: "  ·  ")

        return VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                Rectangle()
                    .fill(Color(white: 0.42))
                    .frame(width: previewW, height: previewPhotoH)
                if !isFrame {
                    watermarkPreviewBar(width: previewW, height: barH, padX: padX, fontSize: fontSize, isFrame: false, rightText: rightText)
                }
            }
            if isFrame {
                watermarkPreviewBar(width: previewW, height: barH, padX: padX, fontSize: fontSize, isFrame: true, rightText: rightText)
            }
        }
        .overlay(Rectangle().stroke(.white.opacity(0.22), lineWidth: 0.6))
    }

    private func watermarkPreviewBar(width: CGFloat, height: CGFloat, padX: CGFloat, fontSize: CGFloat, isFrame: Bool, rightText: String) -> some View {
        let primaryColor: Color = isFrame ? Color(white: 0.1) : .white.opacity(0.95)
        let secondaryColor: Color = isFrame ? Color(white: 0.42) : .white.opacity(0.75)

        return Group {
            if watermarkPosition == .split {
                HStack(spacing: 4) {
                    HStack(spacing: 2) {
                        Text("PixelLab")
                            .font(watermarkSwiftUIFont(style: watermarkFont, size: fontSize * 1.08, bold: true))
                            .foregroundStyle(primaryColor)
                        if watermarkShowDevice {
                            Text(" · \(CameraModel.displayName)")
                                .font(watermarkSwiftUIFont(style: watermarkFont, size: fontSize * 0.92, bold: false))
                                .foregroundStyle(secondaryColor)
                        }
                    }
                    Spacer(minLength: 4)
                    if !rightText.isEmpty {
                        Text(rightText)
                            .font(watermarkSwiftUIFont(style: watermarkFont, size: fontSize * 0.92, bold: false))
                            .foregroundStyle(isFrame ? Color(white: 0.25) : .white.opacity(0.88))
                    }
                }
            } else {
                let brand = watermarkShowDevice ? "PixelLab · \(CameraModel.displayName)" : "PixelLab"
                let combined = rightText.isEmpty ? brand : "\(brand)  |  \(rightText)"
                let align: Alignment = watermarkPosition == .leading ? .leading : (watermarkPosition == .trailing ? .trailing : .center)
                Text(combined)
                    .font(watermarkSwiftUIFont(style: watermarkFont, size: fontSize * 0.95, bold: true))
                    .foregroundStyle(primaryColor)
                    .frame(maxWidth: .infinity, alignment: align)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.55)
        .padding(.horizontal, padX)
        .frame(width: width, height: height, alignment: isFrame ? .center : .bottom)
        .padding(.bottom, isFrame ? 0 : padX * 0.25)
        .background {
            if isFrame {
                Color.white
            } else {
                LinearGradient(colors: [.clear, .black.opacity(0.52)], startPoint: .top, endPoint: .bottom)
            }
        }
    }

    private func watermarkPill(_ title: String, on: Binding<Bool>) -> some View {
        Button {
            PLHaptics.selection()
            withAnimation(.snappy(duration: 0.18)) { on.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: on.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 12))
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(on.wrappedValue ? .yellow : .white.opacity(0.65))
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(on.wrappedValue ? Color.yellow.opacity(0.14) : Color.white.opacity(0.06), in: Capsule())
            .overlay(Capsule().stroke(on.wrappedValue ? Color.yellow.opacity(0.45) : Color.white.opacity(0.1), lineWidth: 0.8))
            .contentShape(Capsule())
        }
        .buttonStyle(.borderless)
    }
}
