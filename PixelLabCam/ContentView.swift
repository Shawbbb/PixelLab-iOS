import AVFoundation
import LockedCameraCapture
import SwiftUI

#if !APP_EXTENSION
@main
struct PixelLabApp: App {
    var body: some Scene {
        WindowGroup { CameraScreen().preferredColorScheme(.dark).statusBarHidden() }
    }
}
#endif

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
    var lockedContentURL: URL? = nil
    var onOpenFullApp: (() -> Void)? = nil
    @StateObject private var cam = CameraEngine()
    @State private var preview = LivePreview()
    @State private var dev = DevelopSettings()
    @AppStorage("heifQuality") private var savedQuality = HEIFQuality.balanced
    @AppStorage("hdrEnabled") private var savedHDR = true
    @AppStorage("saveDNG") private var savedDNG = true
    @AppStorage("keepApplePhoto") private var savedKeepApple = false
    @AppStorage("saveToPhotos") private var savedToPhotos = true
    @AppStorage("stackMode") private var savedStack = StackMode.auto
    @AppStorage("mirrorFront") private var savedMirrorFront = true
    @AppStorage("scopeWaveform") private var showWaveform = false
    @AppStorage("hapticsEnabled") private var hapticsEnabled = true
    @AppStorage("cameraControlSliders") private var cameraControlSliders = true
    @State private var param: Param? = nil
    @State private var bins: [Float] = []
    @State private var wave: [Float] = []
    @State private var editing = false
    @State private var styles = false
    @State private var gallery = false
    @Environment(\.scenePhase) private var phase
    @State private var sheet = false

    @State private var focusPoint: CGPoint?
    @State private var focusHideTask: Task<Void, Never>?
    @State private var dragAxis: ViewfinderDragAxis?
    @State private var dragStartEV: Float = 0
    @State private var dragStartKelvin: Float = 5000
    @State private var evFromDial = false
    @State private var wbFromDial = false
    @State private var wbLocked = false
    @State private var flipTurns = 0
    @State private var cellDragParam: Param?
    @State private var cellDragStartTick = 0
    @State private var dialBridge = DialBridge()
    @State private var gestureHUD: String?
    @State private var hudHideTask: Task<Void, Never>?
    @State private var pinchApplied = false
    @State private var zoomSwiped = false
    @State private var blink = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar.padding(.horizontal, 16).frame(height: 46)
                    .opacity(cam.controlsFullscreen ? 0 : 1)
                Spacer(minLength: 0)
                viewfinder
                Spacer(minLength: 0)
                bottom
                    .opacity(cam.controlsFullscreen ? 0 : 1)
            }
            .animation(.easeInOut(duration: 0.2), value: cam.controlsFullscreen)
        }
        .disabled(cam.busy)
        .sheet(isPresented: $gallery) { PhotoLibrary() }
        .sheet(isPresented: $styles) {
            LookPicker(preview: preview, selection: $dev.look).presentationDetents([.medium, .large])
        }
        .onChange(of: phase, initial: true) { _, v in
            #if !APP_EXTENSION
            UIApplication.shared.isIdleTimerDisabled = v == .active && !gallery
            if v == .active { Task { await importLockedCaptures() } }
            #endif
        }
        .onChange(of: gallery) { _, open in
            #if !APP_EXTENSION
            UIApplication.shared.isIdleTimerDisabled = !open && phase == .active
            #endif
        }
        .sheet(isPresented: $sheet) { SettingsSheet(cam: cam, dev: $dev).presentationDetents([.medium, .large]) }
        .task {
            guard !cam.started else { return }
            if let lockedContentURL {
                Developer.outputDirectory = lockedContentURL
                if let ctx = try? await OpenPixelLabIntent.appContext {
                    savedHDR = ctx.hdr
                    savedDNG = ctx.saveDNG
                    savedKeepApple = ctx.keepApplePhoto
                    savedToPhotos = ctx.saveToPhotos
                    if let q = HEIFQuality(rawValue: ctx.heifQuality) { savedQuality = q }
                    if let st = StackMode(rawValue: ctx.stackMode) { savedStack = st }
                    savedMirrorFront = ctx.mirrorFront
                    hapticsEnabled = ctx.hapticsEnabled
                    cameraControlSliders = ctx.cameraControlSliders
                }
            }
            dev.heifQuality = savedQuality
            dev.hdr = savedHDR
            dev.saveDNG = savedDNG
            dev.keepApplePhoto = savedKeepApple
            dev.saveToPhotos = savedToPhotos
            cam.stack = savedStack
            cam.mirrorFront = savedMirrorFront
            cam.cameraControlSliders = cameraControlSliders
            cam.onDeviceChange = { [preview] d in preview.updateConnection(device: d) }
            cam.onLookChange = { look in dev.look = look }
            if !cam.session.outputs.contains(preview.output) { preview.attach(to: cam.session) }
            preview.onScope = { v, histogram, waveform in
                Task { @MainActor in
                    if abs(cam.liveClip - v) > 0.0005 { cam.liveClip = v }
                    if !histogram.isEmpty {
                        bins = histogram
                        wave = waveform
                    }
                }
            }
            // Warm every GR cube and its Core Image kernel off the main thread.
            Task.detached(priority: .utility) { [preview] in preview.warm(GRLooks.shared.entries.map { .gr($0.id) }) }
            #if !APP_EXTENSION
            await importLockedCaptures()
            pushAppContext()
            // Load the latest saved photo thumbnail for the gallery button on launch.
            Task.detached(priority: .utility) {
                let thumb = Shot.list().first?.image(160)
                await MainActor.run { if cam.lastThumb == nil { cam.lastThumb = thumb } }
            }
            #endif
            await cam.start()
            if cam.demo { loadDemo() }
            #if DEBUG
            if ProcessInfo.processInfo.environment["PL_TEST_LOCAL"] == "1" { dev.saveToPhotos = false }
            #endif
            updatePreview()
            cam.develop = dev
        }
        .onChange(of: dev.outputQuality) { _, value in savedQuality = value; pushAppContext() }
        .onChange(of: dev.hdr) { _, value in savedHDR = value; pushAppContext() }
        .onChange(of: dev.saveDNG) { _, value in savedDNG = value; pushAppContext() }
        .onChange(of: dev.keepApplePhoto) { _, value in savedKeepApple = value; pushAppContext() }
        .onChange(of: dev.saveToPhotos) { _, value in savedToPhotos = value; pushAppContext() }
        .onChange(of: cam.stack) { _, value in savedStack = value; pushAppContext() }
        .onChange(of: cam.mirrorFront) { _, value in savedMirrorFront = value; pushAppContext() }
        .onChange(of: hapticsEnabled) { _, value in cam.applyHaptics(value); pushAppContext() }
        .onChange(of: cameraControlSliders) { _, value in cam.cameraControlSliders = value; pushAppContext() }
        .onChange(of: dev) { _, v in cam.develop = v; cam.syncLookControl(v.look); updatePreview() }
        .onChange(of: cam.lens) { _, _ in updatePreview() }
        .onChange(of: param) { _, p in preview.setScopeVisible(p == nil) }
        .onChange(of: cam.toast) { _, v in
            guard v != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { if cam.toast == v { cam.toast = nil } }
        }
        .onChange(of: cam.pipeline) { _, p in
            updatePreview()
            if !p.isRAW {
                editing = false
                if param?.isDevelop == true { param = nil }
            }
        }
        .animation(.snappy(duration: 0.22), value: param)
        .animation(.snappy(duration: 0.3), value: cam.frontFrame)
        .animation(.snappy(duration: 0.3), value: cam.lens)
        .animation(.snappy(duration: 0.25), value: cam.uiRotation)
    }

    private func updatePreview() {
        preview.update(dev, pipeline: cam.pipeline, lens: cam.lens)
    }

    private func pushAppContext() {
        #if !APP_EXTENSION
        let ctx = OpenPixelLabIntent.AppContext(
            hdr: dev.hdr,
            saveDNG: dev.saveDNG,
            keepApplePhoto: dev.keepApplePhoto,
            saveToPhotos: dev.saveToPhotos,
            heifQuality: dev.outputQuality.rawValue,
            stackMode: cam.stack.rawValue,
            mirrorFront: cam.mirrorFront,
            hapticsEnabled: hapticsEnabled,
            cameraControlSliders: cameraControlSliders
        )
        Task { try? await OpenPixelLabIntent.updateAppContext(ctx) }
        #endif
    }

    #if !APP_EXTENSION
    private func importLockedCaptures() async {
        let mgr = LockedCameraCaptureManager.shared
        let urls = mgr.sessionContentURLs
        guard !urls.isEmpty else { return }
        let fm = FileManager.default
        let dstDir = Developer.docs
        var imported = false
        for dir in urls {
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for src in files {
                    let dst = dstDir.appendingPathComponent(src.lastPathComponent)
                    if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
                    if (try? fm.moveItem(at: src, to: dst)) != nil { imported = true }
                }
            }
            try? await mgr.invalidateSessionContent(at: dir)
        }
        if imported {
            let thumb = await Task.detached(priority: .utility) { Shot.list().first?.image(160) }.value
            if let thumb { cam.lastThumb = thumb }
        }
    }
    #endif

    private func loadDemo() {
        if let u = Bundle.main.url(forResource: "demo", withExtension: "jpg"), let i = CIImage(contentsOf: u) { preview.feedDemo(i) }
        let env = ProcessInfo.processInfo.environment
        if env["PL_DEMO_FRONT"] != nil { cam.select(cam.frontLens) }
        if env["PL_DEMO_LANDSCAPE"] != nil { cam.toggleFrontFrame() }
        if let p = env["PL_DEMO_PARAM"], let pp = Param(rawValue: p) { param = pp; editing = pp.isDevelop }
        if env["PL_DEMO_SYSTEM"] != nil { cam.pipeline = .system; dev.hdr = false }
        if let l = env["PL_DEMO_LOOK"] { dev.look = .gr(l) }
        // Focus box with an exposure / white-balance slider showing, for screenshots.
        if let f = env["PL_DEMO_FOCUS"] {
            focusPoint = CGPoint(x: 150, y: 250)
            if f == "ev" { cam.ev = 0.7; evFromDial = false; dragAxis = .ev }
            if f == "wb" { cam.kelvin = 6200; dragAxis = .wb }
            if f == "idle" { cam.ev = 0.3 }
            focusHideTask?.cancel()
        }
        if env["PL_DEMO_BENCH"] != nil {
            if param == nil { param = .iso }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { DialBench.shared.run() }
        }
    }

    // MARK: Top: pipeline · HDR, then status indicators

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

            Spacer()
            if dev.keepApplePhoto && cam.pipeline.isRAW {
                Text("对照")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 6).frame(height: 20)
                    .background(Capsule().fill(.yellow.opacity(0.16)))
                    .overlay(Capsule().stroke(.yellow.opacity(0.45), lineWidth: 0.75))
            }
            if cam.liveClip > 0.002 && cam.pipeline == .raw {
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.orange)
                    .rotationEffect(.degrees(cam.uiRotation))
            }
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
    }

    // MARK: Viewfinder with zoom control inside

    private func scheduleFocusDismiss(delay: Double) {
        focusHideTask?.cancel()
        focusHideTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { focusPoint = nil }
        }
    }

    private func showHUD(_ text: String, autoHide: Bool = false) {
        hudHideTask?.cancel()
        gestureHUD = text
        guard autoHide else { return }
        hudHideTask = Task {
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { gestureHUD = nil }
        }
    }

    private func triggerCapture() {
        guard !cam.busy else { return }
        withAnimation(.easeOut(duration: 0.06)) { blink = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { withAnimation { blink = false } }
        cam.develop = dev
        cam.capture()
    }

    private var viewfinder: some View {
        PreviewSurface(
            preview: preview,
            captureEnabled: !gallery && !sheet && !styles,
            onTap: { p, size in
                focusPoint = p
                if !evFromDial && abs(cam.ev) > 0.001 { cam.ev = 0 }
                if !wbFromDial && !wbLocked && cam.kelvin != nil { cam.kelvin = nil }
                cam.focus(at: devicePoint(p, in: size))
                scheduleFocusDismiss(delay: 3.0)
            },
            onCapture: { triggerCapture() }
        )
        .aspectRatio(cam.viewfinderAspect, contentMode: .fit)
        .overlay { if blink { Color.black } }
        .overlay(alignment: .topLeading) {
            if let p = focusPoint {
                FocusReticle(
                    ev: cam.ev, evRange: cam.evRange,
                    kelvin: cam.kelvin ?? cam.liveKelvin, kelvinManual: cam.kelvin != nil, wbLocked: wbLocked,
                    active: dragAxis
                )
                .rotationEffect(.degrees(cam.uiRotation))
                .position(p)
                .allowsHitTesting(false)
                .transition(.scale(scale: 1.25).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            if let hud = gestureHUD {
                Text(hud)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.72), in: Capsule())
                    .overlay(Capsule().stroke(.yellow.opacity(0.4), lineWidth: 0.75))
                    .padding(.top, 10)
                    .transition(.opacity)
            } else if let t = cam.toast {
                Text(t).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(.top, 10).transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) { zoomControl.padding(.bottom, 14) }
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { v in
                    guard focusPoint != nil else { return }
                    focusHideTask?.cancel()
                    // Rotate screen drag into the user's current gravity-aligned axes.
                    let rad = cam.uiRotation * .pi / 180
                    let c = cos(rad), s = sin(rad)
                    let dx = Double(v.translation.width), dy = Double(v.translation.height)
                    let localRight = dx * c + dy * s
                    let localUp = dx * s - dy * c

                    if dragAxis == nil {
                        if abs(localUp) >= abs(localRight) {
                            dragAxis = .ev
                            dragStartEV = cam.ev
                        } else {
                            dragAxis = .wb
                            dragStartKelvin = cam.kelvin ?? cam.liveKelvin
                        }
                    }
                    switch dragAxis {
                    case .ev:
                        let delta = Float(localUp) / 110
                        let next = ((dragStartEV + delta).clamped(to: cam.evRange) * 10).rounded() / 10
                        if abs(next - cam.ev) >= 0.05 { cam.ev = next }
                        showHUD(String(format: "EV %+.1f", cam.ev))
                    case .wb:
                        let delta = Float(localRight) * 10
                        let next = (((dragStartKelvin + delta) / 100).rounded() * 100).clamped(to: 2500...10000)
                        if cam.kelvin != next { cam.kelvin = next }
                        showHUD("WB \(Int(next))K")
                    case nil:
                        break
                    }
                }
                .onEnded { _ in
                    guard dragAxis != nil else { return }
                    if let hud = gestureHUD { showHUD(hud, autoHide: true) }
                    dragAxis = nil
                    scheduleFocusDismiss(delay: 2.0)
                }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { v in
                    guard !cam.lens.isFront, !pinchApplied else { return }
                    if v.magnification > 1.22 && cam.lens != .back2x {
                        pinchApplied = true
                        PLHaptics.impact(.light)
                        cam.select(.back2x)
                    } else if v.magnification < 0.82 && cam.lens != .back1x {
                        pinchApplied = true
                        PLHaptics.impact(.light)
                        cam.select(.back1x)
                    }
                }
                .onEnded { _ in pinchApplied = false }
        )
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
                    }.accessibilityIdentifier("zoom-" + l.id)
                }
            }
        }
        .padding(4)
        .background(.black.opacity(0.35), in: Capsule())
        .highPriorityGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { v in
                    guard !zoomSwiped, abs(v.translation.width) > 16 else { return }
                    let goRight = v.translation.width > 0
                    if cam.lens.isFront {
                        let target: FrontFrame = goRight ? .landscape : .portrait
                        if cam.frontFrame != target {
                            zoomSwiped = true
                            PLHaptics.impact(.light)
                            cam.toggleFrontFrame()
                        }
                    } else {
                        let target: Lens = goRight ? .back2x : .back1x
                        if cam.lens != target {
                            zoomSwiped = true
                            PLHaptics.impact(.light)
                            cam.select(target)
                        }
                    }
                }
                .onEnded { _ in zoomSwiped = false }
        )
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
        VStack(spacing: 4) {
            dialArea.frame(height: 76)
            paramRow
            shutterRow
                .padding(.top, 4)
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 24)
                        .onEnded { v in
                            if v.translation.height < -32 && abs(v.translation.height) > abs(v.translation.width) * 1.3 {
                                PLHaptics.impact(.light)
                                sheet = true
                            }
                        }
                )
        }
        .padding(.bottom, 8)
    }

    @ViewBuilder private var dialArea: some View {
        if let p = param {
            VStack(spacing: 0) {
                HStack {
                    Text(paramTitle(p)).font(.system(size: 13)).foregroundStyle(.white.opacity(0.55))
                    Text(paramValue(p)).font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isManual(p) ? .yellow : .white)
                    Spacer()
                    if p == .nr && dev.adaptive {
                        Text("自动 · ISO " + paramValue(.iso) + " → " + String(Int((dev.noise(iso: cam.liveISO) * 100).rounded())))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if p == .wb {
                        Button {
                            PLHaptics.impact(.light)
                            if wbLocked {
                                wbLocked = false
                                wbFromDial = false
                                cam.kelvin = nil
                            } else {
                                let k = (((cam.kelvin ?? cam.liveKelvin) / 100).rounded() * 100).clamped(to: 2500...10000)
                                cam.kelvin = k
                                wbLocked = true
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: wbLocked ? "lock.fill" : "lock.open")
                                Text(wbLocked ? "已锁" : "锁定")
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(wbLocked ? .black : .yellow)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(wbLocked ? Color.yellow : Color.yellow.opacity(0.16)))
                        }
                        .padding(.trailing, 6)
                    }
                    Button(p.isDevelop ? "重置" : "自动") { setAuto(p) }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isManual(p) ? .yellow : .white.opacity(0.3))
                        .disabled(!isManual(p))
                }
                .padding(.horizontal, 22)
                DialRuler(spec: spec(p), tick: tick(p), active: isManual(p), bridgeKey: p.rawValue, bridge: dialBridge) { setTick(p, $0) }
                    .id(p)
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("ruler")
                    .accessibilityLabel(paramTitle(p))
                    .accessibilityValue(paramValue(p))
                    .accessibilityAdjustableAction { direction in
                        let delta = direction == .increment ? 1 : -1
                        setTick(p, min(spec(p).steps, max(0, tick(p) + delta)))
                    }
            }
            .transition(.opacity)
        } else {
            HStack(spacing: 14) {
                if !bins.isEmpty {
                    ZStack(alignment: .topLeading) {
                        if showWaveform && wave.count == LivePreview.waveCols * LivePreview.waveRows {
                            Canvas { context, size in
                                // Subtle 25 / 50 / 75% luma reference guides.
                                for frac in [0.25, 0.5, 0.75] {
                                    let y = size.height * (1 - frac)
                                    var path = Path()
                                    path.move(to: CGPoint(x: 0, y: y))
                                    path.addLine(to: CGPoint(x: size.width, y: y))
                                    context.stroke(path, with: .color(.white.opacity(0.10)), lineWidth: 0.5)
                                }
                                let cols = LivePreview.waveCols, rows = LivePreview.waveRows
                                let cw = size.width / CGFloat(cols)
                                let ch = size.height / CGFloat(rows)
                                for col in 0..<cols {
                                    let base = col * rows
                                    for r in 0..<rows {
                                        let v = wave[base + r]
                                        guard v > 0.04 else { continue }
                                        let rect = CGRect(x: CGFloat(col) * cw, y: size.height - CGFloat(r + 1) * ch, width: max(1, cw), height: max(1, ch))
                                        let hot = r >= rows - 2 && cam.liveClip > 0.002
                                        context.fill(Path(rect), with: .color(hot ? .orange.opacity(Double(v)) : .white.opacity(Double(v) * 0.9)))
                                    }
                                }
                            }
                            .accessibilityLabel("取景亮度波形图")
                        } else {
                            Canvas { context, size in
                                let width = size.width / CGFloat(bins.count)
                                for (i, bin) in bins.enumerated() {
                                    let h = size.height * CGFloat(bin)
                                    let rect = CGRect(x: CGFloat(i) * width, y: size.height - h, width: max(1, width - 0.6), height: h)
                                    context.fill(Path(rect), with: .color(i > 61 && cam.liveClip > 0.002 ? .orange : .white.opacity(0.72)))
                                }
                            }
                            .accessibilityLabel("取景亮度直方图")
                        }
                        Text(showWaveform ? "WAVE" : "HIST")
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.45))
                            .padding(.top, 1)
                    }
                    .frame(height: 40)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        PLHaptics.impact(.light)
                        showWaveform.toggle()
                    }
                }
                VStack(alignment: .trailing, spacing: 4) {
                    Text("ISO " + paramValue(.iso) + "   " + paramValue(.shutter) + " s")
                    Text(paramValue(.wb) + "   EV " + paramValue(.ev)).foregroundStyle(.secondary)
                }
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.75)
            }.padding(.horizontal, 22)
        }
    }

    private var paramRow: some View {
        HStack(spacing: 2) {
            if cam.pipeline.isRAW {
                Button {
                    param = nil
                    editing.toggle()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: editing ? "slider.horizontal.3" : "camera")
                        Text(editing ? "冲洗" : "拍摄").font(.caption.bold())
                    }.foregroundStyle(.yellow).frame(width: 46, height: 46)
                        .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                }
                .accessibilityLabel(editing ? "切换至拍摄参数" : "切换至冲洗参数")
                .accessibilityIdentifier("parameterGroup")
            }
            ForEach(editing ? Param.develop : Param.capture) { p in
                paramCell(p).accessibilityIdentifier("param-" + p.rawValue)
            }
        }.padding(.horizontal, 8)
    }

    private func paramCell(_ p: Param) -> some View {
        let sel = param == p, manual = isManual(p)
        return VStack(spacing: 3) {
            Text(p.short).font(.system(size: 13, weight: .semibold))
            Text(paramValue(p)).font(.system(size: 12, weight: .regular, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .foregroundStyle(sel || manual ? .yellow : .white)
        .opacity(sel || manual ? 1 : 0.8)
        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        .background { if sel { RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.1)) } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .onTapGesture(count: 2) {
            guard isManual(p) || (p == .wb && wbLocked) else { return }
            PLHaptics.impact(.light)
            setAuto(p)
            showHUD("\(p.short) 已恢复自动", autoHide: true)
        }
        .onTapGesture(count: 1) {
            param = sel ? nil : p
        }
        .highPriorityGesture(
            DragGesture(minimumDistance: 6)
                .onChanged { v in
                    guard cellDragParam == p || abs(v.translation.width) >= abs(v.translation.height) * 0.8 else { return }
                    if cellDragParam != p {
                        cellDragParam = p
                        cellDragStartTick = tick(p)
                        if param != p { param = p }
                    }
                    dialBridge.dragChanged(key: p.rawValue, tx: v.translation.width, startTick: cellDragStartTick)
                }
                .onEnded { v in
                    guard cellDragParam == p else { return }
                    dialBridge.dragEnded(key: p.rawValue, velocity: v.velocity.width)
                    cellDragParam = nil
                }
        )
    }

    private var shutterRow: some View {
        let styled = dev.look != .natural
        return HStack(spacing: 0) {
            Button {
                if let onOpenFullApp { onOpenFullApp() }
                else { gallery = true }
            } label: {
                if let t = cam.lastThumb { Image(uiImage: t).resizable().scaledToFill() }
                else { Color.white.opacity(0.08).overlay(Image(systemName: "photo.on.rectangle").foregroundStyle(.white)) }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel("照片与冲洗").accessibilityIdentifier("library")
            .rotationEffect(.degrees(cam.uiRotation))

            Spacer()

            Button { sheet = true } label: {
                RoundControl { Image(systemName: "gearshape") }
                    .rotationEffect(.degrees(cam.uiRotation))
            }
            .buttonStyle(PressScale())
            .accessibilityLabel("设置").accessibilityIdentifier("settings")

            Spacer()

            Button { triggerCapture() } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 3).frame(width: 72, height: 72)
                    Circle().fill(.white).frame(width: 60, height: 60)
                    if cam.busy { ProgressView().tint(.black) }
                }
            }
            .accessibilityLabel("快门").accessibilityIdentifier("shutter").disabled(cam.busy)

            Spacer()

            Button { styles = true } label: {
                RoundControl(accent: styled) { Image(systemName: styled ? "cube.fill" : "cube") }
                    .rotationEffect(.degrees(cam.uiRotation))
            }
            .buttonStyle(PressScale())
            .accessibilityLabel(dev.look.label).accessibilityIdentifier("styles")

            Spacer()

            Button {
                PLHaptics.impact(.light)
                flipTurns += 1
                cam.flipCamera()
            } label: {
                RoundControl {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .symbolEffect(.rotate.byLayer, value: flipTurns)
                }
                .rotationEffect(.degrees(cam.uiRotation))
            }
            .buttonStyle(PressScale())
            .accessibilityLabel("切换前后镜头").accessibilityIdentifier("flip")
        }
        .padding(.horizontal, 18)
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
        case .ev:
            cam.ev = cam.evRange.lowerBound + Float(t) / 10
            evFromDial = abs(cam.ev) > 0.001
        case .exposure: dev.exposure = Float(t) / 10 - 3
        case .iso: if isoTable.indices.contains(t) { cam.iso = Float(isoTable[t]).clamped(to: cam.isoRange) }
        case .shutter: if shutterTable.indices.contains(t) { cam.shutter = shutterTable[t].clamped(to: cam.shutterRange) }
        case .wb:
            cam.kelvin = Float((t + 25) * 100)
            wbFromDial = true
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
        case .ev: cam.ev = 0; evFromDial = false
        case .iso: cam.iso = nil
        case .shutter: cam.shutter = nil
        case .wb: cam.kelvin = nil; wbFromDial = false; wbLocked = false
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
        case .ev: String(format: "%+.1f", cam.iso != nil && cam.shutter != nil ? cam.liveMeterEV : cam.ev)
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
        let zoom = cam.pipeline.previewZoom(cam.lens)
        x = 0.5 + (x - 0.5) / zoom
        y = 0.5 + (y - 0.5) / zoom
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

/// One visual language for every round control: 44 pt hit area, 40 pt dark disc with a hairline
/// rim, SF Symbol at 17 pt semibold. `accent` switches to the yellow "active" state.
/// Focus box with exposure (right, vertical) and white balance (bottom, horizontal) sliders.
/// Both sliders share one design: a hairline track that brightens while dragging, a thumb, and a
/// value pill that appears only when the value differs from auto or is being changed.
enum ViewfinderDragAxis { case ev, wb }

struct FocusReticle: View {
    let ev: Float
    let evRange: ClosedRange<Float>
    let kelvin: Float
    let kelvinManual: Bool
    let wbLocked: Bool
    let active: ViewfinderDragAxis?

    private let box: CGFloat = 70
    private let trackLen: CGFloat = 92
    private let gap: CGFloat = 12

    private var evFrac: CGFloat { CGFloat((ev - evRange.lowerBound) / max(0.01, evRange.upperBound - evRange.lowerBound)).clamped(to: 0...1) }
    private var wbFrac: CGFloat { CGFloat((kelvin - 2500) / 7500).clamped(to: 0...1) }
    private var evOn: Bool { active == .ev || abs(ev) > 0.05 }
    private var wbOn: Bool { active == .wb || kelvinManual }

    var body: some View {
        ZStack {
            corners
            evSlider.offset(x: box / 2 + gap)
            wbSlider.offset(y: box / 2 + gap)
        }
        .frame(width: box + 2 * (gap + 70), height: box + 2 * (gap + 40))
        .animation(.snappy(duration: 0.2), value: active)
        .animation(.snappy(duration: 0.2), value: evOn)
        .animation(.snappy(duration: 0.2), value: wbOn)
    }

    /// Bracket corners instead of a full square: lighter over the subject, same yellow.
    private var corners: some View {
        Canvas { ctx, size in
            let r = CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75), l: CGFloat = 14
            var p = Path()
            for (o, dx, dy) in [(CGPoint(x: r.minX, y: r.minY), 1.0, 1.0), (CGPoint(x: r.maxX, y: r.minY), -1.0, 1.0),
                                (CGPoint(x: r.minX, y: r.maxY), 1.0, -1.0), (CGPoint(x: r.maxX, y: r.maxY), -1.0, -1.0)] {
                p.move(to: CGPoint(x: o.x + dx * l, y: o.y)); p.addLine(to: o); p.addLine(to: CGPoint(x: o.x, y: o.y + dy * l))
            }
            ctx.stroke(p, with: .color(.yellow), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            // centre tick
            var c = Path(); c.move(to: CGPoint(x: r.midX - 3, y: r.midY)); c.addLine(to: CGPoint(x: r.midX + 3, y: r.midY))
            c.move(to: CGPoint(x: r.midX, y: r.midY - 3)); c.addLine(to: CGPoint(x: r.midX, y: r.midY + 3))
            ctx.stroke(c, with: .color(.yellow.opacity(0.6)), lineWidth: 1)
        }
        .frame(width: box, height: box)
        .shadow(color: .black.opacity(0.35), radius: 1.5)
    }

    private func track(vertical: Bool, frac: CGFloat, highlighted: Bool, gradient: [Color]?) -> some View {
        let len = highlighted ? trackLen : trackLen * 0.72
        return ZStack {
            Capsule()
                .fill(gradient.map { AnyShapeStyle(LinearGradient(colors: $0, startPoint: .leading, endPoint: .trailing)) } ?? AnyShapeStyle(Color.white))
                .opacity(highlighted ? 0.85 : 0.35)
                .frame(width: vertical ? 1.5 : len, height: vertical ? len : 1.5)
            // centre detent
            Capsule().fill(.white.opacity(0.7)).frame(width: vertical ? 5 : 1, height: vertical ? 1 : 5)
        }
        .shadow(color: .black.opacity(0.4), radius: 1)
        .frame(width: vertical ? 20 : len, height: vertical ? len : 20)
        .overlay {
            let off = (frac - 0.5) * len
            thumb(vertical: vertical, highlighted: highlighted)
                .offset(x: vertical ? 0 : off, y: vertical ? -off : 0)
        }
    }

    @ViewBuilder private func thumb(vertical: Bool, highlighted: Bool) -> some View {
        if vertical {
            Image(systemName: "sun.max.fill")
                .font(.system(size: highlighted ? 15 : 12, weight: .semibold))
                .foregroundStyle(.yellow)
                .shadow(color: .black.opacity(0.55), radius: 2)
        } else {
            Circle().fill(.yellow)
                .frame(width: highlighted ? 11 : 8, height: highlighted ? 11 : 8)
                .overlay(Circle().strokeBorder(.black.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.55), radius: 2)
        }
    }

    private func pill(_ t: String, icon: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let icon { Image(systemName: icon).font(.system(size: 8, weight: .bold)) }
            Text(t).font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
        }
        .foregroundStyle(.yellow)
        .padding(.horizontal, 6).frame(height: 18)
        .background(Capsule().fill(.black.opacity(0.55)))
        .fixedSize()
    }

    private var evSlider: some View {
        track(vertical: true, frac: evFrac, highlighted: active == .ev, gradient: nil)
            .overlay(alignment: .leading) {
                if evOn {
                    pill(String(format: "%+.1f", ev))
                        .offset(x: 18, y: -(evFrac - 0.5) * (active == .ev ? trackLen : trackLen * 0.72))
                        .transition(.opacity)
                }
            }
    }

    private var wbSlider: some View {
        track(vertical: false, frac: wbFrac, highlighted: active == .wb,
              gradient: [Color(red: 0.55, green: 0.78, blue: 1), .white, Color(red: 1, green: 0.72, blue: 0.4)])
            .overlay(alignment: .top) {
                if wbOn {
                    pill("\(Int((kelvin / 100).rounded()) * 100)K", icon: wbLocked ? "lock.fill" : nil)
                        .offset(x: (wbFrac - 0.5) * (active == .wb ? trackLen : trackLen * 0.72), y: 18)
                        .transition(.opacity)
                }
            }
    }
}

/// Subtle press feedback shared by the round controls.
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

struct RoundControl<Label: View>: View {
    var accent = false
    var size: CGFloat = 40
    /// Placed over the live image: dark disc so it stays legible on bright scenes.
    var overImage = false
    @ViewBuilder var label: () -> Label
    private var fill: Color {
        if overImage { return .black.opacity(0.5) }
        return accent ? Color.yellow.opacity(0.18) : Color.white.opacity(0.12)
    }
    var body: some View {
        label()
            .font(.system(size: size >= 40 ? 17 : 15, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(accent ? Color.yellow : .white)
            .frame(width: size, height: size)
            .background(Circle().fill(fill))
            .overlay(Circle().strokeBorder(accent ? Color.yellow.opacity(0.55) : Color.white.opacity(0.14), lineWidth: 0.75))
            .frame(width: 44, height: 44)
            .contentShape(Circle())
    }
}

func shutterText(_ s: Double) -> String {
    guard s > 0 else { return "--" }
    return s >= 0.5 ? String(format: "%.1f\"", s) : "1/\(Int((1 / s).rounded()))"
}

// MARK: - Settings sheet: everything that is not touched per shot

struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var cam: CameraEngine
    @Binding var dev: DevelopSettings
    @AppStorage("hapticsEnabled") private var hapticsEnabled = true
    @AppStorage("cameraControlSliders") private var cameraControlSliders = true
    @State private var showAdvanced = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("成像管线", selection: $cam.pipeline) {
                        ForEach(Pipeline.allCases.filter { cam.available.contains($0) }) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    if cam.pipeline == .raw {
                        Picker("高光堆栈", selection: $cam.stack) {
                            ForEach(StackMode.allCases) { Text($0.title).tag($0) }
                        }
                        .disabled(cam.maxBracket < 2)
                    }
                    Toggle("前置自拍镜像", isOn: $cam.mirrorFront)
                    Toggle("触感反馈", isOn: $hapticsEnabled)
                    Toggle(isOn: $cameraControlSliders) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("相机按键调节参数")
                            Text("轻按并滑动相机控制键调节 EV、焦段与风格；关闭后仅保留重按拍照")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("拍摄")
                } footer: {
                    if cam.pipeline == .raw && cam.maxBracket >= 2 {
                        Text("\(cam.pipeline.detail)。高光堆栈会在亮部溢出时自动加拍欠曝帧并在线性空间合成，请保持手持稳定。")
                    } else {
                        Text(cam.pipeline.detail)
                    }
                }

                Section {
                    Toggle("HDR 输出", isOn: $dev.hdr)
                    if dev.hdr && cam.pipeline.isRAW {
                        HDRControl(settings: $dev)
                    }
                    if cam.pipeline.isRAW || dev.look != .natural || dev.grain > 0 {
                        HEIFControl(settings: $dev)
                    }
                } header: {
                    Text("输出与画质")
                } footer: {
                    Text(dev.hdr
                         ? "输出 8-bit Display P3 HEIF，同时写入 ISO 21496-1 与 Apple 传统双增益图，兼容相册、微信与小红书。"
                         : "输出 8-bit Display P3 SDR HEIF。RAW 高光会柔和压缩，不附加增益图。")
                }

                if cam.pipeline.isRAW {
                    Section {
                        HighlightControls(settings: $dev, front: cam.lens.isFront)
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
                        Text("RAW 冲洗")
                    }
                }

                Section {
                    Toggle("存入系统相册", isOn: $dev.saveToPhotos)
                    if cam.pipeline.isRAW {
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
                } header: {
                    Text("存储与采集")
                } footer: {
                    Text("PixelLab · GR 风格基于 GR Color Engine by callmeSeva（PolyForm Noncommercial 1.0.0）")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .tint(.yellow)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.fontWeight(.semibold)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
        .tint(.yellow)
    }
}
