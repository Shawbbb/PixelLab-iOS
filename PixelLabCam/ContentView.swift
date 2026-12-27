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
    @State private var scopeState = ScopeState()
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
            Developer.isInBackground = (v == .background)
            if v != .active { cancelCountdown() }
            #if !APP_EXTENSION
            UIApplication.shared.isIdleTimerDisabled = v == .active && !gallery
            if v == .active {
                Task { await importLockedCaptures() }
                cam.resumeDeferredDevelops()
            }
            #endif
        }
        .onChange(of: gallery) { _, open in
            if open { cancelCountdown() }
            #if !APP_EXTENSION
            UIApplication.shared.isIdleTimerDisabled = !open && phase == .active
            #endif
            cam.setSessionPaused(open, preview: preview)
            cam.uiPaused = sheet || open || styles || customizeTopBar || shouldShowOnboarding
        }
        .onChange(of: sheet) { _, open in
            if open { cancelCountdown() }
            cam.uiPaused = open || gallery || styles || customizeTopBar || shouldShowOnboarding
        }
        .onChange(of: styles) { _, open in
            if open { cancelCountdown() }
            cam.uiPaused = sheet || gallery || open || customizeTopBar || shouldShowOnboarding
        }
        .onChange(of: customizeTopBar) { _, open in
            if open { cancelCountdown() }
            cam.uiPaused = sheet || gallery || styles || open || shouldShowOnboarding
        }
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
        .onChange(of: showLevel) { _, v in cam.levelEnabled = v; pushAppContext() }
        .onChange(of: levelTolerance) { _, _ in pushAppContext() }
        .onChange(of: levelHaptics) { _, _ in pushAppContext() }
        .onChange(of: timerSeconds) { _, _ in pushAppContext() }
        .onChange(of: showWaveform) { _, v in preview.setScopeVisible(true, waveform: v); pushAppContext() }
        .onChange(of: topBarItemsRaw) { _, _ in pushAppContext() }
        .onChange(of: topBarOrderRaw) { _, _ in pushAppContext() }
        .onChange(of: cam.stack) { _, value in savedStack = value; pushAppContext() }
        .onChange(of: cam.mirrorFront) { _, value in savedMirrorFront = value; pushAppContext() }
        .onChange(of: hapticsEnabled) { _, value in cam.applyHaptics(value); pushAppContext() }
        .onChange(of: cameraControlSliders) { _, value in cam.cameraControlSliders = value; pushAppContext() }
        .onChange(of: uiLayout) { _, _ in pushAppContext() }
        .onChange(of: shutterStyle) { _, _ in pushAppContext() }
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
            cam.levelEnabled = showLevel
            cam.levelBallTriggerAngle = levelBallTriggerAngle
            preview.setScopeVisible(true, waveform: showWaveform)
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
        cam.onDeviceChange = { [weak preview] d in preview?.updateConnection(device: d) }
        cam.onLookChange = { look in dev.look = look }
        if !cam.session.outputs.contains(preview.output) { preview.attach(to: cam.session) }
        preview.onScope = { [scopeState, weak cam] v, histogram, waveform in
            Task { @MainActor in
                guard let cam, !sheet && !gallery && !styles && !customizeTopBar else { return }
                if abs(cam.liveClip - v) > 0.0005 {
                    cam.liveClip = v
                    scopeState.clip = v
                }
                if !histogram.isEmpty {
                    scopeState.bins = histogram
                    if let waveform { scopeState.wave = waveform }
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

    private var islandBar: some View {
        HStack(spacing: 0) {
            // Left ear of Dynamic Island: isolated @Observable live histogram / waveform
            LiveScopeView(scope: scopeState, showWaveform: $showWaveform, height: 28, labelSize: 7)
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

    private func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownRemaining = nil
    }

    // The Metal surface and focus coordinates stay in the uncropped camera
    // frame. Only the centered viewport and its composition guides resize.
    private var sensorPreview: some View {
        PreviewSurface(
            preview: preview,
            captureEnabled: !gallery && !sheet && !styles && !customizeTopBar && !shouldShowOnboarding,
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
                        LiveLevelOverlayView(
                            motion: cam.motionState,
                            threshold: levelTolerance,
                            ballSensitivity: levelBallSensitivity,
                            haptics: levelHaptics
                        )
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
                        if abs(next - cam.ev) >= 0.05 {
                            evFromDial = false
                            cam.ev = next
                        }
                        showHUD(String(format: "EV %+.1f", cam.ev))
                    case .wb:
                        guard !wbLocked else {
                            showHUD("白平衡已锁定", autoHide: true)
                            break
                        }
                        let delta = Float(localRight) * 10
                        let next = (((dragStartKelvin + delta) / 100).rounded() * 100).clamped(to: 2500...10000)
                        if cam.kelvin != next {
                            wbFromDial = false
                            wbPreset = .auto
                            cam.kelvin = next
                        }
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
                LiveScopeView(scope: scopeState, showWaveform: $showWaveform, height: 40, labelSize: 8)
                    .frame(width: 124)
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
            return DialSpec(steps: max(0, t.count - 1), major: 6, majorOffset: anchor) { t.indices.contains($0) ? "\(Int(t[$0]))" : "" }
        case .shutter:
            let t = shutterTable
            let anchor = Stops.nearest(t, 1.0 / 125) % 6
            return DialSpec(steps: max(0, t.count - 1), major: 6, majorOffset: anchor) { t.indices.contains($0) ? shutterText(t[$0]) : "" }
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
