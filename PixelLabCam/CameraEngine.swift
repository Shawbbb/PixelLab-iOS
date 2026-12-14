@preconcurrency import AVFoundation
import CoreImage
import CoreMotion
import UIKit

@MainActor
final class CameraEngine: NSObject, ObservableObject {
    static weak var current: CameraEngine?
    @Published var lens: Lens = .back1x
    @Published var frontLens: Lens = .front
    @Published private(set) var rearLenses = Lens.back
    private var previousRear = Lens.back1x
    @Published var pipeline: Pipeline = .raw {
        didSet { if device != nil { setZoom(pipeline.hardwareZoom(lens)) } }
    }
    @Published var available: Set<Pipeline> = []
    @Published var frontFrame: FrontFrame = .portrait
    @Published var photoAspect: PhotoAspect = .ratio3x2
    @Published var nativeFrontFrame = false     // device supports dynamic aspect ratio
    @Published var stack: StackMode = .auto
    @Published var maxBracket = 0
    @Published var mirrorFront = false
    /// True only during active hardware exposure/readout (~100–250ms), never blocks burst shooting during background develop.
    @Published var busy = false
    /// Number of captured shots currently queued/developing in the low-priority background pipeline.
    @Published var pendingJobs = 0
    @Published var controlsFullscreen = false
    @Published var lastThumb: UIImage?
    @Published var toast: String?
    @Published var uiRotation: Double = 0
    @Published var levelAngle: Double = 0
    @Published var levelFlat = false
    /// Gravity X/Y components when flat (overhead / upward), used for 2D eccentric ball spirit level.
    @Published var levelBallX: Double = 0
    @Published var levelBallY: Double = 0
    /// Magnetic North heading angle (degrees, 0 = top of device points North) for the outer level ring.
    @Published var compassHeading: Double = 0
    @Published var hasCompass = false
    /// Tilt angle from flat (degrees) within which the eccentric ball spirit level activates (smaller = harder to trigger).
    var levelBallTriggerAngle: Double = 18.0
    @Published var flashMode: FlashMode = .off

    // Exposure / WB / focus. nil = auto.
    @Published var iso: Float? { didSet { applyExposure() } }
    @Published var shutter: Double? { didSet { applyExposure() } }
    @Published var ev: Float = 0 { didSet { applyEV() } }
    @Published var kelvin: Float? { didSet { applyWB() } }
    @Published var tint: Float = 0 { didSet { if kelvin != nil { applyWB() } } }
    @Published var focus: Float? { didSet { applyFocus() } }

    @Published var isoRange: ClosedRange<Float> = 50...3200
    @Published var shutterRange: ClosedRange<Double> = (1.0 / 8000)...(1.0 / 2)
    @Published var evRange: ClosedRange<Float> = -3...3
    @Published var liveISO: Float = 0
    @Published var liveShutter: Double = 0
    @Published var liveKelvin: Float = 5500
    @Published var liveTint: Float = 0
    @Published var liveFocus: Float = 0.5
    @Published var liveClip: Float = 0
    @Published var liveMeterEV: Float = 0
    /// Latest capture latency telemetry in milliseconds (shutterReady = time until next shot allowed).
    @Published var lastCaptureTiming: (frames: Int, shutterReadyMs: Int, deliveredMs: Int)?
    private var lastAutoFollowTime: Date = .distantPast

    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private var input: AVCaptureDeviceInput?
    var device: AVCaptureDevice? { input?.device }
    private(set) var started = false
    private let sessionQueue = DispatchQueue(label: "pixellab.session")
    private var observers: [NSKeyValueObservation] = []
    private var subjectObs: NSObjectProtocol?
    private var readoutTimer: Timer?
    private var inFlight: [Int64: CaptureJob] = [:]
    private let processingQueue = BackgroundDevelopQueue()
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObs: NSKeyValueObservation?
    private var captureAngle: CGFloat = 90
    private let motion = CMMotionManager()
    var develop = DevelopSettings()
    /// Pauses high-frequency @Published sensor/motion updates while modal sheets are open so SwiftUI menus never flicker.
    var uiPaused = false
    var cameraControlSliders = true {
        didSet {
            guard oldValue != cameraControlSliders, let d = device else { return }
            reconfigureControls(for: d, front: lens.isFront)
        }
    }
    var onDeviceChange: ((AVCaptureDevice) -> Void)?
    var onLookChange: ((Look) -> Void)?
    private var zoomControlPicker: AVCaptureIndexPicker?
    private var lookControlPicker: AVCaptureIndexPicker?
    private var evControlSlider: AVCaptureSystemExposureBiasSlider?

    /// Pauses the live AVCaptureSession while browsing the photo gallery / RAW editor to save GPU/battery.
    func setSessionPaused(_ paused: Bool, preview: LivePreview) {
        guard started, !demo else { return }
        sessionQueue.async { [session] in
            if paused {
                if session.isRunning { session.stopRunning() }
            } else if !session.isRunning {
                preview.prepareForSessionRestart()
                session.startRunning()
            }
        }
    }

    /// True when there is no camera (simulator): the UI runs on a demo image with fixed readouts.
    @Published var demo = false

    func start() async {
        Self.current = self
        guard !started else { return }
        started = true
        if AVCaptureDevice.default(for: .video) == nil {
            demo = true
            if CameraModel.is15Pro {
                rearLenses = Lens.rearChoices(ultraWide: true, tele3x: true)
                frontLens = .frontFallback
            }
            available = [.raw, .proRAW, .system, .systemLight]
            liveISO = 400; liveShutter = 1.0 / 60; liveKelvin = 4300; liveFocus = 0.42
            isoRange = 50...6400; shutterRange = (1.0 / 8000)...1; evRange = -2...2
            return
        }
        guard await AVCaptureDevice.requestAccess(for: .video) else { started = false; toast = "没有相机权限，请在设置中允许访问"; return }
        session.automaticallyConfiguresApplicationAudioSession = false
        session.beginConfiguration()
        session.sessionPreset = .photo
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        session.commitConfiguration()
        if AVCaptureDevice.default(Lens.front.type, for: .video, position: .front) == nil { frontLens = .frontFallback }
        // Only advertise physical inputs actually exposed by this device.
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .back
        ).devices.map(\.deviceType)
        rearLenses = Lens.rearChoices(ultraWide: devices.contains(.builtInUltraWideCamera),
                                      tele3x: CameraModel.is15Pro && devices.contains(.builtInTelephotoCamera))
        select(.back1x)
        startMotion()
        applyHaptics(PLHaptics.enabled)
        let s = session
        busy = true
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                s.startRunning()
                continuation.resume()
            }
        }
        busy = false
        if !s.isRunning {
            // In LockedCameraCapture extensions, hardware handoff can take a moment before isRunning flips true.
            try? await Task.sleep(for: .seconds(1.0))
            if !s.isRunning { toast = "相机启动失败" }
        }
    }

    func applyHaptics(_ enabled: Bool) {
        sessionQueue.async {
            let audio = AVAudioSession.sharedInstance()
            try? audio.setCategory(.ambient, options: [.mixWithOthers])
            try? audio.setAllowHapticsAndSystemSoundsDuringRecording(enabled)
            try? audio.setActive(true)
        }
    }

    // MARK: Lens

    func select(_ l: Lens) {
        guard !busy else { return }
        guard l.isFront || rearLenses.contains(l) else { return }
        if l.isFront && !lens.isFront { previousRear = lens }
        if demo { lens = l; return }
        if l.sharesCamera(with: lens), device != nil {
            lens = l
            setZoom(pipeline.hardwareZoom(l))
            syncZoomControl()
            return
        }
        guard let d = AVCaptureDevice.default(l.type, for: .video, position: l.position) else { toast = "\(l.label) 不可用"; return }
        session.beginConfiguration()
        let previous = input
        if let previous { session.removeInput(previous) }
        guard let i = try? AVCaptureDeviceInput(device: d), session.canAddInput(i) else {
            if let previous, session.canAddInput(previous) { session.addInput(previous) }
            session.commitConfiguration()
            toast = "无法切换镜头"
            return
        }
        session.addInput(i)
        input = i
        configureControls(for: d, front: l.isFront)
        session.commitConfiguration()
        lens = l
        syncZoomControl()
        refreshCapabilities()
        observe(d)
        rotation = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
        rotationObs = rotation?.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] rc, _ in
            let a = rc.videoRotationAngleForHorizonLevelCapture
            Task { @MainActor in self?.captureAngle = a }
        }
        setZoom(pipeline.hardwareZoom(l))
        if l.isFront { applyFrontFrame() }
        applyExposure(); applyEV(); applyWB(); applyFocus()
        onDeviceChange?(d)
    }

    func flipCamera() { select(lens.isFront ? previousRear : frontLens) }

    func toggleFrontFrame() {
        guard frontLens != .frontFallback else { return }
        if demo { frontFrame = frontFrame == .portrait ? .landscape : .portrait; return }
        frontFrame = frontFrame == .portrait ? .landscape : .portrait
        applyFrontFrame()
        syncZoomControl()
    }

    // MARK: Camera Control (hardware capture button slide controls)

    private func reconfigureControls(for d: AVCaptureDevice, front: Bool) {
        guard session.supportsControls else { return }
        session.beginConfiguration()
        configureControls(for: d, front: front)
        session.commitConfiguration()
        syncZoomControl()
    }

    private func configureControls(for d: AVCaptureDevice, front: Bool) {
        guard session.supportsControls else { return }
        for c in session.controls { session.removeControl(c) }
        evControlSlider = nil
        zoomControlPicker = nil
        lookControlPicker = nil
        guard cameraControlSliders else {
            controlsFullscreen = false
            return
        }
        session.setControlsDelegate(self, queue: sessionQueue)

        let evSlider = AVCaptureSystemExposureBiasSlider(device: d) { [weak self] bias in
            Task { @MainActor [weak self] in
                guard let self, abs(self.ev - bias) > 0.01 else { return }
                self.ev = bias
            }
        }
        if session.canAddControl(evSlider) { session.addControl(evSlider) }
        evControlSlider = evSlider

        let titles = front ? ["竖向 3:4", "横向 4:3"] : rearLenses.map(\.label)
        let zoomPicker = AVCaptureIndexPicker(front ? "画幅" : "焦段", symbolName: front ? "aspectratio" : "plus.magnifyingglass", localizedIndexTitles: titles)
        zoomPicker.setActionQueue(.main) { [weak self] index in
            guard let self else { return }
            if front {
                let target: FrontFrame = index == 0 ? .portrait : .landscape
                if self.frontFrame != target { self.toggleFrontFrame() }
            } else if self.rearLenses.indices.contains(index) {
                let target = self.rearLenses[index]
                if self.lens != target { self.select(target) }
            }
        }
        if session.canAddControl(zoomPicker) { session.addControl(zoomPicker) }
        zoomControlPicker = zoomPicker

        let looks = Look.choices
        let lookPicker = AVCaptureIndexPicker("风格", symbolName: "cube", localizedIndexTitles: looks.map(\.label))
        if let idx = looks.firstIndex(of: develop.look) { lookPicker.selectedIndex = idx }
        lookPicker.setActionQueue(.main) { [weak self] index in
            guard let self, looks.indices.contains(index) else { return }
            let chosen = looks[index]
            if self.develop.look != chosen { self.onLookChange?(chosen) }
        }
        if session.canAddControl(lookPicker) { session.addControl(lookPicker) }
        lookControlPicker = lookPicker
    }

    func syncZoomControl() {
        guard let picker = zoomControlPicker else { return }
        let idx = lens.isFront ? (frontFrame == .portrait ? 0 : 1) : (rearLenses.firstIndex(of: lens) ?? 0)
        if picker.selectedIndex != idx { picker.selectedIndex = idx }
    }

    func syncLookControl(_ look: Look) {
        guard let picker = lookControlPicker, let idx = Look.choices.firstIndex(of: look) else { return }
        if picker.selectedIndex != idx { picker.selectedIndex = idx }
    }

    /// Native dynamic aspect ratio when the format supports it (iOS 26 Center Stage camera),
    /// otherwise the square frame is cropped during development and in the preview.
    private func applyFrontFrame() {
        guard let d = device, lens.isFront else { return }
        let ratios = d.activeFormat.supportedDynamicAspectRatios
        nativeFrontFrame = ratios.contains(frontFrame.aspect)
        if nativeFrontFrame {
            configure { $0.setDynamicAspectRatio(self.frontFrame.aspect, completionHandler: nil) }
        }
    }

    /// Output aspect the photo must be cropped to after capture, if the sensor didn't do it.
    /// The frame is relative to how the phone is held (like the system camera's button), so a
    /// "portrait" frame taken with the phone sideways is a landscape photo. Applied as a centre
    /// crop after capture; a no-op when the sensor already delivered that aspect.
    var pendingCrop: CGFloat? {
        let sideways = abs(uiRotation) == 90
        if lens.isFront {
            let base = frontFrame == .portrait ? photoAspect.portraitRatio : photoAspect.landscapeRatio
            return sideways ? (1 / base) : base
        }
        // Native back sensor is 3:4 (portrait) / 4:3 (landscape). Crop whenever another aspect is selected.
        guard photoAspect != .ratio4x3 else { return nil }
        return sideways ? photoAspect.landscapeRatio : photoAspect.portraitRatio
    }

    /// Aspect of the viewfinder (width/height).
    var viewfinderAspect: CGFloat {
        if lens.isFront {
            return frontFrame == .portrait ? photoAspect.portraitRatio : photoAspect.landscapeRatio
        }
        return photoAspect.portraitRatio
    }

    private func refreshCapabilities() {
        guard let d = device else { return }
        let f = d.activeFormat
        isoRange = f.minISO...f.maxISO
        shutterRange = max(1.0 / 16000, f.minExposureDuration.seconds)...min(1.0, f.maxExposureDuration.seconds)
        evRange = d.minExposureTargetBias...d.maxExposureTargetBias
        if let m = f.supportedMaxPhotoDimensions.max(by: { $0.width * $0.height < $1.width * $1.height }) { photoOutput.maxPhotoDimensions = m }
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = true }
        if photoOutput.isFastCapturePrioritizationSupported { photoOutput.isFastCapturePrioritizationEnabled = true }
        photoOutput.isAppleProRAWEnabled = photoOutput.isAppleProRAWSupported
        maxBracket = photoOutput.maxBracketedCapturePhotoCount
        let raws = photoOutput.availableRawPhotoPixelFormatTypes
        var p: Set<Pipeline> = [.system, .systemLight]
        if raws.contains(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) { p.insert(.raw) }
        if raws.contains(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) { p.insert(.proRAW) }
        available = p
        if !p.contains(pipeline) {
            pipeline = p.contains(.raw) ? .raw : (p.contains(.proRAW) ? .proRAW : .system)
        }
    }

    private func observe(_ d: AVCaptureDevice) {
        observers = [
            d.observe(\.iso, options: [.initial, .new]) { [weak self] dev, _ in let v = dev.iso; Task { @MainActor in guard let self, !self.uiPaused else { return }; self.liveISO = v } },
            d.observe(\.exposureDuration, options: [.initial, .new]) { [weak self] dev, _ in let v = dev.exposureDuration.seconds; Task { @MainActor in guard let self, !self.uiPaused else { return }; self.liveShutter = v } },
            d.observe(\.lensPosition, options: [.initial, .new]) { [weak self] dev, _ in let v = dev.lensPosition; Task { @MainActor in guard let self, !self.uiPaused else { return }; self.liveFocus = v } },
            d.observe(\.exposureTargetOffset, options: [.initial, .new]) { [weak self] dev, _ in
                let offset = dev.exposureTargetOffset
                Task { @MainActor [weak self] in
                    guard let self, !self.uiPaused else { return }
                    self.liveMeterEV = offset
                    self.autoFollowExposureIfNeeded(offset: offset)
                }
            },
            d.observe(\.deviceWhiteBalanceGains, options: [.initial, .new]) { [weak self] dev, _ in
                let g = dev.deviceWhiteBalanceGains
                let ok = [g.redGain, g.greenGain, g.blueGain].allSatisfy { $0 >= 1 && $0 <= dev.maxWhiteBalanceGain }
                let tt = ok ? dev.temperatureAndTintValues(for: g) : AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: 5500, tint: 0)
                Task { @MainActor in
                    guard let self, !self.uiPaused else { return }
                    self.liveKelvin = tt.temperature
                    self.liveTint = tt.tint
                }
            },
        ]
        if let subjectObs { NotificationCenter.default.removeObserver(subjectObs) }
        configure { $0.isSubjectAreaChangeMonitoringEnabled = true }
        subjectObs = NotificationCenter.default.addObserver(forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: d, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.configure { dev in
                    if self.focus == nil, dev.isFocusModeSupported(.continuousAutoFocus) {
                        if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                        dev.focusMode = .continuousAutoFocus
                    }
                    if self.iso == nil, self.shutter == nil, dev.isExposureModeSupported(.continuousAutoExposure) {
                        if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                        dev.exposureMode = .continuousAutoExposure
                    }
                }
            }
        }
        readoutTimer?.invalidate()
        readoutTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.uiPaused, let dev = self.device else { return }
                let curISO = dev.iso
                let curShutter = dev.exposureDuration.seconds
                let curMeter = dev.exposureTargetOffset
                if abs(curISO - self.liveISO) > 0.5 { self.liveISO = curISO }
                if curShutter > 0, abs(curShutter - self.liveShutter) / max(curShutter, 1e-6) > 0.01 { self.liveShutter = curShutter }
                if abs(curMeter - self.liveMeterEV) > 0.04 { self.liveMeterEV = curMeter }
                self.autoFollowExposureIfNeeded(offset: curMeter)
            }
        }
    }

    private func startMotion() {
        let frames = CMMotionManager.availableAttitudeReferenceFrames()
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 1.0 / 30.0
            let useMag = frames.contains(.xMagneticNorthZVertical)
            let ref: CMAttitudeReferenceFrame = useMag ? .xMagneticNorthZVertical : .xArbitraryZVertical
            motion.startDeviceMotionUpdates(using: ref, to: .main) { [weak self] dm, _ in
                guard let self, !self.uiPaused, let dm else { return }
                let g = dm.gravity
                let flatCos = cos(self.levelBallTriggerAngle * .pi / 180.0)
                let flat = abs(g.z) >= flatCos
                if self.levelFlat != flat { self.levelFlat = flat }

                // Smooth 2D eccentric ball offsets for overhead / upward shooting.
                let targetX = g.x
                let targetY = g.y
                self.levelBallX += (targetX - self.levelBallX) * 0.30
                self.levelBallY += (targetY - self.levelBallY) * 0.30

                // Magnetic North heading for outer compass ring (when heading is valid).
                if useMag && dm.heading >= 0 {
                    if !self.hasCompass { self.hasCompass = true }
                    // Shortest-arc angular smoothing for compass heading (degrees clockwise from North).
                    var diff = dm.heading - self.compassHeading
                    while diff > 180 { diff -= 360 }
                    while diff < -180 { diff += 360 }
                    self.compassHeading = (self.compassHeading + diff * 0.25 + 360).truncatingRemainder(dividingBy: 360)
                } else if self.hasCompass {
                    self.hasCompass = false
                }

                guard !flat else { return }
                if abs(g.z) < 0.72 {
                    let deg: Double = abs(g.x) > abs(g.y) ? (g.x > 0 ? -90 : 90) : (g.y > 0 ? 180 : 0)
                    if self.uiRotation != deg { self.uiRotation = deg }
                }
                let rawDeg = atan2(g.x, -g.y) * 180 / .pi
                let nearest = (rawDeg / 90).rounded() * 90
                var tilt = rawDeg - nearest
                if tilt > 45 { tilt -= 90 }
                if tilt < -45 { tilt += 90 }
                let smoothed = self.levelAngle + (tilt - self.levelAngle) * 0.28
                if abs(smoothed - self.levelAngle) > 0.08 {
                    self.levelAngle = smoothed
                }
            }
            return
        }
        guard motion.isAccelerometerAvailable else { return }
        motion.accelerometerUpdateInterval = 1.0 / 30.0
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, !self.uiPaused, let a = data?.acceleration else { return }
            let flat = abs(a.z) >= cos(self.levelBallTriggerAngle * .pi / 180)
            if self.levelFlat != flat { self.levelFlat = flat }
            self.levelBallX += (a.x - self.levelBallX) * 0.30
            self.levelBallY += (a.y - self.levelBallY) * 0.30
            guard !flat else { return }
            if abs(a.z) < 0.72 {
                let deg: Double = abs(a.x) > abs(a.y) ? (a.x > 0 ? -90 : 90) : (a.y > 0 ? 180 : 0)
                if self.uiRotation != deg { self.uiRotation = deg }
            }
            let rawDeg = atan2(a.x, -a.y) * 180 / .pi
            let nearest = (rawDeg / 90).rounded() * 90
            var tilt = rawDeg - nearest
            if tilt > 45 { tilt -= 90 }
            if tilt < -45 { tilt += 90 }
            let smoothed = self.levelAngle + (tilt - self.levelAngle) * 0.28
            if abs(smoothed - self.levelAngle) > 0.08 {
                self.levelAngle = smoothed
            }
        }
    }

    // MARK: Controls

    private func configure(_ body: (AVCaptureDevice) throws -> Void) {
        guard let d = device else { return }
        do { try d.lockForConfiguration(); try body(d); d.unlockForConfiguration() } catch { toast = "设置失败：\(error.localizedDescription)" }
    }

    private func configureAsync(_ body: @escaping @Sendable (AVCaptureDevice) -> Void) {
        guard let d = device else { return }
        sessionQueue.async {
            guard (try? d.lockForConfiguration()) != nil else { return }
            body(d)
            d.unlockForConfiguration()
        }
    }

    private func setZoom(_ z: CGFloat) {
        configure { $0.videoZoomFactor = min(max(z, $0.minAvailableVideoZoomFactor), $0.maxAvailableVideoZoomFactor) }
    }

    func applyExposure() {
        let isoVal = iso, shutterVal = shutter
        configureAsync { d in
            if isoVal == nil && shutterVal == nil {
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            } else if d.isExposureModeSupported(.custom) {
                let f = d.activeFormat
                let minT = f.minExposureDuration.seconds, maxT = min(1.0, f.maxExposureDuration.seconds)
                let curT = max(d.exposureDuration.seconds, minT)
                let curI = max(d.iso, f.minISO)
                let t: Double
                let i: Float
                if let s = shutterVal, let isoManual = isoVal {
                    // Full Manual (M): honor both user values exactly.
                    t = min(max(s, minT), maxT)
                    i = min(max(isoManual, f.minISO), f.maxISO)
                } else if let s = shutterVal {
                    // Shutter Priority (S): keep reciprocity immediately by scaling ISO to match EV.
                    t = min(max(s, minT), maxT)
                    let balancedISO = curI * Float(curT / t) * pow(2, -d.exposureTargetOffset)
                    i = min(max(balancedISO, f.minISO), f.maxISO)
                } else if let isoManual = isoVal {
                    // ISO Priority: keep reciprocity immediately by scaling shutter to match EV.
                    i = min(max(isoManual, f.minISO), f.maxISO)
                    let balancedT = curT * Double(curI / i) * pow(2, Double(-d.exposureTargetOffset))
                    t = min(max(balancedT, minT), maxT)
                } else {
                    return
                }
                d.setExposureModeCustom(duration: CMTime(seconds: t, preferredTimescale: 1_000_000), iso: i, completionHandler: nil)
            }
        }
    }

    /// Semi-auto exposure balancing: when only S or only ISO is manual, smoothly adjust the other
    /// parameter using the live `exposureTargetOffset` meter so scene brightness stays balanced.
    private func autoFollowExposureIfNeeded(offset: Float) {
        guard !busy, abs(offset) > 0.08,
              (iso == nil) != (shutter == nil),
              Date().timeIntervalSince(lastAutoFollowTime) > 0.12 else { return }
        lastAutoFollowTime = Date()
        let isoVal = iso, shutterVal = shutter
        let step = max(-2.0, min(2.0, -offset * 0.65))
        configureAsync { d in
            guard d.exposureMode == .custom else { return }
            let f = d.activeFormat
            let minT = f.minExposureDuration.seconds, maxT = min(1.0, f.maxExposureDuration.seconds)
            let curT = max(d.exposureDuration.seconds, minT)
            let curI = max(d.iso, f.minISO)
            if let s = shutterVal, isoVal == nil {
                let targetI = min(max(curI * pow(2, step), f.minISO), f.maxISO)
                guard abs(targetI - curI) / max(curI, 1) > 0.02 else { return }
                let t = min(max(s, minT), maxT)
                d.setExposureModeCustom(duration: CMTime(seconds: t, preferredTimescale: 1_000_000), iso: targetI, completionHandler: nil)
            } else if let isoManual = isoVal, shutterVal == nil {
                let targetT = min(max(curT * pow(2, Double(step)), minT), maxT)
                guard abs(targetT - curT) / max(curT, 1e-6) > 0.02 else { return }
                let i = min(max(isoManual, f.minISO), f.maxISO)
                d.setExposureModeCustom(duration: CMTime(seconds: targetT, preferredTimescale: 1_000_000), iso: i, completionHandler: nil)
            }
        }
    }

    func applyEV() {
        let bias = ev
        configureAsync { $0.setExposureTargetBias(min(max(bias, $0.minExposureTargetBias), $0.maxExposureTargetBias), completionHandler: nil) }
    }

    func applyWB() {
        let kVal = kelvin
        let tVal = tint
        configureAsync { d in
            if let k = kVal, d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                var g = d.deviceWhiteBalanceGains(for: .init(temperature: k, tint: tVal))
                let m = d.maxWhiteBalanceGain
                g.redGain = min(max(g.redGain, 1), m); g.greenGain = min(max(g.greenGain, 1), m); g.blueGain = min(max(g.blueGain, 1), m)
                d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
            } else if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                d.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        }
    }

    func applyFocus() {
        let focusVal = focus
        configureAsync { d in
            if let p = focusVal, d.isLockingFocusWithCustomLensPositionSupported {
                d.setFocusModeLocked(lensPosition: p, completionHandler: nil)
            } else if d.isFocusModeSupported(.continuousAutoFocus) {
                d.focusMode = .continuousAutoFocus
            }
        }
    }

    func focus(at p: CGPoint) {
        configure { d in
            if d.isFocusPointOfInterestSupported, focus == nil {
                d.focusPointOfInterest = p
                if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                else if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            }
            if d.isExposurePointOfInterestSupported, iso == nil, shutter == nil {
                d.exposurePointOfInterest = p
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                else if d.isExposureModeSupported(.autoExpose) { d.exposureMode = .autoExpose }
            }
        }
    }

    // MARK: Capture

    /// Reliable capture rotation angle. In LockedCameraCapture extensions, `RotationCoordinator`
    /// without a preview layer often reports 0° (landscape); fall back to sensor upright + gravity.
    private func effectiveCaptureAngle(for d: AVCaptureDevice) -> CGFloat {
        #if APP_EXTENSION
        let base = d.uprightAngle(for: .portrait)
        let delta: CGFloat = d.position == .front ? CGFloat(uiRotation) : CGFloat(-uiRotation)
        return ((base + delta).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        #else
        return captureAngle
        #endif
    }

    func capture() {
        if demo { toast = "模拟器：无相机"; return }
        guard !busy, let d = device else { return }
        if let c = photoOutput.connection(with: .video) {
            let angle = effectiveCaptureAngle(for: d)
            if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = lens.isFront && mirrorFront && !pipeline.isRAW
            }
        }
        guard session.isRunning, available.contains(pipeline) else { toast = "相机尚未就绪"; return }
        if pipeline.isRAW && abs(d.videoZoomFactor - 1) > 0.001 {
            toast = "正在切换至全幅 RAW，请重试"
            return
        }
        let raws = photoOutput.availableRawPhotoPixelFormatTypes
        let hevc: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc]
        let wantFlash = flashMode != .off && photoOutput.supportedFlashModes.contains(flashMode.avMode)
        var settings: AVCapturePhotoSettings
        var bracket = 1

        switch pipeline {
        case .raw:
            guard let raw = raws.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) else { toast = "此镜头不支持 RAW"; return }
            let offsets = wantFlash ? [Float(0)] : stack.offsets(clipped: liveClip, capacity: maxBracket)
            if offsets.count > 1 {
                bracket = offsets.count
                let t0 = d.exposureDuration.seconds, i0 = d.iso, minT = d.activeFormat.minExposureDuration.seconds
                let brackets: [AVCaptureBracketedStillImageSettings] = offsets.map { off in
                    var t = t0 * Double(exp2(off)), i = i0
                    if t < minT { i = max(d.activeFormat.minISO, i0 * Float(t / minT)); t = minT }
                    return AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(exposureDuration: CMTime(seconds: t, preferredTimescale: 1_000_000_000), iso: i)
                }
                let b = AVCapturePhotoBracketSettings(rawPixelFormatType: raw, rawFileType: .dng, processedFormat: nil, processedFileType: nil, bracketedSettings: brackets)
                // Only pay the ~150-250ms OIS settling penalty for slow shutters where handshake matters.
                if photoOutput.isLensStabilizationDuringBracketedCaptureSupported {
                    b.isLensStabilizationEnabled = t0 >= (1.0 / 45.0)
                }
                settings = b
            } else {
                settings = AVCapturePhotoSettings(rawPixelFormatType: raw, rawFileType: .dng, processedFormat: nil, processedFileType: nil)
                if wantFlash {
                    settings.flashMode = flashMode.avMode
                    if photoOutput.isAutoRedEyeReductionSupported { settings.isAutoRedEyeReductionEnabled = false }
                }
            }
            settings.photoQualityPrioritization = .speed
        case .proRAW:
            guard let raw = raws.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) else { toast = "此镜头不支持 ProRAW"; return }
            settings = AVCapturePhotoSettings(rawPixelFormatType: raw, rawFileType: .dng, processedFormat: nil, processedFileType: nil)
            if wantFlash {
                settings.flashMode = flashMode.avMode
                if photoOutput.isAutoRedEyeReductionSupported { settings.isAutoRedEyeReductionEnabled = false }
            }
            settings.photoQualityPrioritization = wantFlash ? .speed : .quality
        case .system, .systemLight:
            settings = AVCapturePhotoSettings(format: hevc)
            if wantFlash {
                settings.flashMode = flashMode.avMode
                if photoOutput.isAutoRedEyeReductionSupported { settings.isAutoRedEyeReductionEnabled = false }
            }
            settings.photoQualityPrioritization = (pipeline == .system && !wantFlash) ? .quality : .speed
        }
        if pipeline.isRAW, let dm = d.activeFormat.supportedMaxPhotoDimensions.min(by: { $0.width * $0.height < $1.width * $1.height }) {
            settings.maxPhotoDimensions = dm
        } else {
            settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        }

        busy = true
        let job = CaptureJob(pipeline: pipeline, lens: lens, develop: develop, mirrored: lens.isFront && mirrorFront && pipeline.isRAW, crop: pendingCrop)
        job.needsAppleRef = pipeline.isRAW && develop.keepApplePhoto
        job.flashMode = wantFlash ? flashMode.avMode : .off
        job.expectedFrames = bracket
        job.tStart = CFAbsoluteTimeGetCurrent()
        inFlight[settings.uniqueID] = job
        photoOutput.capturePhoto(with: settings, delegate: self)
        if bracket > 1 { toast = "包围曝光 \(bracket) 张，请保持稳定" }
    }

    /// Fires once per `capturePhoto` call as soon as sensor exposure completes for the entire
    /// bracket; releases `busy` immediately so the user can shoot the next photo without waiting
    /// for 3×10MB DNG serialization (`didFinishProcessingPhoto` / `didFinishCaptureFor`).
    fileprivate func hardwareFrameCaptured(_ id: Int64) {
        guard let job = inFlight[id] else { return }
        job.capturedFrames += 1
        if !job.needsAppleRef && !job.shutterReleased {
            job.shutterReleased = true
            job.tShutterReady = CFAbsoluteTimeGetCurrent()
            busy = false
        }
    }

    fileprivate func finish(_ id: Int64, error: Error?) {
        guard let job = inFlight.removeValue(forKey: id) else { return }
        if job.needsAppleRef && !job.rawFrames.isEmpty && session.isRunning {
            job.needsAppleRef = false
            if let c = photoOutput.connection(with: .video), let d = device {
                let angle = effectiveCaptureAngle(for: d)
                if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
                if c.isVideoMirroringSupported {
                    c.automaticallyAdjustsVideoMirroring = false
                    c.isVideoMirrored = job.lens.isFront && mirrorFront
                }
            }
            let ref = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            if job.flashMode != .off && photoOutput.supportedFlashModes.contains(job.flashMode) {
                ref.flashMode = job.flashMode
                if photoOutput.isAutoRedEyeReductionSupported { ref.isAutoRedEyeReductionEnabled = false }
            }
            ref.photoQualityPrioritization = job.flashMode != .off ? .speed : .balanced
            ref.maxPhotoDimensions = photoOutput.maxPhotoDimensions
            inFlight[ref.uniqueID] = job
            toast = "正在补拍系统对照图…"
            photoOutput.capturePhoto(with: ref, delegate: self)
            return
        }
        if let error, job.rawFrames.isEmpty && job.processedData == nil {
            toast = "拍摄失败：\(error.localizedDescription)"; busy = false; return
        }
        let now = CFAbsoluteTimeGetCurrent()
        job.tDelivered = now
        if !job.shutterReleased {
            job.shutterReleased = true
            job.tShutterReady = now
            busy = false
        }
        let readyMs = Int(((job.tShutterReady - job.tStart) * 1000).rounded())
        let delivMs = Int(((job.tDelivered - job.tStart) * 1000).rounded())
        lastCaptureTiming = (frames: max(1, job.rawFrames.count), shutterReadyMs: readyMs, deliveredMs: delivMs)
        pendingJobs += 1
        let queue = processingQueue
        Task.detached(priority: .utility) {
            let r = await queue.process(job)
            await MainActor.run {
                self.pendingJobs = max(0, self.pendingJobs - 1)
                self.lastThumb = r.thumb ?? self.lastThumb
                self.toast = r.message
            }
        }
    }
}

/// Serial low-priority actor: ensures at most one heavy 48MP RAW/Metal develop runs at a time,
/// preventing memory spikes and keeping GPU headroom free for 60/120fps live preview.
private actor BackgroundDevelopQueue {
    func process(_ job: CaptureJob) async -> Developer.Result {
        await Developer.process(job)
    }
}

extension CameraEngine: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        let id = resolvedSettings.uniqueID
        DispatchQueue.main.async { MainActor.assumeIsolated { self.hardwareFrameCaptured(id) } }
    }
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        let data = photo.fileDataRepresentation()
        let isRaw = photo.isRawPhoto
        let meta = photo.metadata
        let exif = meta[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let t = exif?[kCGImagePropertyExifExposureTime as String] as? Double ?? 0
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [Double])?.first ?? 0
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let job = self.inFlight[id], let data else { return }
                if isRaw { job.rawFrames.append((data, t * iso)); if job.rawFrames.count == 1 { job.metadata = meta } }
                else { job.processedData = data; if job.metadata.isEmpty { job.metadata = meta } }
            }
        }
    }
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let id = resolvedSettings.uniqueID
        DispatchQueue.main.async { MainActor.assumeIsolated { self.finish(id, error: error) } }
    }
}

extension CameraEngine: AVCaptureSessionControlsDelegate {
    nonisolated func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    nonisolated func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {
        Task { @MainActor in self.controlsFullscreen = true }
    }
    nonisolated func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {
        Task { @MainActor in self.controlsFullscreen = false }
    }
    nonisolated func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {
        Task { @MainActor in self.controlsFullscreen = false }
    }
}

extension AVCaptureDevice {
    func uprightAngle(for o: AVCaptureVideoOrientation) -> CGFloat {
        AVCaptureDevice.RotationCoordinator(device: self, previewLayer: nil).videoRotationAngleRelative(toDeviceOrientation: o)
    }
}
