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
    @AppStorage("autoFocusPeakingOnMF") private var autoFocusPeakingOnMF = true
    @AppStorage("highlightPreviewEnabled") private var highlightPreviewEnabled = false
    @AppStorage("photoAspect") private var photoAspect: PhotoAspect = .ratio3x2
    @AppStorage("enabledPhotoAspects") private var enabledPhotoAspectsRaw: String = PhotoAspect.defaultEnabledRaw
    @AppStorage("uiLayout") private var uiLayout: UILayoutStyle = .island
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @AppStorage("shutterStyle") private var shutterStyle: ShutterStyle = .classicGlass
    @AppStorage("flashMode") private var savedFlashMode: FlashMode = .off
    @AppStorage("timerSeconds") private var timerSeconds = 0
    @AppStorage("gridEnabled") private var gridEnabled = false
    @AppStorage("gridStyle") private var gridStyle: GridMode = .thirds
    @AppStorage("showLevel") private var showLevel = false
    @AppStorage("levelTolerance") private var levelTolerance: Double = 1.2
    @AppStorage("levelHaptics") private var levelHaptics = true
    @AppStorage("levelBallSensitivity") private var levelBallSensitivity: Double = 1.8
    @AppStorage("levelBallTriggerAngle") private var levelBallTriggerAngle: Double = 18.0
    @AppStorage("watermarkEnabled") private var savedWatermark = false
    @AppStorage("watermarkStyle") private var savedWatermarkStyle: WatermarkStyle = .overlay
    @AppStorage("watermarkPosition") private var savedWatermarkPosition: WatermarkPosition = .split
    @AppStorage("watermarkFont") private var savedWatermarkFont: WatermarkFont = .sans
    @AppStorage("watermarkScale") private var savedWatermarkScale: Double = 1.0
    @AppStorage("watermarkShowDevice") private var savedWatermarkDevice = true
    @AppStorage("watermarkShowExif") private var savedWatermarkExif = true
    @AppStorage("watermarkShowDate") private var savedWatermarkDate = false
    @AppStorage("topBarItems") private var topBarItemsRaw = TopBarItem.encode(TopBarItem.defaultItems)
    @AppStorage("topBarOrder") private var topBarOrderRaw = TopBarItem.encode(TopBarItem.defaultItems)
    @State private var param: Param? = nil
    @State private var dialDismissTask: Task<Void, Never>?
    @State private var customizeTopBar = false
    @State private var customizeInitialItem: TopBarItem = .grid
    @State private var countdownRemaining: Int? = nil
    @State private var countdownTask: Task<Void, Never>?
    @State private var wasLevelAligned = false
    @State private var bins: [Float] = []
    @State private var wave: UIImage? = nil
    @State private var editing = false
    @State private var styles = false
    @Namespace private var galleryZoom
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
    @State private var wbFocusDial: WBFocusDial = .temp
    @State private var wbPreset: WBPreset = .auto
    @State private var showGrayRing = false
    @State private var focusLocked = false
    @State private var manualFocusPeaking: Bool? = nil
    @State private var flipTurns = 0
    @State private var cellDragParam: Param?
    @State private var cellDragStartTick = 0
    @State private var dialBridge = DialBridge()
    @State private var gestureHUD: String?
    @State private var hudHideTask: Task<Void, Never>?
    @State private var pinchApplied = false
    @State private var zoomSwiped = false
    @State private var blink = false

    private var shouldShowOnboarding: Bool {
        #if APP_EXTENSION
        return false
        #else
        let env = ProcessInfo.processInfo.environment
        if env["PL_DEMO_ONBOARDING"] != nil { return true }
        if env["PL_DEMO_PARAM"] != nil || env["PL_DEMO_LAYOUT"] != nil || env["PL_DEMO_FOCUS"] != nil || env["PL_DEMO_BENCH"] != nil {
            return false
        }
        return !hasCompletedOnboarding
        #endif
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Group {
                if uiLayout == .island {
                    islandLayout
                } else {
                    classicLayout
                }
            }
            .animation(.easeInOut(duration: 0.2), value: cam.controlsFullscreen)

            if shouldShowOnboarding {
                OnboardingView(
                    uiLayout: $uiLayout,
                    saveDNG: $savedDNG,
                    keepApplePhoto: $savedKeepApple,
                    hdr: $savedHDR,
                    saveToPhotos: $savedToPhotos
                ) {
                    dev.saveDNG = savedDNG
                    dev.keepApplePhoto = savedKeepApple
                    dev.hdr = savedHDR
                    dev.saveToPhotos = savedToPhotos
                    hasCompletedOnboarding = true
                    pushAppContext()
                    Task { await startCameraIfReady() }
                }
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: shouldShowOnboarding)
        .fullScreenCover(isPresented: $gallery) {
            PhotoLibrary()
                .navigationTransition(.zoom(sourceID: "library", in: galleryZoom))
        }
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
            cam.setSessionPaused(open, preview: preview)
            cam.uiPaused = sheet || open || styles || customizeTopBar
        }
        .onChange(of: sheet) { _, open in cam.uiPaused = open || gallery || styles || customizeTopBar }
        .onChange(of: styles) { _, open in cam.uiPaused = sheet || gallery || open || customizeTopBar }
        .onChange(of: customizeTopBar) { _, open in cam.uiPaused = sheet || gallery || styles || open }
        .sheet(isPresented: $sheet) {
            SettingsSheet(
                pipeline: $cam.pipeline,
                stack: $cam.stack,
                mirrorFront: $cam.mirrorFront,
                available: cam.available,
                maxBracket: cam.maxBracket,
                isFront: cam.lens.isFront,
                supportsControls: cam.session.supportsControls,
                aspectRatio: cam.viewfinderAspect,
                dev: $dev,
                uiLayout: $uiLayout,
                shutterStyle: $shutterStyle,
                topBarItemsRaw: $topBarItemsRaw
            ) {
                resetAppToInitialState()
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $customizeTopBar) {
            TopBarCustomizerSheet(
                rawSelection: $topBarItemsRaw,
                pipeline: $cam.pipeline,
                stack: $cam.stack,
                available: cam.available,
                maxBracket: cam.maxBracket,
                dev: $dev,
                aspectRatio: cam.viewfinderAspect,
                initialItem: customizeInitialItem
            )
            .presentationDetents([.height(460), .large])
            .presentationBackgroundInteraction(.enabled(upThrough: .height(460)))
            .presentationDragIndicator(.visible)
        }
        .task {
            if let l = ProcessInfo.processInfo.environment["PL_DEMO_LAYOUT"], let style = UILayoutStyle(rawValue: l) {
                uiLayout = style
            }
            guard !shouldShowOnboarding else { return }
            await startCameraIfReady()
        }
        .onChange(of: dev.outputQuality) { _, value in savedQuality = value; pushAppContext() }
        .onChange(of: dev.hdr) { _, value in savedHDR = value; pushAppContext() }
        .onChange(of: dev.saveDNG) { _, value in savedDNG = value; pushAppContext() }
        .onChange(of: dev.keepApplePhoto) { _, value in savedKeepApple = value; pushAppContext() }
        .onChange(of: dev.saveToPhotos) { _, value in savedToPhotos = value; pushAppContext() }
        .onChange(of: dev.watermark) { _, value in savedWatermark = value == true; pushAppContext() }
        .onChange(of: savedFlashMode) { _, value in cam.flashMode = value; pushAppContext() }
        .onChange(of: savedWatermarkStyle) { _, value in dev.watermarkStyle = value; pushAppContext() }
        .onChange(of: savedWatermarkPosition) { _, value in dev.watermarkPosition = value; pushAppContext() }
        .onChange(of: savedWatermarkFont) { _, value in dev.watermarkFont = value; pushAppContext() }
        .onChange(of: savedWatermarkScale) { _, value in dev.watermarkScale = Float(value); pushAppContext() }
        .onChange(of: savedWatermarkDevice) { _, value in dev.watermarkShowDevice = value; pushAppContext() }
        .onChange(of: savedWatermarkExif) { _, value in dev.watermarkShowExif = value; pushAppContext() }
        .onChange(of: savedWatermarkDate) { _, value in dev.watermarkShowDate = value; pushAppContext() }
        .onChange(of: gridEnabled) { _, _ in pushAppContext() }
        .onChange(of: gridStyle) { _, _ in pushAppContext() }
        .onChange(of: showLevel) { _, _ in pushAppContext() }
        .onChange(of: levelTolerance) { _, _ in pushAppContext() }
        .onChange(of: levelHaptics) { _, _ in pushAppContext() }
        .onChange(of: timerSeconds) { _, _ in pushAppContext() }
        .onChange(of: showWaveform) { _, _ in pushAppContext() }
        .onChange(of: topBarItemsRaw) { _, _ in pushAppContext() }
        .onChange(of: topBarOrderRaw) { _, _ in pushAppContext() }
        .onChange(of: cam.stack) { _, value in savedStack = value; pushAppContext() }
        .onChange(of: cam.mirrorFront) { _, value in savedMirrorFront = value; pushAppContext() }
        .onChange(of: hapticsEnabled) { _, value in cam.applyHaptics(value); pushAppContext() }
        .onChange(of: cameraControlSliders) { _, value in cam.cameraControlSliders = value; pushAppContext() }
        .onChange(of: uiLayout) { _, _ in pushAppContext() }
        .onChange(of: shutterStyle) { _, _ in pushAppContext() }
        .onChange(of: cam.levelAngle) { _, angle in
            guard showLevel, !cam.levelFlat else { return }
            let aligned = abs(angle) < levelTolerance
            if aligned && !wasLevelAligned && levelHaptics { PLHaptics.selection() }
            wasLevelAligned = aligned
        }
        .onChange(of: cam.levelBallX) { _, _ in
            guard showLevel, cam.levelFlat else { return }
            let tiltDeg = asin(min(1, hypot(cam.levelBallX, cam.levelBallY))) * 180 / .pi
            let aligned = tiltDeg < max(1.2, levelTolerance * 1.4)
            if aligned && !wasLevelAligned && levelHaptics { PLHaptics.selection() }
            wasLevelAligned = aligned
        }
        .onChange(of: cam.focus) { _, f in
            if f == nil { manualFocusPeaking = nil }
            syncPreviewOverlays()
        }
        .onChange(of: manualFocusPeaking) { _, _ in syncPreviewOverlays() }
        .onChange(of: autoFocusPeakingOnMF) { _, _ in syncPreviewOverlays() }
        .onChange(of: highlightPreviewEnabled) { _, _ in syncPreviewOverlays() }
        .onChange(of: photoAspect) { _, v in cam.photoAspect = v }
        .onChange(of: levelBallTriggerAngle) { _, v in cam.levelBallTriggerAngle = v }
        .onAppear {
            cam.photoAspect = photoAspect
            cam.levelBallTriggerAngle = levelBallTriggerAngle
            syncPreviewOverlays()
        }
        .onChange(of: dev) { _, v in cam.develop = v; cam.syncLookControl(v.look); updatePreview() }
        .onChange(of: cam.lens) { _, _ in updatePreview() }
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

    private func startCameraIfReady() async {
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
                if let rawLayout = ctx.uiLayout, let style = UILayoutStyle(rawValue: rawLayout) { uiLayout = style }
                if let wm = ctx.watermark { savedWatermark = wm }
                if let rawWmStyle = ctx.watermarkStyle, let s = WatermarkStyle(rawValue: rawWmStyle) { savedWatermarkStyle = s }
                if let rawWmPos = ctx.watermarkPosition, let p = WatermarkPosition(rawValue: rawWmPos) { savedWatermarkPosition = p }
                if let rawWmFont = ctx.watermarkFont, let f = WatermarkFont(rawValue: rawWmFont) { savedWatermarkFont = f }
                if let wmScale = ctx.watermarkScale { savedWatermarkScale = wmScale }
                if let wmDev = ctx.watermarkShowDevice { savedWatermarkDevice = wmDev }
                if let wmExif = ctx.watermarkShowExif { savedWatermarkExif = wmExif }
                if let wmDate = ctx.watermarkShowDate { savedWatermarkDate = wmDate }
                if let rawShutter = ctx.shutterStyle, let st = ShutterStyle(rawValue: rawShutter) { shutterStyle = st }
                if let ge = ctx.gridEnabled { gridEnabled = ge }
                if let rawGs = ctx.gridStyle, let gs = GridMode(rawValue: rawGs) { gridStyle = gs }
                if let sl = ctx.showLevel { showLevel = sl }
                if let lt = ctx.levelTolerance { levelTolerance = lt }
                if let lh = ctx.levelHaptics { levelHaptics = lh }
                if let rawFm = ctx.flashMode, let fm = FlashMode(rawValue: rawFm) { savedFlashMode = fm }
                if let ts = ctx.timerSeconds { timerSeconds = ts }
                if let sw = ctx.showWaveform { showWaveform = sw }
                if let tbi = ctx.topBarItems { topBarItemsRaw = tbi }
                if let tbo = ctx.topBarOrder { topBarOrderRaw = tbo }
            }
        }
        dev.heifQuality = savedQuality
        dev.hdr = savedHDR
        dev.saveDNG = savedDNG
        dev.keepApplePhoto = savedKeepApple
        dev.saveToPhotos = savedToPhotos
        dev.watermark = savedWatermark
        dev.watermarkStyle = savedWatermarkStyle
        dev.watermarkPosition = savedWatermarkPosition
        dev.watermarkFont = savedWatermarkFont
        dev.watermarkScale = Float(savedWatermarkScale)
        dev.watermarkShowDevice = savedWatermarkDevice
        dev.watermarkShowExif = savedWatermarkExif
        dev.watermarkShowDate = savedWatermarkDate
        cam.flashMode = savedFlashMode
        cam.stack = savedStack
        cam.mirrorFront = savedMirrorFront
        cam.cameraControlSliders = cameraControlSliders
        cam.onDeviceChange = { [preview] d in preview.updateConnection(device: d) }
        cam.onLookChange = { look in dev.look = look }
        if !cam.session.outputs.contains(preview.output) { preview.attach(to: cam.session) }
        preview.onScope = { v, histogram, waveform in
            Task { @MainActor in
                guard !sheet && !gallery && !styles && !customizeTopBar else { return }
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

    private func resetAppToInitialState() {
        dialDismissTask?.cancel()
        param = nil
        editing = false
        wbLocked = false
        focusLocked = false
        evFromDial = false
        wbFromDial = false
        cam.ev = 0
        cam.iso = nil
        cam.shutter = nil
        cam.kelvin = nil
        cam.focus = nil
        cam.pipeline = .raw
        cam.stack = .auto
        cam.mirrorFront = true
        cam.cameraControlSliders = true

        savedQuality = .balanced
        savedHDR = true
        savedDNG = true
        savedKeepApple = false
        savedToPhotos = true
        savedStack = .auto
        savedMirrorFront = true
        showWaveform = false
        hapticsEnabled = true
        cameraControlSliders = true
        uiLayout = .island
        shutterStyle = .classicGlass
        savedFlashMode = .off
        cam.flashMode = .off
        timerSeconds = 0
        gridEnabled = false
        gridStyle = .thirds
        showLevel = false
        levelTolerance = 1.2
        levelHaptics = true
        savedWatermark = false
        savedWatermarkStyle = .overlay
        savedWatermarkPosition = .split
        savedWatermarkFont = .sans
        savedWatermarkScale = 1.0
        savedWatermarkDevice = true
        savedWatermarkExif = true
        savedWatermarkDate = false
        topBarItemsRaw = TopBarItem.encode(TopBarItem.defaultItems)
        countdownTask?.cancel()
        countdownRemaining = nil

        dev = DevelopSettings()
        cam.develop = dev
        updatePreview()
        pushAppContext()
        sheet = false
        hasCompletedOnboarding = false
    }

    private var islandLayout: some View {
        VStack(spacing: 0) {
            islandBar
                .opacity(cam.controlsFullscreen ? 0 : 1)
            topBar
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .frame(height: 46)
                .opacity(cam.controlsFullscreen ? 0 : 1)
            viewfinder
                .layoutPriority(1)
            islandBottom
                .opacity(cam.controlsFullscreen ? 0 : 1)
        }
        .ignoresSafeArea(.container, edges: [.top, .bottom])
    }

    private var classicLayout: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 52)
            topBar
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .frame(height: 46)
                .opacity(cam.controlsFullscreen ? 0 : 1)
            viewfinder
                .layoutPriority(1)
            classicBottom
                .opacity(cam.controlsFullscreen ? 0 : 1)
        }
        .ignoresSafeArea(.container, edges: [.top, .bottom])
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
            cameraControlSliders: cameraControlSliders,
            uiLayout: uiLayout.rawValue,
            watermark: savedWatermark,
            watermarkStyle: savedWatermarkStyle.rawValue,
            watermarkPosition: savedWatermarkPosition.rawValue,
            watermarkFont: savedWatermarkFont.rawValue,
            watermarkScale: savedWatermarkScale,
            watermarkShowDevice: savedWatermarkDevice,
            watermarkShowExif: savedWatermarkExif,
            watermarkShowDate: savedWatermarkDate,
            shutterStyle: shutterStyle.rawValue,
            gridEnabled: gridEnabled,
            gridStyle: gridStyle.rawValue,
            showLevel: showLevel,
            levelTolerance: levelTolerance,
            levelHaptics: levelHaptics,
            flashMode: savedFlashMode.rawValue,
            timerSeconds: timerSeconds,
            showWaveform: showWaveform,
            topBarItems: topBarItemsRaw,
            topBarOrder: topBarOrderRaw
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

    // MARK: Top: Dynamic Island flanking scope & readout, then RAW · HDR switches

    private func scopeGraph(height: CGFloat, labelSize: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            if showWaveform, let waveImg = wave {
                ZStack {
                    Canvas { context, size in
                        for frac in [0.25, 0.5, 0.75] {
                            let y = size.height * (1 - frac)
                            var path = Path()
                            path.move(to: CGPoint(x: 0, y: y))
                            path.addLine(to: CGPoint(x: size.width, y: y))
                            context.stroke(path, with: .color(.white.opacity(0.10)), lineWidth: 0.5)
                        }
                    }
                    Image(uiImage: waveImg)
                        .resizable()
                        .interpolation(.medium)
                }
                .accessibilityLabel("取景亮度波形图")
            } else {
                Canvas { context, size in
                    let width = size.width / CGFloat(bins.count)
                    for (i, bin) in bins.enumerated() {
                        let h = size.height * CGFloat(bin)
                        let rect = CGRect(x: CGFloat(i) * width, y: size.height - h, width: max(1, width - 0.5), height: h)
                        context.fill(Path(rect), with: .color(i > 61 && cam.liveClip > 0.002 ? .orange : .white.opacity(0.76)))
                    }
                }
                .accessibilityLabel("取景亮度直方图")
            }
            Text(showWaveform ? "WAVE" : "HIST")
                .font(.system(size: labelSize, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.45))
        }
        .frame(height: height)
        .contentShape(Rectangle())
        .onTapGesture {
            PLHaptics.impact(.light)
            showWaveform.toggle()
        }
    }

    private var islandBar: some View {
        HStack(spacing: 0) {
            // Left ear of Dynamic Island: live histogram / waveform
            Group {
                if !bins.isEmpty {
                    scopeGraph(height: 28, labelSize: 7)
                } else {
                    Color.clear.frame(height: 28)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Reserve center space for Dynamic Island
            Color.clear.frame(width: 134, height: 1)

            // Right ear of Dynamic Island: 2-row clock on left + 2-row ISO / S / WB / EV readout on right
            HStack(spacing: 5) {
                LiveClockColumn(size: 8.5, spacing: 2)
                VStack(alignment: .trailing, spacing: 2) {
                    Text("ISO " + paramValue(.iso) + " " + paramValue(.shutter))
                    Text(paramValue(.wb) + " EV" + paramValue(.ev)).foregroundStyle(.secondary)
                }
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            }
            .lineLimit(1).minimumScaleFactor(0.65)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 24)
        .frame(height: 36)
        .padding(.top, 16)
    }

    private var topBar: some View {
        let items = TopBarItem.decode(topBarItemsRaw)
        return HStack(spacing: 6) {
            ForEach(items) { item in
                topBarButton(item)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.24), value: topBarItemsRaw)
        .frame(maxWidth: .infinity, alignment: .center)
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.45) {
            openTopBarCustomizer()
        }
    }

    private func openTopBarCustomizer(_ item: TopBarItem? = nil) {
        PLHaptics.impact(.medium)
        if let item { customizeInitialItem = item }
        customizeTopBar = true
    }

    @ViewBuilder
    private func topBarButton(_ item: TopBarItem) -> some View {
        switch item {
        case .pipeline:
            chip("RAW", on: dev.saveDNG && cam.pipeline.isRAW, tint: .orange, strike: !dev.saveDNG || !cam.pipeline.isRAW)
                .onTapGesture {
                    PLHaptics.impact(.light)
                    if cam.pipeline.isRAW {
                        dev.saveDNG.toggle()
                        showHUD(dev.saveDNG ? "保留原始 DNG 开" : "不保留原始 DNG", autoHide: true)
                    } else {
                        showHUD("当前为系统管线，请在设置中切换 RAW", autoHide: true)
                    }
                }
                .onLongPressGesture(minimumDuration: 0.45) { openTopBarCustomizer(.pipeline) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("保留原始 DNG")

        case .aspect:
            chip(photoAspect.title, on: photoAspect != .ratio3x2, tint: .yellow)
                .onTapGesture {
                    PLHaptics.impact(.light)
                    let list = PhotoAspect.decodeEnabled(enabledPhotoAspectsRaw)
                    let next = list[((list.firstIndex(of: photoAspect) ?? -1) + 1) % list.count]
                    withAnimation(.snappy(duration: 0.2)) { photoAspect = next }
                    showHUD("画幅 \(next.title)", autoHide: true)
                }
                .onLongPressGesture(minimumDuration: 0.45) { openTopBarCustomizer(.aspect) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("画幅比例 \(photoAspect.title)")

        case .hdr:
            chip("HDR", on: dev.hdr, tint: .yellow, strike: !dev.hdr)
                .onTapGesture {
                    PLHaptics.impact(.light)
                    dev.hdr.toggle()
                }
                .onLongPressGesture(minimumDuration: 0.45) { openTopBarCustomizer(.hdr) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("HDR 输出")

        case .flash:
            iconChip(icon: savedFlashMode.icon, text: nil, on: savedFlashMode != .off, tint: .yellow)
                .onTapGesture {
                    PLHaptics.impact(.light)
                    savedFlashMode = savedFlashMode.next
                    showHUD("闪光灯 · \(savedFlashMode.title)", autoHide: true)
                }
                .onLongPressGesture(minimumDuration: 0.45) { openTopBarCustomizer(.flash) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("闪光灯")

        case .timer:
            iconChip(
                icon: "timer",
                text: timerSeconds > 0 ? "\(timerSeconds)s" : nil,
                on: timerSeconds > 0,
                tint: .yellow
            )
            .onTapGesture {
                PLHaptics.impact(.light)
                timerSeconds = timerSeconds == 0 ? 3 : (timerSeconds == 3 ? 10 : 0)
                showHUD(timerSeconds == 0 ? "倒计时 关" : "倒计时 \(timerSeconds)s", autoHide: true)
            }
            .onLongPressGesture(minimumDuration: 0.45) { openTopBarCustomizer(.timer) }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("倒计时")

        case .grid:
            iconChip(icon: "grid", text: nil, on: gridEnabled, tint: .yellow)
                .onTapGesture {
                    PLHaptics.impact(.light)
                    gridEnabled.toggle()
                    showHUD(gridEnabled ? "分割线 · \(gridStyle.title)" : "分割线 关", autoHide: true)
                }
                .onLongPressGesture(minimumDuration: 0.45) { openTopBarCustomizer(.grid) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("构图分割线")

        case .level:
            iconChip(icon: "level", text: nil, on: showLevel, tint: .yellow)
                .onTapGesture {
                    PLHaptics.impact(.light)
                    showLevel.toggle()
                    showHUD(showLevel ? "水平仪 开" : "水平仪 关", autoHide: true)
                }
                .onLongPressGesture(minimumDuration: 0.45) { openTopBarCustomizer(.level) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("水平仪")

        case .watermark:
            iconChip(icon: "text.below.photo", text: nil, on: dev.watermarkEnabled, tint: .yellow)
                .onTapGesture {
                    PLHaptics.impact(.light)
                    dev.watermark = !dev.watermarkEnabled
                    showHUD(dev.watermarkEnabled ? "照片水印 开" : "照片水印 关", autoHide: true)
                }
                .onLongPressGesture(minimumDuration: 0.45) { openTopBarCustomizer(.watermark) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("照片水印")
        }
    }

    /// Flat text chip: filled when on, outlined when off. No glass.
    private func chip(_ t: String, on: Bool, tint: Color, strike: Bool = false) -> some View {
        Text(t)
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .strikethrough(strike, color: .white.opacity(0.6))
            .foregroundStyle(on ? .black : .white.opacity(0.85))
            .padding(.horizontal, 9).frame(height: 24)
            .background { if on { Capsule().fill(tint) } else { Capsule().stroke(.white.opacity(0.35), lineWidth: 1) } }
    }

    private func iconChip(icon: String, text: String?, on: Bool, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .bold))
                .rotationEffect(.degrees(cam.uiRotation))
            if let text {
                Text(text).font(.system(size: 11, weight: .bold, design: .rounded))
            }
        }
        .foregroundStyle(on ? .black : .white.opacity(0.85))
        .padding(.horizontal, text == nil ? 8 : 9).frame(height: 24)
        .background { if on { Capsule().fill(tint) } else { Capsule().stroke(.white.opacity(0.35), lineWidth: 1) } }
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

    private func executeCaptureNow() {
        guard !cam.busy else { return }
        withAnimation(.easeOut(duration: 0.06)) { blink = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { withAnimation { blink = false } }
        cam.develop = dev
        cam.capture()
    }

    private func triggerCapture() {
        if countdownRemaining != nil {
            countdownTask?.cancel()
            countdownTask = nil
            countdownRemaining = nil
            PLHaptics.impact(.light)
            return
        }
        guard !cam.busy else { return }
        guard timerSeconds > 0 else { executeCaptureNow(); return }
        countdownTask?.cancel()
        countdownRemaining = timerSeconds
        countdownTask = Task { @MainActor in
            var remaining = timerSeconds
            while remaining > 0 {
                countdownRemaining = remaining
                PLHaptics.impact(.light)
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                remaining -= 1
            }
            countdownRemaining = nil
            countdownTask = nil
            executeCaptureNow()
        }
    }

    // The Metal surface and focus coordinates stay in the uncropped camera
    // frame. Only the centered viewport and its composition guides resize.
    private var sensorPreview: some View {
        PreviewSurface(
            preview: preview,
            captureEnabled: !gallery && !sheet && !styles && !customizeTopBar,
            onTap: { p, size in
                focusPoint = p
                if !evFromDial && abs(cam.ev) > 0.001 { cam.ev = 0 }
                if !wbFromDial && !wbLocked && cam.kelvin != nil { cam.kelvin = nil }
                cam.focus(at: devicePoint(p, in: size))
                if focusLocked { showHUD("对焦已锁定", autoHide: true) }
                scheduleFocusDismiss(delay: 3.0)
            },
            onCapture: { triggerCapture() }
        )
        .aspectRatio(cam.lens.isFront ? cam.frontFrame.ratio : 3.0 / 4.0, contentMode: .fill)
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
    }

    private var viewfinder: some View {
        ZStack {
            Color.black
            Color.clear.allowsHitTesting(false)
                .aspectRatio(cam.viewfinderAspect, contentMode: .fit)
                .background { sensorPreview }
                .clipped()
                .contentShape(Rectangle())
                .overlay {
                    if gridEnabled {
                        CompositionGridOverlay(mode: gridStyle)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if showLevel {
                        LevelMeterOverlay(
                            angle: cam.levelAngle,
                            isFlat: cam.levelFlat,
                            ballX: cam.levelBallX,
                            ballY: cam.levelBallY,
                            heading: cam.compassHeading,
                            hasCompass: cam.hasCompass,
                            threshold: levelTolerance,
                            ballSensitivity: levelBallSensitivity
                        )
                        .rotationEffect(.degrees(cam.levelFlat ? 0 : cam.uiRotation))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }
                }
                .overlay {
                    if showGrayRing {
                        GrayReferenceRingOverlay()
                            .allowsHitTesting(false)
                            .transition(.scale(scale: 0.88).combined(with: .opacity))
                    }
                }
                .overlay {
                    if let sec = countdownRemaining {
                        Text("\(sec)")
                            .font(.system(size: 88, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.55), radius: 12)
                            .rotationEffect(.degrees(cam.uiRotation))
                            .id(sec)
                            .transition(.scale(scale: 1.35).combined(with: .opacity))
                            .allowsHitTesting(false)
                    }
                }
                .overlay { if blink { Color.black } }
                .animation(.smooth(duration: 0.2), value: cam.viewfinderAspect)
        }
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .layoutPriority(1)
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
        .overlay(alignment: .bottom) {
            zoomControl
                .padding(.bottom, 12)
                .opacity(cam.controlsFullscreen ? 0 : 1)
        }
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
                    guard v.magnification > 1.22 || v.magnification < 0.82,
                          let next = cam.lens.adjacent(in: cam.rearLenses, closer: v.magnification > 1) else { return }
                    pinchApplied = true
                    PLHaptics.impact(.light)
                    cam.select(next)
                }
                .onEnded { _ in pinchApplied = false }
        )
    }

    /// The ordinary TrueDepth front camera has no square-sensor framing controls.
    @ViewBuilder private var zoomControl: some View {
        if cam.lens != .frontFallback { zoomPicker }
    }

    private var zoomPicker: some View {
        HStack(spacing: 4) {
            if cam.lens.isFront {
                zoomDot(selected: cam.frontFrame == .portrait) { if cam.frontFrame != .portrait { cam.toggleFrontFrame() } } label: {
                    Image(systemName: "rectangle.portrait").font(.system(size: 12, weight: .semibold))
                }
                zoomDot(selected: cam.frontFrame == .landscape) { if cam.frontFrame != .landscape { cam.toggleFrontFrame() } } label: {
                    Image(systemName: "rectangle").font(.system(size: 12, weight: .semibold))
                }
            } else {
                ForEach(cam.rearLenses) { l in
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
                        if let target = cam.lens.adjacent(in: cam.rearLenses, closer: goRight) {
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

    // MARK: Bottom (Island Layout): centered shutter when idle, smoothly gliding up to reveal compact dial when a parameter is open, parameter row aligned with bottom hardware corners

    private var islandBottom: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Spacer(minLength: 6)
                shutterRowWithSwipe
                Spacer(minLength: 6)
                if let p = param {
                    dialBar(p)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    Spacer(minLength: 4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(response: 0.30, dampingFraction: 0.86), value: param)
            paramRow(horizontalPadding: 28)
                .padding(.bottom, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Bottom (Classic Layout): scope/dial tray above parameter row and shutter row with balanced breathing room

    private var classicBottom: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8)
            classicDialArea.frame(height: 64)
            Spacer(minLength: 8)
            paramRow(horizontalPadding: 17)
            Spacer(minLength: 8)
            shutterRowWithSwipe
        }
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var classicDialArea: some View {
        if let p = param {
            dialBar(p)
                .transition(.opacity)
        } else {
            HStack(spacing: 10) {
                if !bins.isEmpty {
                    scopeGraph(height: 40, labelSize: 8)
                        .frame(width: 124)
                }
                Spacer(minLength: 4)
                HStack(spacing: 10) {
                    LiveClockColumn(size: 11, spacing: 4)
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("ISO " + paramValue(.iso) + " " + paramValue(.shutter) + " s")
                        Text(paramValue(.wb) + " EV " + paramValue(.ev)).foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 20)
        }
    }

    private var shutterRowWithSwipe: some View {
        shutterRow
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

    private var effectiveFocusPeaking: Bool {
        if let m = manualFocusPeaking { return m }
        return autoFocusPeakingOnMF && cam.focus != nil && !focusLocked
    }

    private func syncPreviewOverlays() {
        preview.setOverlays(focusPeaking: effectiveFocusPeaking, highlightZebra: highlightPreviewEnabled)
    }

    private func dialBar(_ p: Param) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Text(paramTitle(p)).font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
                if p == .wb {
                    Text(wbHeaderValue)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isManual(p) ? .yellow : .white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                } else {
                    Text(paramValue(p)).font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isManual(p) ? .yellow : .white)
                }
                Spacer(minLength: 4)
                if p == .nr && dev.adaptive {
                    Text("自动 · ISO " + paramValue(.iso) + " → " + String(Int((dev.noise(iso: cam.liveISO) * 100).rounded())))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                if p == .wb {
                    Button {
                        PLHaptics.selection()
                        withAnimation(.snappy(duration: 0.2)) { showGrayRing.toggle() }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "circle.grid.cross")
                            Text("灰环")
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(showGrayRing ? .black : .white.opacity(0.85))
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(Capsule().fill(showGrayRing ? Color.yellow : Color.white.opacity(0.14)))
                    }
                    Button {
                        PLHaptics.impact(.light)
                        if wbLocked {
                            wbLocked = false
                            wbFromDial = false
                            wbPreset = .auto
                            cam.kelvin = nil
                            cam.tint = 0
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
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(wbLocked ? .black : .yellow)
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(Capsule().fill(wbLocked ? Color.yellow : Color.yellow.opacity(0.16)))
                    }
                }
                if p == .focus {
                    let peakOn = effectiveFocusPeaking
                    Button {
                        PLHaptics.selection()
                        manualFocusPeaking = !peakOn
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: peakOn ? "viewfinder.circle.fill" : "viewfinder.circle")
                            Text("峰值")
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(peakOn ? .black : .white.opacity(0.85))
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(Capsule().fill(peakOn ? Color.red.opacity(0.92) : Color.white.opacity(0.14)))
                    }
                    Button {
                        PLHaptics.impact(.light)
                        if focusLocked {
                            focusLocked = false
                            cam.focus = nil
                        } else {
                            cam.focus = cam.focus ?? cam.liveFocus
                            focusLocked = true
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: focusLocked ? "lock.fill" : "lock.open")
                            Text(focusLocked ? "已锁" : "锁定")
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(focusLocked ? .black : .yellow)
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(Capsule().fill(focusLocked ? Color.yellow : Color.yellow.opacity(0.16)))
                    }
                }
                Button(p.isDevelop ? "重置" : "自动") { setAuto(p) }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isManual(p) ? .yellow : .white.opacity(0.35))
                    .disabled(!isManual(p))
            }
            .frame(height: 20)
            .padding(.horizontal, 18)

            if p == .wb {
                wbThreeDialBar
            } else {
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
        }
    }

    private var wbHeaderValue: String {
        let k = Int(((cam.kelvin ?? cam.liveKelvin) / 100).rounded()) * 100
        let t = Int((cam.kelvin != nil ? cam.tint : cam.liveTint).rounded())
        let presetTag = wbPreset == .auto ? "" : "\(wbPreset.title) · "
        return "\(presetTag)\(k)K \(t >= 0 ? "+\(t)" : "\(t)")"
    }

    /// 3-segment elastic WB dial bar: [Preset Dial] | [Blue↔Amber Temp Dial] | [Green↔Magenta Tint Dial].
    /// Tapping or dragging any segment smoothly expands it while compressing the other two.
    private var wbThreeDialBar: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 6
            let usable = max(120, geo.size.width - 24 - spacing * 2)
            let wPreset: CGFloat = usable * (wbFocusDial == .preset ? 0.50 : (wbFocusDial == .temp ? 0.22 : 0.20))
            let wTemp: CGFloat   = usable * (wbFocusDial == .temp   ? 0.56 : 0.30)
            let wTint: CGFloat   = usable * (wbFocusDial == .tint   ? 0.50 : (wbFocusDial == .temp ? 0.22 : 0.20))

            HStack(spacing: spacing) {
                // 1. Left: WB Preset dial
                let presetSpec = DialSpec(steps: WBPreset.allCases.count - 1, major: 1) { WBPreset(rawValue: $0)?.title ?? "" }
                ZStack(alignment: .topLeading) {
                    DialRuler(
                        spec: presetSpec,
                        tick: wbPreset.rawValue,
                        active: wbPreset != .auto,
                        tickSpacing: wbFocusDial == .preset ? 34 : 26,
                        onInteract: {
                            if wbFocusDial != .preset {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { wbFocusDial = .preset }
                            }
                        }
                    ) { idx in
                        guard let chosen = WBPreset(rawValue: idx) else { return }
                        wbPreset = chosen
                        wbLocked = false
                        wbFromDial = chosen != .auto
                        cam.tint = chosen.tint
                        cam.kelvin = chosen.kelvin
                    }
                    Text("档位")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(wbFocusDial == .preset ? .yellow : .white.opacity(0.45))
                        .padding(.leading, 6).padding(.top, 2)
                }
                .frame(width: wPreset, height: 42)
                .background(Color.white.opacity(wbFocusDial == .preset ? 0.15 : 0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onTapGesture {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { wbFocusDial = .preset }
                }

                // 2. Center: Color Temperature (Blue ↔ Amber)
                ZStack(alignment: .topLeading) {
                    DialRuler(
                        spec: spec(.wb),
                        tick: tick(.wb),
                        active: isManual(.wb),
                        colorStyle: .wbTemp,
                        bridgeKey: Param.wb.rawValue,
                        bridge: dialBridge,
                        onInteract: {
                            if wbFocusDial != .temp {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { wbFocusDial = .temp }
                            }
                        }
                    ) { t in
                        wbPreset = .auto
                        setTick(.wb, t)
                    }
                    Text("色温")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(wbFocusDial == .temp ? .yellow : .white.opacity(0.45))
                        .padding(.leading, 6).padding(.top, 2)
                }
                .frame(width: wTemp, height: 42)
                .background(Color.white.opacity(wbFocusDial == .temp ? 0.15 : 0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onTapGesture {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { wbFocusDial = .temp }
                }

                // 3. Right: Tint (Green ↔ Magenta)
                let tintSpec = DialSpec(steps: 100, major: 25, center: 50) { String(format: "%+d", $0 - 50) }
                let curTintTick = Int(((cam.kelvin != nil ? cam.tint : cam.liveTint) + 50).rounded()).clamped(to: 0...100)
                ZStack(alignment: .topLeading) {
                    DialRuler(
                        spec: tintSpec,
                        tick: curTintTick,
                        active: abs(cam.tint) > 0.5 && cam.kelvin != nil,
                        colorStyle: .wbTint,
                        tickSpacing: wbFocusDial == .tint ? 10 : 7,
                        onInteract: {
                            if wbFocusDial != .tint {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { wbFocusDial = .tint }
                            }
                        }
                    ) { t in
                        wbPreset = .auto
                        if cam.kelvin == nil {
                            cam.kelvin = (((cam.liveKelvin) / 100).rounded() * 100).clamped(to: 2500...10000)
                        }
                        cam.tint = Float(t - 50)
                        wbFromDial = true
                    }
                    Text("色调")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(wbFocusDial == .tint ? .yellow : .white.opacity(0.45))
                        .padding(.leading, 6).padding(.top, 2)
                }
                .frame(width: wTint, height: 42)
                .background(Color.white.opacity(wbFocusDial == .tint ? 0.15 : 0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onTapGesture {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { wbFocusDial = .tint }
                }
            }
            .padding(.horizontal, 12)
            .animation(.spring(response: 0.28, dampingFraction: 0.84), value: wbFocusDial)
        }
        .frame(height: 42)
    }

    private func scheduleDialAutoDismiss(for p: Param) {
        dialDismissTask?.cancel()
        dialDismissTask = Task {
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            if cellDragParam == nil && param == p {
                param = nil
            }
        }
    }

    private func paramRow(horizontalPadding: CGFloat) -> some View {
        HStack(spacing: 2) {
            if cam.pipeline.isRAW {
                Button {
                    dialDismissTask?.cancel()
                    param = nil
                    editing.toggle()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: editing ? "slider.horizontal.3" : "camera")
                        Text(editing ? "冲洗" : "拍摄").font(.caption.bold())
                    }
                    .foregroundStyle(.yellow)
                    .frame(width: 46, height: 46)
                    .glassEffect(.regular.tint(.yellow.opacity(0.22)).interactive(), in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(editing ? "切换至拍摄参数" : "切换至冲洗参数")
                .accessibilityIdentifier("parameterGroup")
            }
            ForEach(editing ? Param.develop : Param.capture) { p in
                paramCell(p).accessibilityIdentifier("param-" + p.rawValue)
            }
        }.padding(.horizontal, horizontalPadding)
    }

    private func paramShortLabel(_ p: Param) -> String {
        guard p == .focus else { return p.short }
        if focusLocked { return "AF-L" }
        return cam.focus != nil ? "MF" : "AF"
    }

    private func paramCell(_ p: Param) -> some View {
        let sel = param == p, manual = isManual(p)
        return VStack(spacing: 3) {
            HStack(spacing: 2) {
                Text(paramShortLabel(p)).font(.system(size: 13, weight: .semibold))
                if (p == .wb && wbLocked) || (p == .focus && focusLocked) {
                    Image(systemName: "lock.fill").font(.system(size: 8, weight: .bold))
                }
            }
            Text(paramValue(p)).font(.system(size: 12, weight: .regular, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .foregroundStyle(sel || manual ? .yellow : .white)
        .opacity(sel || manual ? 1 : 0.8)
        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Capsule())
        .background { if sel { Capsule().fill(.white.opacity(0.14)) } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .onTapGesture(count: 2) {
            dialDismissTask?.cancel()
            guard isManual(p) || (p == .wb && wbLocked) || (p == .focus && focusLocked) else { return }
            PLHaptics.impact(.light)
            setAuto(p)
            showHUD("\(paramShortLabel(p)) 已恢复自动", autoHide: true)
        }
        .onTapGesture(count: 1) {
            dialDismissTask?.cancel()
            param = sel ? nil : p
        }
        .highPriorityGesture(
            DragGesture(minimumDistance: 6)
                .onChanged { v in
                    guard cellDragParam == p || abs(v.translation.width) >= abs(v.translation.height) * 0.8 else { return }
                    dialDismissTask?.cancel()
                    if cellDragParam != p {
                        if p == .wb { wbFocusDial = .temp }
                        cellDragParam = p
                        cellDragStartTick = tick(p)
                        if param != p { param = p }
                    }
                    dialBridge.dragChanged(key: p.rawValue, tx: v.translation.width, startTick: cellDragStartTick)
                }
                .onEnded { v in
                    guard cellDragParam == p else { return }
                    cellDragParam = nil
                    dialBridge.dragEnded(key: p.rawValue, velocity: v.velocity.width) {
                        scheduleDialAutoDismiss(for: p)
                    }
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
                Group {
                    if let t = cam.lastThumb {
                        Image(uiImage: t)
                            .resizable()
                            .scaledToFill()
                            .rotationEffect(.degrees(cam.uiRotation))
                            .frame(width: 38, height: 38)
                            .clipShape(Circle())
                    } else {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .rotationEffect(.degrees(cam.uiRotation))
                    }
                }
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: .circle)
                .overlay(alignment: .topTrailing) {
                    if cam.pendingJobs > 0 {
                        Text("\(cam.pendingJobs)")
                            .font(.system(size: 9, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.black)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(Color.yellow, in: Circle())
                            .offset(x: 3, y: -3)
                    }
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .matchedTransitionSource(id: "library", in: galleryZoom)
            .accessibilityLabel("照片与冲洗").accessibilityIdentifier("library")

            Spacer()

            Button { sheet = true } label: {
                RoundControl(rotation: cam.uiRotation) { Image(systemName: "gearshape") }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("设置").accessibilityIdentifier("settings")

            Spacer()

            Button { triggerCapture() } label: {
                ShutterButtonFace(style: shutterStyle, busy: cam.busy, countdown: countdownRemaining)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("快门").accessibilityIdentifier("shutter").disabled(cam.busy)

            Spacer()

            Button { styles = true } label: {
                RoundControl(accent: styled, rotation: cam.uiRotation) { Image(systemName: styled ? "cube.fill" : "cube") }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dev.look.label).accessibilityIdentifier("styles")

            Spacer()

            Button {
                PLHaptics.impact(.light)
                flipTurns += 1
                cam.flipCamera()
            } label: {
                RoundControl(rotation: cam.uiRotation) {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .symbolEffect(.rotate.byLayer, value: flipTurns)
                }
            }
            .buttonStyle(.plain)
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
        case .focus:
            focusLocked = false
            cam.focus = Float(t) / 50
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
        case .focus: cam.focus != nil || focusLocked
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
        case .wb: cam.kelvin = nil; cam.tint = 0; wbPreset = .auto; wbFromDial = false; wbLocked = false
        case .focus: cam.focus = nil; focusLocked = false; manualFocusPeaking = nil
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
        case .ev: "曝光补偿"; case .iso: "感光度"; case .shutter: "快门"; case .wb: "白平衡"
        case .focus: focusLocked ? "对焦已锁" : (cam.focus != nil ? "手动对焦" : "自动对焦")
        case .exposure: "RAW 曝光"; case .saturation: "RAW 饱和度"; case .contrast: "RAW 对比度"; case .nr: "RAW 降噪"; case .sharp: "RAW 锐化"; case .grain: "颗粒"
        }
    }

    private func paramValue(_ p: Param) -> String {
        switch p {
        case .ev: String(format: "%+.1f", cam.iso != nil && cam.shutter != nil ? cam.liveMeterEV : cam.ev)
        case .iso: "\(Int((cam.iso ?? cam.liveISO).rounded()))"
        case .shutter: shutterText(cam.shutter ?? cam.liveShutter)
        case .wb: "\(Int(((cam.kelvin ?? cam.liveKelvin) / 100).rounded()) * 100)K"
        case .focus: String(format: "%.2f", cam.focus ?? cam.liveFocus)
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
    var rotation: Double = 0
    @ViewBuilder var label: () -> Label
    var body: some View {
        label()
            .font(.system(size: size >= 40 ? 17 : 15, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(accent ? Color.yellow : .white)
            .rotationEffect(.degrees(rotation))
            .frame(width: 44, height: 44)
            .glassEffect(
                accent ? .regular.tint(.yellow.opacity(0.28)).interactive() : .regular.interactive(),
                in: .circle
            )
            .contentShape(Circle())
    }
}

/// Pure white shutter core surrounded by a translucent Liquid Glass halo ring, in 4 selectable styles.
struct ShutterButtonFace: View {
    let style: ShutterStyle
    var busy = false
    var countdown: Int? = nil
    var scale: CGFloat = 1

    var body: some View {
        ZStack {
            // Style-specific outer rim detailing
            switch style {
            case .classicGlass:
                Circle()
                    .strokeBorder(.white.opacity(0.35), lineWidth: 1)
                    .frame(width: 74, height: 74)
            case .leicaAmber:
                Circle()
                    .strokeBorder(Color.yellow.opacity(0.6), lineWidth: 1.4)
                    .frame(width: 74, height: 74)
            case .minimalDial:
                Canvas { ctx, size in
                    let c = CGPoint(x: size.width / 2, y: size.height / 2)
                    let rOuter: CGFloat = 35.5, rInner: CGFloat = 31.5
                    for i in 0..<12 {
                        let a = Double(i) * .pi / 6
                        var p = Path()
                        p.move(to: CGPoint(x: c.x + CGFloat(cos(a)) * rInner, y: c.y + CGFloat(sin(a)) * rInner))
                        p.addLine(to: CGPoint(x: c.x + CGFloat(cos(a)) * rOuter, y: c.y + CGFloat(sin(a)) * rOuter))
                        ctx.stroke(p, with: .color(.white.opacity(i % 3 == 0 ? 0.8 : 0.35)), lineWidth: i % 3 == 0 ? 1.4 : 0.9)
                    }
                }
                .frame(width: 74, height: 74)
            case .cinemaRed:
                Circle()
                    .strokeBorder(.white.opacity(0.3), lineWidth: 1)
                    .frame(width: 74, height: 74)
            }

            // Crisp pure-white inner shutter disc
            Circle()
                .fill(.white)
                .frame(width: style == .minimalDial ? 54 : 56, height: style == .minimalDial ? 54 : 56)

            // Optional center accent
            if countdown != nil {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.red)
                    .frame(width: 22, height: 22)
            } else if busy {
                ProgressView().tint(.black)
            } else {
                switch style {
                case .classicGlass, .minimalDial:
                    EmptyView()
                case .leicaAmber:
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 10, height: 10)
                case .cinemaRed:
                    Circle()
                        .fill(Color(red: 0.92, green: 0.24, blue: 0.20))
                        .frame(width: 22, height: 22)
                }
            }
        }
        .frame(width: 74, height: 74)
        .glassEffect(outerGlass, in: .circle)
        .scaleEffect(scale)
        .contentShape(Circle())
    }

    private var outerGlass: Glass {
        switch style {
        case .leicaAmber: .regular.tint(.yellow.opacity(0.16)).interactive()
        case .cinemaRed: .regular.tint(.red.opacity(0.12)).interactive()
        case .classicGlass, .minimalDial: .regular.interactive()
        }
    }
}

struct LiveClockColumn: View {
    var size: CGFloat = 10
    var spacing: CGFloat = 2

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yy.MM.dd"
        return f
    }()
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            VStack(alignment: .trailing, spacing: spacing) {
                Text(Self.dateFmt.string(from: context.date))
                    .foregroundStyle(.white.opacity(0.55))
                Text(Self.timeFmt.string(from: context.date))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .font(.system(size: size, weight: .medium, design: .monospaced))
            .monospacedDigit()
        }
    }
}

struct CompositionGridOverlay: View {
    let mode: GridMode

    var body: some View {
        Canvas { ctx, size in
            var path = Path()
            switch mode {
            case .thirds, .golden:
                let fracs: [CGFloat] = mode == .golden ? [0.382, 0.618] : [1.0 / 3.0, 2.0 / 3.0]
                for f in fracs {
                    let x = size.width * f
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    let y = size.height * f
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
            case .diagonal:
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                path.move(to: CGPoint(x: size.width, y: 0))
                path.addLine(to: CGPoint(x: 0, y: size.height))
            case .crosshair:
                let mx = size.width / 2, my = size.height / 2
                path.move(to: CGPoint(x: mx, y: 0))
                path.addLine(to: CGPoint(x: mx, y: size.height))
                path.move(to: CGPoint(x: 0, y: my))
                path.addLine(to: CGPoint(x: size.width, y: my))
            }
            ctx.stroke(path, with: .color(.black.opacity(0.25)), lineWidth: 1.4)
            ctx.stroke(path, with: .color(.white.opacity(0.42)), lineWidth: 0.65)
        }
    }
}

enum WBFocusDial { case preset, temp, tint }

/// Borderless, directly-adjacent 4-patch neutral Gray Reference Ring overlay for judging WB color cast.
struct GrayReferenceRingOverlay: View {
    private let grays: [Double] = [0.18, 0.42, 0.68, 0.90]

    var body: some View {
        Canvas { ctx, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let r: CGFloat = 68
            let strokeW: CGFloat = 24
            for i in 0..<4 {
                let start = Angle.degrees(Double(i) * 90 - 90)
                let end = Angle.degrees(Double(i + 1) * 90 - 90)
                var arc = Path()
                arc.addArc(center: center, radius: r, startAngle: start, endAngle: end, clockwise: false)
                ctx.stroke(arc, with: .color(Color(white: grays[i])), style: StrokeStyle(lineWidth: strokeW, lineCap: .butt))
            }
        }
        .frame(width: 170, height: 170)
    }
}

struct LevelMeterOverlay: View {
    let angle: Double
    var isFlat: Bool = false
    var ballX: Double = 0
    var ballY: Double = 0
    var heading: Double = 0
    var hasCompass: Bool = false
    var threshold: Double = 1.2
    var ballSensitivity: Double = 1.8

    private var barAligned: Bool { abs(angle) < threshold }
    private var flatTiltDeg: Double { asin(min(1, hypot(ballX, ballY))) * 180 / .pi }
    private var ballAligned: Bool { flatTiltDeg < max(1.0, threshold * (2.2 / max(0.8, ballSensitivity))) }

    var body: some View {
        if isFlat {
            // Overhead / Upward 2D Eccentric Ball Spirit Level + Outer Magnetic North (N) embedded in the ring gap
            let outerR: CGFloat = 48
            let maxOffset: CGFloat = outerR - 11
            // Limit radial travel, preserving direction even at maximum sensitivity.
            let gain = 1.4 * ballSensitivity
            let scale = gain / max(1, hypot(ballX, ballY) * gain)
            let dx = CGFloat(ballX * scale) * maxOffset
            let dy = CGFloat(-ballY * scale) * maxOffset
            ZStack {
                // Outer ring with clean gap on both sides of 'N' when compass is active, rotating together at -heading
                ZStack {
                    Canvas { ctx, size in
                        let c = CGPoint(x: size.width / 2, y: size.height / 2)
                        var arc = Path()
                        if hasCompass {
                            // Leave a 28-degree gap centered at top (-90°), so 'N' sits cleanly inside the line
                            arc.addArc(center: c, radius: outerR, startAngle: .degrees(-90 + 14), endAngle: .degrees(270 - 14), clockwise: false)
                        } else {
                            arc.addArc(center: c, radius: outerR, startAngle: .degrees(0), endAngle: .degrees(360), clockwise: false)
                        }
                        ctx.stroke(arc, with: .color(ballAligned ? Color.yellow.opacity(0.85) : Color.white.opacity(0.55)),
                                   style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    }
                    .frame(width: outerR * 2 + 24, height: outerR * 2 + 24)

                    if hasCompass {
                        Text("N")
                            .font(.system(size: 11, weight: .black, design: .rounded))
                            .foregroundStyle(Color(red: 1.0, green: 0.28, blue: 0.24))
                            .shadow(color: .black.opacity(0.85), radius: 2)
                            .offset(y: -outerR)
                    }
                }
                .rotationEffect(.degrees(-heading))

                // Inner target ring + center crosshair
                Circle()
                    .strokeBorder(ballAligned ? Color.yellow : Color.white.opacity(0.55), lineWidth: 1.2)
                    .frame(width: 22, height: 22)
                Path { p in
                    p.move(to: CGPoint(x: outerR - 5, y: outerR)); p.addLine(to: CGPoint(x: outerR + 5, y: outerR))
                    p.move(to: CGPoint(x: outerR, y: outerR - 5)); p.addLine(to: CGPoint(x: outerR, y: outerR + 5))
                }
                .stroke(ballAligned ? Color.yellow : Color.white.opacity(0.45), lineWidth: 0.9)
                .frame(width: outerR * 2, height: outerR * 2)

                // Moving Eccentric Ball
                Circle()
                    .fill(ballAligned ? Color.yellow : Color.white.opacity(0.92))
                    .frame(width: 14, height: 14)
                    .shadow(color: (ballAligned ? Color.yellow : Color.black).opacity(0.65), radius: 3)
                    .offset(x: dx, y: dy)
                    .animation(.interactiveSpring(response: 0.14, dampingFraction: 0.85), value: dx)
                    .animation(.interactiveSpring(response: 0.14, dampingFraction: 0.85), value: dy)
            }
            .shadow(color: .black.opacity(0.55), radius: 3)
        } else {
            ZStack {
                // Fixed horizontal reference ticks on left & right
                HStack(spacing: 78) {
                    Capsule().fill(barAligned ? Color.yellow : Color.white.opacity(0.55)).frame(width: 14, height: 1.5)
                    Capsule().fill(barAligned ? Color.yellow : Color.white.opacity(0.55)).frame(width: 14, height: 1.5)
                }
                // Live rotating center bar
                Capsule()
                    .fill(barAligned ? Color.yellow : Color.white.opacity(0.9))
                    .frame(width: barAligned ? 78 : 66, height: barAligned ? 2 : 1.5)
                    .rotationEffect(.degrees(-angle))
                    .animation(.interactiveSpring(response: 0.16, dampingFraction: 0.88), value: angle)
            }
            .shadow(color: .black.opacity(0.55), radius: 2)
        }
    }
}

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
                ToolbarItem(placement: .cancellationAction) {
                    Button("恢复默认") {
                        PLHaptics.impact(.light)
                        withAnimation(.snappy(duration: 0.24)) {
                            allOrder = TopBarItem.defaultItems
                            enabledSet = Set(TopBarItem.defaultItems)
                            syncLiveTopBar()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.fontWeight(.semibold)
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
        // Full-width crisp preview matching the exact proportions of Developer.applyWatermark
        let previewW: CGFloat = aspectRatio >= 1 ? 300 : 216
        let previewPhotoH: CGFloat = (previewW / aspectRatio).rounded()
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
