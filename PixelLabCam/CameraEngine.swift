@preconcurrency import AVFoundation
import CoreImage
import CoreMotion
import UIKit

@MainActor
final class CameraEngine: NSObject, ObservableObject {
    @Published var lens: Lens = .back1x
    @Published var frontLens: Lens = .front
    @Published var pipeline: Pipeline = .raw {
        didSet { if device != nil { setZoom(pipeline.hardwareZoom(lens)) } }
    }
    @Published var available: Set<Pipeline> = []
    @Published var frontFrame: FrontFrame = .portrait
    @Published var nativeFrontFrame = false     // device supports dynamic aspect ratio
    @Published var stack: StackMode = .auto
    @Published var maxBracket = 0
    @Published var mirrorFront = false
    @Published var busy = false
    @Published var controlsFullscreen = false
    @Published var lastThumb: UIImage?
    @Published var toast: String?
    @Published var uiRotation: Double = 0

    // Exposure / WB / focus. nil = auto.
    @Published var iso: Float? { didSet { applyExposure() } }
    @Published var shutter: Double? { didSet { applyExposure() } }
    @Published var ev: Float = 0 { didSet { applyEV() } }
    @Published var kelvin: Float? { didSet { applyWB() } }
    @Published var focus: Float? { didSet { applyFocus() } }

    @Published var isoRange: ClosedRange<Float> = 50...3200
    @Published var shutterRange: ClosedRange<Double> = (1.0 / 8000)...(1.0 / 2)
    @Published var evRange: ClosedRange<Float> = -3...3
    @Published var liveISO: Float = 0
    @Published var liveShutter: Double = 0
    @Published var liveKelvin: Float = 5500
    @Published var liveFocus: Float = 0.5
    @Published var liveClip: Float = 0
    @Published var liveMeterEV: Float = 0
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
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObs: NSKeyValueObservation?
    private var captureAngle: CGFloat = 90
    private let motion = CMMotionManager()
    var develop = DevelopSettings()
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

    /// True when there is no camera (simulator): the UI runs on a demo image with fixed readouts.
    @Published var demo = false

    func start() async {
        guard !started else { return }
        started = true
        if AVCaptureDevice.default(for: .video) == nil {
            demo = true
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
        if demo { lens = l; return }
        if l.position == lens.position, device != nil {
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

    func flipCamera() { select(lens.isFront ? .back1x : frontLens) }

    func toggleFrontFrame() {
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

        let titles = front ? ["竖向 3:4", "横向 4:3"] : Lens.back.map(\.label)
        let zoomPicker = AVCaptureIndexPicker(front ? "画幅" : "焦段", symbolName: front ? "aspectratio" : "plus.magnifyingglass", localizedIndexTitles: titles)
        zoomPicker.setActionQueue(.main) { [weak self] index in
            guard let self else { return }
            if front {
                let target: FrontFrame = index == 0 ? .portrait : .landscape
                if self.frontFrame != target { self.toggleFrontFrame() }
            } else if Lens.back.indices.contains(index) {
                let target = Lens.back[index]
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
        let idx = lens.isFront ? (frontFrame == .portrait ? 0 : 1) : (Lens.back.firstIndex(of: lens) ?? 0)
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
        guard lens.isFront else { return nil }
        let sideways = abs(uiRotation) == 90
        return sideways ? 1 / frontFrame.ratio : frontFrame.ratio
    }

    /// Aspect of the viewfinder (width/height).
    var viewfinderAspect: CGFloat {
        if lens.isFront { return frontFrame.ratio }
        return 3.0 / 4.0
    }

    private func refreshCapabilities() {
        guard let d = device else { return }
        let f = d.activeFormat
        isoRange = f.minISO...f.maxISO
        shutterRange = max(1.0 / 16000, f.minExposureDuration.seconds)...min(1.0, f.maxExposureDuration.seconds)
        evRange = d.minExposureTargetBias...d.maxExposureTargetBias
        if let m = f.supportedMaxPhotoDimensions.max(by: { $0.width * $0.height < $1.width * $1.height }) { photoOutput.maxPhotoDimensions = m }
        photoOutput.maxPhotoQualityPrioritization = .quality
        photoOutput.isAppleProRAWEnabled = photoOutput.isAppleProRAWSupported
        maxBracket = photoOutput.maxBracketedCapturePhotoCount
        let raws = photoOutput.availableRawPhotoPixelFormatTypes
        var p: Set<Pipeline> = [.system, .systemLight]
        if raws.contains(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) { p.insert(.raw) }
        if raws.contains(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) { p.insert(.proRAW) }
        available = p
        if !p.contains(pipeline) { pipeline = p.contains(.raw) ? .raw : .system }
    }

    private func observe(_ d: AVCaptureDevice) {
        observers = [
            d.observe(\.iso, options: [.initial, .new]) { [weak self] dev, _ in let v = dev.iso; Task { @MainActor in self?.liveISO = v } },
            d.observe(\.exposureDuration, options: [.initial, .new]) { [weak self] dev, _ in let v = dev.exposureDuration.seconds; Task { @MainActor in self?.liveShutter = v } },
            d.observe(\.lensPosition, options: [.initial, .new]) { [weak self] dev, _ in let v = dev.lensPosition; Task { @MainActor in self?.liveFocus = v } },
            d.observe(\.exposureTargetOffset, options: [.initial, .new]) { [weak self] dev, _ in
                let offset = dev.exposureTargetOffset
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.liveMeterEV = offset
                    self.autoFollowExposureIfNeeded(offset: offset)
                }
            },
            d.observe(\.deviceWhiteBalanceGains, options: [.initial, .new]) { [weak self] dev, _ in
                let g = dev.deviceWhiteBalanceGains
                let ok = [g.redGain, g.greenGain, g.blueGain].allSatisfy { $0 >= 1 && $0 <= dev.maxWhiteBalanceGain }
                let t = ok ? dev.temperatureAndTintValues(for: g).temperature : 5500
                Task { @MainActor in self?.liveKelvin = t }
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
                guard let self, let dev = self.device else { return }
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
        guard motion.isAccelerometerAvailable else { return }
        motion.accelerometerUpdateInterval = 0.2
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, let a = data?.acceleration, abs(a.z) < 0.8 else { return }
            let deg: Double = abs(a.x) > abs(a.y) ? (a.x > 0 ? -90 : 90) : (a.y > 0 ? 180 : 0)
            if self.uiRotation != deg { self.uiRotation = deg }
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
        configureAsync { d in
            if let k = kVal, d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                var g = d.deviceWhiteBalanceGains(for: .init(temperature: k, tint: 0))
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
        var settings: AVCapturePhotoSettings
        var bracket = 1

        switch pipeline {
        case .raw:
            guard let raw = raws.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) else { toast = "此镜头不支持 RAW"; return }
            let offsets = stack.offsets(clipped: liveClip, capacity: maxBracket)
            if offsets.count > 1 {
                bracket = offsets.count
                let t0 = d.exposureDuration.seconds, i0 = d.iso, minT = d.activeFormat.minExposureDuration.seconds
                let brackets: [AVCaptureBracketedStillImageSettings] = offsets.map { off in
                    var t = t0 * Double(exp2(off)), i = i0
                    if t < minT { i = max(d.activeFormat.minISO, i0 * Float(t / minT)); t = minT }
                    return AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(exposureDuration: CMTime(seconds: t, preferredTimescale: 1_000_000_000), iso: i)
                }
                let b = AVCapturePhotoBracketSettings(rawPixelFormatType: raw, rawFileType: .dng, processedFormat: nil, processedFileType: nil, bracketedSettings: brackets)
                if photoOutput.isLensStabilizationDuringBracketedCaptureSupported { b.isLensStabilizationEnabled = true }
                settings = b
            } else {
                settings = AVCapturePhotoSettings(rawPixelFormatType: raw, rawFileType: .dng, processedFormat: nil, processedFileType: nil)
            }
            settings.photoQualityPrioritization = .speed
        case .proRAW:
            guard let raw = raws.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) else { toast = "此镜头不支持 ProRAW"; return }
            settings = AVCapturePhotoSettings(rawPixelFormatType: raw, rawFileType: .dng, processedFormat: nil, processedFileType: nil)
            settings.photoQualityPrioritization = .quality
        case .system, .systemLight:
            settings = AVCapturePhotoSettings(format: hevc)
            settings.photoQualityPrioritization = pipeline == .system ? .quality : .speed
        }
        if pipeline.isRAW, let dm = d.activeFormat.supportedMaxPhotoDimensions.min(by: { $0.width * $0.height < $1.width * $1.height }) {
            settings.maxPhotoDimensions = dm
        } else {
            settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        }

        busy = true
        let job = CaptureJob(pipeline: pipeline, lens: lens, develop: develop, mirrored: lens.isFront && mirrorFront && pipeline.isRAW, crop: pendingCrop)
        job.needsAppleRef = pipeline.isRAW && develop.keepApplePhoto
        inFlight[settings.uniqueID] = job
        photoOutput.capturePhoto(with: settings, delegate: self)
        if bracket > 1 { toast = "包围曝光 \(bracket) 张，请保持稳定" }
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
            ref.photoQualityPrioritization = .quality
            ref.maxPhotoDimensions = photoOutput.maxPhotoDimensions
            inFlight[ref.uniqueID] = job
            toast = "正在补拍系统对照图…"
            photoOutput.capturePhoto(with: ref, delegate: self)
            return
        }
        if let error, job.rawFrames.isEmpty && job.processedData == nil {
            toast = "拍摄失败：\(error.localizedDescription)"; busy = false; return
        }
        Task.detached(priority: .userInitiated) {
            let r = await Developer.process(job)
            await MainActor.run { self.busy = false; self.lastThumb = r.thumb ?? self.lastThumb; self.toast = r.message }
        }
    }
}

extension CameraEngine: AVCapturePhotoCaptureDelegate {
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
