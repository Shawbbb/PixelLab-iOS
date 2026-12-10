import AVFoundation
import SwiftUI

@main
struct PixelLabApp: App {
    var body: some Scene {
        WindowGroup { CameraScreen().preferredColorScheme(.dark).statusBarHidden() }
    }
}

/// Parameters on the dial. Capture-time ones talk to the camera; develop-time ones are applied
/// to RAW after capture (and are hidden when the system ISP produces the image).
enum Param: String, CaseIterable, Identifiable {
    case ev, iso, shutter, wb, focus                // capture
    case exposure, saturation, contrast, nr, sharp, grain   // develop
    var id: String { rawValue }
    var short: String {
        switch self {
        case .ev: "EV"; case .iso: "ISO"; case .shutter: "S"; case .wb: "WB"; case .focus: "MF"
        case .exposure: "曝光"; case .saturation: "饱和"; case .contrast: "对比"; case .nr: "降噪"; case .sharp: "锐化"; case .grain: "颗粒"
        }
    }
    var isDevelop: Bool { [.exposure, .saturation, .contrast, .nr, .sharp, .grain].contains(self) }
    static let capture: [Param] = [.ev, .iso, .shutter, .wb, .focus]
    static let develop: [Param] = [.exposure, .saturation, .contrast, .nr, .sharp, .grain]
}

struct CameraScreen: View {
    @StateObject private var cam = CameraEngine()
    @State private var preview = LivePreview()
    @State private var dev = DevelopSettings()
    @State private var param: Param? = nil
    @State private var sheet = false
    @State private var focusPoint: CGPoint?
    @State private var blink = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar.padding(.horizontal, 16).frame(height: 46)
                Spacer(minLength: 0)
                viewfinder
                Spacer(minLength: 0)
                bottom
            }
        }
        .sheet(isPresented: $sheet) { SettingsSheet(cam: cam, dev: $dev).presentationDetents([.medium, .large]) }
        .task {
            cam.onDeviceChange = { [preview] d in preview.updateConnection(device: d) }
            preview.attach(to: cam.session)
            preview.onClip = { v in Task { @MainActor in cam.liveClip = v } }
            // Warm every GR cube and its Core Image kernel off the main thread.
            Task.detached(priority: .utility) { [preview] in preview.warm(GRLooks.shared.entries.map { .gr($0.id) }) }
            await cam.start()
            if cam.demo { loadDemo() }
            preview.look = dev.look
            cam.develop = dev
        }
        .onChange(of: dev) { _, v in cam.develop = v }
        .onChange(of: dev.look) { _, l in preview.look = l }
        .onChange(of: cam.toast) { _, v in
            guard v != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { if cam.toast == v { cam.toast = nil } }
        }
        .onChange(of: cam.pipeline) { _, p in if !p.developsInApp, param?.isDevelop == true { param = nil } }
        .animation(.snappy(duration: 0.22), value: param)
        .animation(.snappy(duration: 0.3), value: cam.frontFrame)
        .animation(.snappy(duration: 0.3), value: cam.lens)
    }

    private func loadDemo() {
        if let u = Bundle.main.url(forResource: "demo", withExtension: "jpg"), let i = CIImage(contentsOf: u) { preview.feedDemo(i) }
        let env = ProcessInfo.processInfo.environment
        if env["PL_DEMO_FRONT"] != nil { cam.select(cam.frontLens) }
        if env["PL_DEMO_LANDSCAPE"] != nil { cam.toggleFrontFrame() }
        if let p = env["PL_DEMO_PARAM"], let pp = Param(rawValue: p) { param = pp }
        if env["PL_DEMO_SYSTEM"] != nil { cam.pipeline = .system; dev.hdr = false }
        if let l = env["PL_DEMO_LOOK"] { dev.look = .gr(l) }
        if env["PL_DEMO_BENCH"] != nil {
            if param == nil { param = .iso }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { DialBench.shared.run() }
        }
    }

    // MARK: Top: pipeline · HDR · look, then settings

    private var topBar: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(Pipeline.allCases) { p in
                    Button { cam.pipeline = p } label: {
                        Label { Text(p.title); Text(p.detail) } icon: { if cam.pipeline == p { Image(systemName: "checkmark") } }
                    }.disabled(!cam.available.contains(p))
                }
            } label: { chip(cam.pipeline.title, on: cam.pipeline.isRAW, tint: .orange) }

            Button { dev.hdr.toggle() } label: { chip("HDR", on: dev.hdr, tint: .yellow, strike: !dev.hdr) }

            Menu {
                Button { dev.look = .natural } label: { Label("自然", systemImage: dev.look == .natural ? "checkmark" : "") }
                Section("理光 GR · GR Color Engine by callmeSeva") {
                    ForEach(GRLooks.shared.entries, id: \.id) { e in
                        Button { dev.look = .gr(e.id) } label: { Label(GRLooks.shared.label(e.id), systemImage: dev.look == .gr(e.id) ? "checkmark" : "") }
                    }
                }
            } label: { chip(dev.look.label, on: dev.look != .natural, tint: .orange) }

            Spacer()
            if cam.liveClip > 0.002 && cam.pipeline == .raw {
                Image(systemName: "sun.max.fill").font(.system(size: 13)).foregroundStyle(.orange)
            }
            Button { sheet = true } label: {
                Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).frame(width: 34, height: 34)
            }
            .foregroundStyle(.white)
            .rotationEffect(.degrees(cam.uiRotation))
        }
    }

    /// Flat text chip: filled when on, outlined when off. No glass.
    private func chip(_ t: String, on: Bool, tint: Color, strike: Bool = false) -> some View {
        Text(t)
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .strikethrough(strike, color: .white.opacity(0.6))
            .foregroundStyle(on ? .black : .white.opacity(0.85))
            .padding(.horizontal, 9).frame(height: 24)
            .background { if on { Capsule().fill(tint) } else { Capsule().stroke(.white.opacity(0.4), lineWidth: 1) } }
            .rotationEffect(.degrees(cam.uiRotation))
    }

    // MARK: Viewfinder with zoom control inside

    private var viewfinder: some View {
        PreviewSurface(preview: preview) { p, size in
            focusPoint = p
            cam.focus(at: devicePoint(p, in: size))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if focusPoint == p { focusPoint = nil } }
        }
        .aspectRatio(cam.viewfinderAspect, contentMode: .fit)
        .overlay { if blink { Color.black } }
        .overlay(alignment: .topLeading) {
            if let p = focusPoint {
                Rectangle().stroke(.yellow, lineWidth: 1).frame(width: 64, height: 64).position(p).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if let t = cam.toast {
                Text(t).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(.top, 10).transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) { zoomControl.padding(.bottom, 14) }
        .frame(maxWidth: .infinity)
    }

    /// Back: 1× / 2×. Front: the square sensor's portrait / landscape crop, in the same spot.
    private var zoomControl: some View {
        HStack(spacing: 4) {
            if cam.lens.isFront {
                zoomDot(selected: cam.frontFrame == .portrait) { if cam.frontFrame != .portrait { cam.toggleFrontFrame() } } label: {
                    Image(systemName: "rectangle.portrait").font(.system(size: 12, weight: .semibold))
                }
                zoomDot(selected: cam.frontFrame == .landscape) { if cam.frontFrame != .landscape { cam.toggleFrontFrame() } } label: {
                    Image(systemName: "rectangle").font(.system(size: 12, weight: .semibold))
                }
            } else {
                ForEach(Lens.back) { l in
                    zoomDot(selected: cam.lens == l) { cam.select(l) } label: {
                        Text(cam.lens == l ? l.label : l.label.replacingOccurrences(of: "×", with: ""))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                    }
                }
            }
        }
        .padding(4)
        .background(.black.opacity(0.35), in: Capsule())
    }

    private func zoomDot<L: View>(selected: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> L) -> some View {
        Button(action: action) {
            label()
                .foregroundStyle(selected ? .yellow : .white)
                .frame(width: selected ? 38 : 32, height: selected ? 38 : 32)
                .background(Circle().fill(.black.opacity(selected ? 0.55 : 0.3)))
                .rotationEffect(.degrees(cam.uiRotation))
        }
    }

    // MARK: Bottom: dial, parameter row, shutter

    private var bottom: some View {
        VStack(spacing: 10) {
            dialArea.frame(height: 76)
            paramRow
            shutterRow.padding(.top, 4)
        }
        .padding(.bottom, 8)
    }

    @ViewBuilder private var dialArea: some View {
        if let p = param {
            VStack(spacing: 0) {
                HStack {
                    Text(paramTitle(p)).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
                    Text(paramValue(p)).font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isManual(p) ? .yellow : .white)
                    Spacer()
                    Button(isManual(p) ? "自动" : "自动") { setAuto(p) }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isManual(p) ? .yellow : .white.opacity(0.3))
                        .disabled(!isManual(p))
                }
                .padding(.horizontal, 22)
                DialRuler(spec: spec(p), tick: tick(p), active: isManual(p)) { setTick(p, $0) }
                    .id(p)
            }
            .transition(.opacity)
        } else {
            Color.clear
        }
    }

    /// Fixed-width cells so every label sits on the same grid.
    private var paramRow: some View {
        let items: [Param?] = Param.capture + (cam.pipeline.developsInApp ? [nil] + Param.develop : [])
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, p in
                    if let p { paramCell(p) } else { Rectangle().fill(.white.opacity(0.2)).frame(width: 1, height: 22).padding(.horizontal, 6) }
                }
            }
            .padding(.horizontal, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func paramCell(_ p: Param) -> some View {
        let sel = param == p, manual = isManual(p)
        return Button { param = sel ? nil : p } label: {
            VStack(spacing: 3) {
                Text(p.short).font(.system(size: 11, weight: .semibold))
                Text(paramValue(p)).font(.system(size: 10, weight: .regular, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.7)
            }
            .foregroundStyle(sel || manual ? .yellow : .white)
            .opacity(sel || manual ? 1 : 0.8)
            .frame(width: 52, height: 36)
            .background { if sel { RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.1)) } }
            .rotationEffect(.degrees(cam.uiRotation))
        }
    }

    private var shutterRow: some View {
        HStack {
            Group {
                if let t = cam.lastThumb { Image(uiImage: t).resizable().scaledToFill() }
                else { Color.white.opacity(0.08) }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .rotationEffect(.degrees(cam.uiRotation))
            .frame(width: 60)

            Spacer()
            Button {
                withAnimation(.easeOut(duration: 0.06)) { blink = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { withAnimation { blink = false } }
                cam.capture()
            } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 3).frame(width: 74, height: 74)
                    Circle().fill(.white).frame(width: 62, height: 62)
                    if cam.busy { ProgressView().tint(.black) }
                }
            }
            .disabled(cam.busy)
            Spacer()

            Button { cam.flipCamera() } label: {
                Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 18, weight: .semibold))
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(.white.opacity(0.12)))
                    .rotationEffect(.degrees(cam.uiRotation))
            }
            .foregroundStyle(.white)
            .frame(width: 60)
        }
        .padding(.horizontal, 22)
    }

    // MARK: Parameters on a common tick grid

    private func spec(_ p: Param) -> DialSpec {
        switch p {
        case .ev, .exposure:
            let r = p == .ev ? cam.evRange : -3...3
            let n = Int(((r.upperBound - r.lowerBound) * 10).rounded())
            let lo = r.lowerBound
            return DialSpec(steps: n, major: 10, center: Int((-lo * 10).rounded())) { String(format: "%+.0f", lo + Float($0) / 10) }
        case .iso:
            let t = isoTable
            // label full stops only (every 3rd entry, anchored on 100)
            let anchor = Stops.nearest(t, 100) % 6
            return DialSpec(steps: max(0, t.count - 1), major: 6, majorOffset: anchor) { "\(Int(t[$0]))" }
        case .shutter:
            let t = shutterTable
            let anchor = Stops.nearest(t, 1.0 / 125) % 6
            return DialSpec(steps: max(0, t.count - 1), major: 6, majorOffset: anchor) { shutterText(t[$0]) }
        case .wb:
            return DialSpec(steps: 75, major: 10, majorOffset: 5) { "\((($0 + 25) * 100))" }   // 100 K per tick, labels at 3000, 4000…
        case .focus:
            return DialSpec(steps: 50, major: 10) { $0 == 0 ? "近" : ($0 == 50 ? "∞" : "") }
        case .saturation:
            return DialSpec(steps: 40, major: 10, center: Int((RAWColor.saturation * 20).rounded())) { "\($0 * 5)" }
        case .contrast:
            return DialSpec(steps: 40, major: 10, center: 20) { String(format: "%+d", ($0 - 20) * 5) }
        case .nr, .sharp, .grain:
            return DialSpec(steps: 20, major: 10) { "\($0 * 5)" }
        }
    }

    private var isoTable: [Double] { Stops.within(Stops.iso, Double(cam.isoRange.lowerBound), Double(cam.isoRange.upperBound)) }
    private var shutterTable: [Double] { Stops.within(Stops.shutter, cam.shutterRange.lowerBound, cam.shutterRange.upperBound) }

    private func tick(_ p: Param) -> Int {
        switch p {
        case .ev: Int(((cam.ev - cam.evRange.lowerBound) * 10).rounded())
        case .exposure: Int(((dev.exposure + 3) * 10).rounded())
        case .iso: Stops.nearest(isoTable, Double(cam.iso ?? max(1, cam.liveISO)))
        case .shutter: Stops.nearest(shutterTable, cam.shutter ?? max(1e-5, cam.liveShutter))
        case .wb: Int(((cam.kelvin ?? cam.liveKelvin) / 100).rounded()) - 25
        case .focus: Int(((cam.focus ?? cam.liveFocus) * 50).rounded())
        case .saturation: Int((dev.saturation * 20).rounded())
        case .contrast: Int((dev.contrast * 20).rounded()) + 20
        case .nr: Int((dev.luminanceNR * 20).rounded())
        case .sharp: Int((dev.sharpness * 20).rounded())
        case .grain: Int((dev.grain * 20).rounded())
        }
    }

    private func setTick(_ p: Param, _ t: Int) {
        switch p {
        case .ev: cam.ev = cam.evRange.lowerBound + Float(t) / 10
        case .exposure: dev.exposure = Float(t) / 10 - 3
        case .iso: if isoTable.indices.contains(t) { cam.iso = Float(isoTable[t]).clamped(to: cam.isoRange) }
        case .shutter: if shutterTable.indices.contains(t) { cam.shutter = shutterTable[t].clamped(to: cam.shutterRange) }
        case .wb: cam.kelvin = Float((t + 25) * 100)
        case .focus: cam.focus = Float(t) / 50
        case .saturation: dev.saturation = Float(t) / 20
        case .contrast: dev.contrast = Float(t - 20) / 20
        case .nr: dev.luminanceNR = Float(t) / 20
        case .sharp: dev.sharpness = Float(t) / 20
        case .grain: dev.grain = Float(t) / 20
        }
    }

    private func isManual(_ p: Param) -> Bool {
        switch p {
        case .ev: abs(cam.ev) > 0.001
        case .iso: cam.iso != nil
        case .shutter: cam.shutter != nil
        case .wb: cam.kelvin != nil
        case .focus: cam.focus != nil
        case .exposure: abs(dev.exposure) > 0.001
        case .saturation: abs(dev.saturation - RAWColor.saturation) > 0.026
        case .contrast: abs(dev.contrast) > 0.001
        case .nr: abs(dev.luminanceNR - 0.1) > 0.001
        case .sharp: dev.sharpness != 0
        case .grain: dev.grain != 0
        }
    }

    private func setAuto(_ p: Param) {
        switch p {
        case .ev: cam.ev = 0
        case .iso: cam.iso = nil
        case .shutter: cam.shutter = nil
        case .wb: cam.kelvin = nil
        case .focus: cam.focus = nil
        case .exposure: dev.exposure = 0
        case .saturation: dev.saturation = RAWColor.saturation
        case .contrast: dev.contrast = 0
        case .nr: dev.luminanceNR = 0.1
        case .sharp: dev.sharpness = 0
        case .grain: dev.grain = 0
        }
    }

    private func paramTitle(_ p: Param) -> String {
        switch p {
        case .ev: "曝光补偿"; case .iso: "感光度"; case .shutter: "快门"; case .wb: "色温"; case .focus: "手动对焦"
        case .exposure: "RAW 曝光"; case .saturation: "RAW 饱和度"; case .contrast: "RAW 对比度"; case .nr: "RAW 降噪"; case .sharp: "RAW 锐化"; case .grain: "颗粒"
        }
    }

    private func paramValue(_ p: Param) -> String {
        switch p {
        case .ev: String(format: "%+.1f", cam.ev)
        case .iso: "\(Int((cam.iso ?? cam.liveISO).rounded()))"
        case .shutter: shutterText(cam.shutter ?? cam.liveShutter)
        case .wb: "\(Int(((cam.kelvin ?? cam.liveKelvin) / 100).rounded()) * 100)K"
        case .focus: cam.focus.map { String(format: "%.2f", $0) } ?? "AF"
        case .exposure: String(format: "%+.1f", dev.exposure)
        case .saturation: "\(Int((dev.saturation * 100).rounded()))"
        case .contrast: String(format: "%+.0f", dev.contrast * 100)
        case .nr: "\(Int((dev.luminanceNR * 100).rounded()))"
        case .sharp: "\(Int((dev.sharpness * 100).rounded()))"
        case .grain: "\(Int((dev.grain * 100).rounded()))"
        }
    }

    private func devicePoint(_ p: CGPoint, in size: CGSize) -> CGPoint {
        var x = p.x / size.width, y = p.y / size.height
        let a = cam.device?.uprightAngle(for: .portrait) ?? 90
        if cam.lens.isFront { x = 1 - x }
        switch Int(a) {
        case 90: (x, y) = (y, 1 - x)
        case 180: (x, y) = (1 - x, 1 - y)
        case 270: (x, y) = (1 - y, x)
        default: break
        }
        return CGPoint(x: x, y: y)
    }
}

/// Standard camera 1/3-stop series. The dial walks these values one tick at a time.
enum Stops {
    static let iso: [Double] = [25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250,
                                1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800]
    /// seconds, fast → slow
    static let shutter: [Double] = [1.0/16000, 1.0/12800, 1.0/10000, 1.0/8000, 1.0/6400, 1.0/5000, 1.0/4000, 1.0/3200, 1.0/2500,
        1.0/2000, 1.0/1600, 1.0/1250, 1.0/1000, 1.0/800, 1.0/640, 1.0/500, 1.0/400, 1.0/320, 1.0/250, 1.0/200, 1.0/160,
        1.0/125, 1.0/100, 1.0/80, 1.0/60, 1.0/50, 1.0/40, 1.0/30, 1.0/25, 1.0/20, 1.0/15, 1.0/13, 1.0/10, 1.0/8, 1.0/6,
        1.0/5, 1.0/4, 0.3, 0.4, 0.5, 0.6, 0.8, 1.0]
    static func within(_ t: [Double], _ lo: Double, _ hi: Double) -> [Double] { t.filter { $0 >= lo * 0.97 && $0 <= hi * 1.03 } }
    static func nearest(_ t: [Double], _ v: Double) -> Int {
        guard !t.isEmpty else { return 0 }
        return t.indices.min { abs(log2(t[$0] / v)) < abs(log2(t[$1] / v)) }!
    }
}

extension Comparable {
    func clamped(to r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) }
}

func shutterText(_ s: Double) -> String {
    guard s > 0 else { return "--" }
    return s >= 0.5 ? String(format: "%.1f\"", s) : "1/\(Int((1 / s).rounded()))"
}

// MARK: - Settings sheet: everything that is not touched per shot

struct SettingsSheet: View {
    @ObservedObject var cam: CameraEngine
    @Binding var dev: DevelopSettings

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(Pipeline.allCases) { p in
                        Button { cam.pipeline = p } label: {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(p.title).foregroundStyle(.primary)
                                    Text(p.detail).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if cam.pipeline == p { Image(systemName: "checkmark").foregroundStyle(.yellow) }
                            }
                        }
                        .disabled(!cam.available.contains(p))
                    }
                } header: { Text("成像管线") } footer: {
                    Text("当前镜头：" + cam.available.map(\.title).sorted().joined(separator: " / "))
                }

                Section {
                    Toggle("HDR", isOn: $dev.hdr)
                    if dev.hdr {
                        VStack(alignment: .leading) {
                            HStack { Text("高光余量"); Spacer(); Text(String(format: "%.1f", dev.hdrAmount)).foregroundStyle(.secondary) }
                            Slider(value: $dev.hdrAmount, in: 0.3...2, step: 0.1)
                        }
                    }
                } header: { Text("输出") } footer: {
                    Text(dev.hdr ? "一个 HEIF：SDR 底图 + HDR 增益图。iPhone、Mac 显示 HDR，其他设备显示 SDR。"
                                 : "一个 10-bit SDR HEIF。RAW 的高光会柔和压缩，不会直接截断。")
                }

                if cam.pipeline == .raw {
                    Section {
                        Picker("高光堆栈", selection: $cam.stack) { ForEach(StackMode.allCases) { Text($0.title).tag($0) } }
                    } footer: {
                        Text(cam.maxBracket >= 2 ? "包围曝光后在 RAW 线性空间合成，恢复过曝高光。「自动」只在取景框检测到溢出时加拍。" : "当前镜头不支持包围曝光。")
                    }
                }

                if cam.pipeline.isRAW {
                    Section("RAW 冲洗") {
                        Toggle("镜头畸变校正", isOn: $dev.lensCorrection)
                        VStack(alignment: .leading) {
                            HStack { Text("色彩降噪"); Spacer(); Text("\(Int(dev.colorNR * 100))").foregroundStyle(.secondary) }
                            Slider(value: $dev.colorNR, in: 0...1, step: 0.05)
                        }
                        Button("恢复默认冲洗参数") {
                            let k = DevelopSettings()
                            dev.exposure = k.exposure; dev.saturation = k.saturation; dev.contrast = k.contrast
                            dev.sharpness = k.sharpness; dev.luminanceNR = k.luminanceNR; dev.colorNR = k.colorNR
                        }
                    }
                }

                Section("前置") {
                    Picker("画幅", selection: Binding(get: { cam.frontFrame }, set: { if $0 != cam.frontFrame { cam.toggleFrontFrame() } })) {
                        Text("竖向 3:4").tag(FrontFrame.portrait)
                        Text("横向 4:3").tag(FrontFrame.landscape)
                    }
                    Toggle("镜像", isOn: $cam.mirrorFront)
                }

                Section("保存") {
                    Toggle("同时保存 DNG", isOn: $dev.saveDNG).disabled(!cam.pipeline.isRAW)
                    Toggle("同时保存系统处理版", isOn: $dev.keepApplePhoto).disabled(!cam.pipeline.isRAW)
                    Toggle("存入相册", isOn: $dev.saveToPhotos)
                }

                Section {
                    Text("GR 风格基于 GR Color Engine by callmeSeva（callmeseva.cc/recipelab），PolyForm Noncommercial 1.0.0").font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("PixelLab")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
