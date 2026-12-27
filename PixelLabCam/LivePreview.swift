import AVFoundation
import AVKit
import CoreImage
import MetalKit
import SwiftUI

/// Video frames → look LUT → Metal view, so the viewfinder shows the chosen look (GR etc.).
final class LivePreview: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, MTKViewDelegate, @unchecked Sendable {
    let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "pixellab.preview", qos: .userInteractive)
    private let device = MTLCreateSystemDefaultDevice()!
    private let commandQueue: MTLCommandQueue
    /// Dedicated high-priority Metal CIContext for 60fps live preview (isolated from background low-priority RAW develop).
    private let ctx: CIContext
    private let thumbCtx: CIContext
    private let lock = NSLock()
    private var frame: CIImage?
    private var settings = DevelopSettings()
    private var zoom: CGFloat = 1
    private var raw = true
    private var scopeVisible = true
    private var scopeWaveform = false
    private var focusPeaking = false
    private var highlightZebra = false
    private var zebraPhase: Float = 0
    weak var view: MTKView?
    private weak var metalLayer: CAMetalLayer?

    func setOverlays(focusPeaking: Bool, highlightZebra: Bool) {
        lock.lock()
        let changed = self.focusPeaking != focusPeaking || self.highlightZebra != highlightZebra
        self.focusPeaking = focusPeaking
        self.highlightZebra = highlightZebra
        lock.unlock()
        if changed { redraw() }
    }

    func setScopeVisible(_ visible: Bool, waveform: Bool? = nil) {
        lock.lock()
        scopeVisible = visible
        if let waveform { scopeWaveform = waveform }
        lock.unlock()
    }

    func update(_ dev: DevelopSettings, pipeline: Pipeline, lens: Lens) {
        lock.lock()
        settings = dev
        zoom = pipeline.previewZoom(lens)
        raw = pipeline.isRAW
        lock.unlock()
        redraw()
    }

    private func snapshot() -> (CIImage?, DevelopSettings, Bool, Bool, Bool, Float) {
        lock.lock()
        let image = frame, d = settings, z = zoom, isRaw = raw
        let peak = focusPeaking, zebra = highlightZebra
        if zebra { zebraPhase = (zebraPhase + 1.1).truncatingRemainder(dividingBy: 14.0) }
        let phase = zebraPhase
        lock.unlock()
        return (image.map { Developer.cropTo($0, zoom: z, aspect: nil) }, d, isRaw, peak, zebra, phase)
    }

    // Video is already processed by the ISP. Apply changes relative to the default look.
    static func adjusted(_ input: CIImage, _ d: DevelopSettings, raw: Bool) -> CIImage {
        guard raw else { return input }
        var img = input
        if d.exposure != 0 { img = img.applyingFilter("CIExposureAdjust", parameters: ["inputEV": d.exposure]) }
        if d.contrast != 0 { img = img.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1 + d.contrast * 0.35]) }
        var relative = d
        relative.saturation /= RAWColor.saturation
        if d.luminanceNR > 0.1 {
            img = img.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": (d.luminanceNR - 0.1) * 0.05, "inputSharpness": 0])
        }
        return Developer.finish(img, relative)
    }

    func thumbnails(_ looks: [Look]) -> [Look: UIImage] {
        let (image, d, raw, _, _, _) = snapshot()
        guard let image, !looks.isEmpty else { return [:] }
        // Centre-crop to a square and render the base adjustment once into a tiny tile.
        let side = min(image.extent.width, image.extent.height)
        let sq = CGRect(x: image.extent.midX - side / 2, y: image.extent.midY - side / 2, width: side, height: side)
        let tile = 160
        let s = CGFloat(tile) / side
        let base = Self.adjusted(
            image.cropped(to: sq)
                .transformed(by: CGAffineTransform(translationX: -sq.minX, y: -sq.minY))
                .transformed(by: CGAffineTransform(scaleX: s, y: s))
                .cropped(to: CGRect(x: 0, y: 0, width: tile, height: tile)),
            d, raw: raw
        )
        guard let baseCG = thumbCtx.createCGImage(base, from: CGRect(x: 0, y: 0, width: tile, height: tile),
                                                  format: .RGBA8, colorSpace: Developer.p3) else { return [:] }
        let cached = CIImage(cgImage: baseCG)
        // Composite all looks side-by-side into one strip so the GPU renders them in a single pass.
        var strip = CIImage.empty()
        for (i, look) in looks.enumerated() {
            let styled = LookOps.apply(look, to: cached, spatial: false)
                .cropped(to: CGRect(x: 0, y: 0, width: tile, height: tile))
                .transformed(by: CGAffineTransform(translationX: CGFloat(i * tile), y: 0))
            strip = i == 0 ? styled : styled.composited(over: strip)
        }
        let stripRect = CGRect(x: 0, y: 0, width: tile * looks.count, height: tile)
        guard let atlas = thumbCtx.createCGImage(strip, from: stripRect, format: .RGBA8, colorSpace: Developer.p3) else {
            return [:]
        }
        var result = [Look: UIImage](minimumCapacity: looks.count)
        for (i, look) in looks.enumerated() {
            if let slice = atlas.cropping(to: CGRect(x: i * tile, y: 0, width: tile, height: tile)) {
                result[look] = UIImage(cgImage: slice)
            }
        }
        return result
    }
    /// Live highlight-clipping fraction, 64-bin histogram, and 128×48 luma waveform image of the latest preview frame.
    var onScope: ((Float, [Float], UIImage?) -> Void)?
    static let waveCols = 128
    static let waveRows = 48
    private var frameCount = 0
    // Accessed only on the serial video output queue. Keep the last drawable
    // while auto-exposure settles, without filtering changes during normal use.
    private var restart: RestartExposure?

    func prepareForSessionRestart() {
        queue.async { [weak self] in self?.restart = RestartExposure() }
    }

    private struct RestartExposure {
        private var start: Double?
        private var previous: Double?
        private var steady = 0
        private var count = 0

        mutating func ready(_ buffer: CVPixelBuffer, time: Double) -> Bool {
            if start == nil { start = time }
            count += 1
            let elapsed = time - (start ?? time)
            // A moving camera, flickering light or invalid timestamps must not stall preview.
            if elapsed >= 0.40 || count >= 24 { return true }
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return true }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return true }
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let pixels = base.assumingMemoryBound(to: UInt8.self)
            var sum = 0
            for row in 0..<12 {
                let y = (2 * row + 1) * height / 24
                for column in 0..<12 {
                    let x = (2 * column + 1) * width / 24
                    sum += Int(pixels[y * stride + x])
                }
            }
            let mean = Double(sum) / 144
            if let previous, abs(mean - previous) <= max(3, mean * 0.09) {
                steady += 1
            } else {
                steady = 0
            }
            previous = mean
            return elapsed >= 0.135 && steady >= 2
        }
    }

    override init() {
        self.commandQueue = device.makeCommandQueue()!
        let p3Lin = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        self.ctx = CIContext(mtlDevice: device, options: [
            .workingColorSpace: p3Lin,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
        ])
        self.thumbCtx = CIContext(mtlDevice: device, options: [
            .workingColorSpace: p3Lin,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: true,
        ])
        super.init()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.setSampleBufferDelegate(self, queue: queue)
    }

    /// Simulator / screenshot mode: a still image stands in for the camera feed.
    func feedDemo(_ img: CIImage) {
        let r = img.oriented(.right)
        let f = r.transformed(by: CGAffineTransform(translationX: -r.extent.minX, y: -r.extent.minY))
        lock.lock(); frame = f; lock.unlock()
        redraw()
    }

    /// Loads LUTs and renders each look once on a tiny image so the first real frame doesn't stall.
    func warm(_ looks: [Look]) {
        guard !Developer.isInBackground else { return }
        let tiny = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        var px = [UInt8](repeating: 0, count: 8 * 8 * 4)
        for l in looks {
            guard !Developer.isInBackground else { return }
            ctx.render(LookOps.apply(l, to: tiny, spatial: false), toBitmap: &px, rowBytes: 32, bounds: tiny.extent, format: .RGBA8, colorSpace: nil)
        }
    }

    func redraw() {
        queue.async { [weak self] in
            self?.renderToMetalLayer()
        }
    }

    func attach(to session: AVCaptureSession) {
        session.beginConfiguration()
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
    }

    /// The UI is locked to portrait, so the preview uses each camera's static portrait angle
    /// (the Air's front sensor is mounted differently from the back one). The front preview
    /// is mirrored like the system camera.
    func updateConnection(device: AVCaptureDevice) {
        guard let c = output.connection(with: .video) else { return }
        let a = device.uprightAngle(for: .portrait)
        if c.isVideoRotationAngleSupported(a) { c.videoRotationAngle = a }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = device.position == .front
        }
    }

    func makeView() -> MTKView {
        let v = MTKView(frame: .zero, device: device)
        v.framebufferOnly = false
        v.colorPixelFormat = .bgra8Unorm
        v.isPaused = true
        v.enableSetNeedsDisplay = false
        v.delegate = self
        v.backgroundColor = .black
        if let ml = v.layer as? CAMetalLayer {
            ml.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
            ml.framebufferOnly = false
            metalLayer = ml
        }
        view = v
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.redraw() }
        return v
    }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if restart != nil {
            guard restart?.ready(pb, time: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds) == true else { return }
            restart = nil
        }
        let img = CIImage(cvPixelBuffer: pb)
        lock.lock(); frame = img; let z = zoom; let showScope = scopeVisible; let needWave = scopeWaveform; lock.unlock()
        // Render directly on the dedicated userInteractive preview queue — zero MainActor contention!
        renderToMetalLayer()
        frameCount += 1
        if let cb = onScope {
            if showScope && frameCount % 2 == 0 {
                let (clip, bins, wave) = Self.scope(pb, zoom: z, needWaveform: needWave)
                cb(clip, bins, wave)
            } else if !showScope && frameCount % 12 == 0 {
                let (clip, _, _) = Self.scope(pb, zoom: z, needWaveform: false)
                cb(clip, [], nil)
            }
        }
    }

    /// Share of luma samples at the top of the range (full-range 8-bit Y plane, sparse sampling).
    static func histogram(_ pb: CVPixelBuffer, zoom: CGFloat = 1) -> (Float, [Float]) {
        let s = scope(pb, zoom: zoom, needWaveform: false)
        return (s.clip, s.bins)
    }

    /// Computes clip fraction, 64-bin luma histogram, and optional 128×48 anti-aliased luma waveform in a single pass.
    /// Skips waveform buffer & CGImage allocation completely when histogram mode is active.
    static func scope(_ pb: CVPixelBuffer, zoom: CGFloat = 1, needWaveform: Bool = true) -> (clip: Float, bins: [Float], wave: UIImage?) {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return (0, [], nil) }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = base.assumingMemoryBound(to: UInt8.self)
        let cols = waveCols, rows = waveRows
        var n = 0, c = 0
        var bins = [Float](repeating: 0, count: 64)
        var counts = needWaveform ? [Int](repeating: 0, count: cols * rows) : []
        let dx = Int(CGFloat(w) * (1 - 1 / zoom) / 2), dy = Int(CGFloat(h) * (1 - 1 / zoom) / 2)
        let cropW = max(1, w - 2 * dx)
        let cropH = max(1, h - 2 * dy)
        let yStep = max(4, cropH / 180)
        var ySteps = 0

        // Precompute two uniform x coordinates per column so every column receives identical sample density.
        var xs0 = [Int](repeating: 0, count: cols)
        var xs1 = [Int](repeating: 0, count: cols)
        for col in 0..<cols {
            xs0[col] = min(w - 1, dx + (col * 2 * cropW) / (cols * 2))
            xs1[col] = min(w - 1, dx + ((col * 2 + 1) * cropW) / (cols * 2))
        }

        for y in stride(from: dy, to: h - dy, by: yStep) {
            ySteps += 1
            let row = p + y * bpr
            for col in 0..<cols {
                let v0 = Int(row[xs0[col]])
                let v1 = Int(row[xs1[col]])
                n += 2
                bins[v0 >> 2] += 1
                bins[v1 >> 2] += 1
                if needWaveform {
                    let r0 = rows - 1 - min(rows - 1, (v0 * rows) >> 8)
                    let r1 = rows - 1 - min(rows - 1, (v1 * rows) >> 8)
                    counts[r0 * cols + col] += 1
                    counts[r1 * cols + col] += 1
                }
                if v0 >= 250 { c += 1 }
                if v1 >= 250 { c += 1 }
            }
        }

        let clip = n > 0 ? Float(c) / Float(n) : 0
        let peak = max(1, bins.max() ?? 0)
        guard needWaveform else {
            return (clip, bins.map { sqrt($0 / peak) }, nil)
        }
        let norm = max(1, Float(ySteps * 2) * 0.14)

        var rgba = [UInt8](repeating: 0, count: cols * rows * 4)
        for r in 0..<rows {
            let hot = r < 2 && clip > 0.002
            let rowOff = r * cols
            for col in 0..<cols {
                let cnt = counts[rowOff + col]
                guard cnt > 0 else { continue }
                let intensity = min(1.0, pow(Float(cnt) / norm, 0.55))
                let a = UInt8(min(255, Int((intensity * 245).rounded())))
                let idx = (rowOff + col) * 4
                if hot {
                    rgba[idx] = a
                    rgba[idx + 1] = UInt8(Int(a) * 149 / 255)
                    rgba[idx + 2] = 0
                    rgba[idx + 3] = a
                } else {
                    rgba[idx] = a
                    rgba[idx + 1] = a
                    rgba[idx + 2] = a
                    rgba[idx + 3] = a
                }
            }
        }

        let waveImg: UIImage? = rgba.withUnsafeBytes { ptr in
            guard let provider = CGDataProvider(data: Data(ptr) as CFData),
                  let cg = CGImage(
                    width: cols,
                    height: rows,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: cols * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: true,
                    intent: .defaultIntent
                  ) else { return nil }
            return UIImage(cgImage: cg)
        }

        return (
            clip,
            bins.map { sqrt($0 / peak) },
            waveImg
        )
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { redraw() }

    func draw(in view: MTKView) {
        redraw()
    }

    /// Encodes and presents the live Metal preview off the main thread directly into the CAMetalLayer.
    private func renderToMetalLayer() {
        guard !Developer.isInBackground else { return }
        let (img, d, raw, peaking, zebra, phase) = snapshot()
        guard let img, img.extent.width > 0, img.extent.height > 0,
              let ml = metalLayer, let drawable = ml.nextDrawable(), let cb = commandQueue.makeCommandBuffer() else { return }
        let styled = LookOps.apply(d.look, to: Self.adjusted(img, d, raw: raw), grain: d.grain)
        let ds = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        guard ds.width > 0, ds.height > 0 else { return }
        let s = max(ds.width / img.extent.width, ds.height / img.extent.height)
        var t = styled.transformed(by: CGAffineTransform(scaleX: s, y: s))
        t = t.transformed(by: CGAffineTransform(translationX: (ds.width - t.extent.width) / 2 - t.extent.minX, y: (ds.height - t.extent.height) / 2 - t.extent.minY))
        let outRect = CGRect(origin: .zero, size: ds)
        var finalImg = t.cropped(to: outRect)
        if peaking, let k = PLKernels.focusPeaking {
            let color = CIVector(x: 1.0, y: 0.24, z: 0.16, w: 1.0)
            finalImg = k.apply(extent: outRect, roiCallback: { _, r in r.insetBy(dx: -2, dy: -2) },
                               arguments: [finalImg.clampedToExtent(), Float(0.26), color]) ?? finalImg
        }
        if zebra, let k = PLKernels.highlightZebra {
            finalImg = k.apply(extent: outRect, roiCallback: { _, r in r },
                               arguments: [finalImg, Float(0.95), phase]) ?? finalImg
        }
        let dest = CIRenderDestination(width: Int(ds.width), height: Int(ds.height), pixelFormat: ml.pixelFormat, commandBuffer: cb) { drawable.texture }
        dest.colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
        do {
            _ = try ctx.startTask(toRender: finalImg, to: dest)
        } catch {
            return
        }
        cb.present(drawable)
        cb.commit()
    }
}

struct PreviewSurface: UIViewRepresentable {
    let preview: LivePreview
    var captureEnabled: Bool = true
    var onTap: (CGPoint, CGSize) -> Void
    var onCapture: () -> Void = {}

    func makeUIView(context: Context) -> MTKView {
        let v = preview.makeView()
        v.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:))))
        let coord = context.coordinator
        let interaction = AVCaptureEventInteraction { [weak coord] event in
            if event.phase == .ended {
                coord?.onCapture()
            }
        }
        interaction.isEnabled = captureEnabled
        v.addInteraction(interaction)
        coord.interaction = interaction
        return v
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onCapture = onCapture
        context.coordinator.interaction?.isEnabled = captureEnabled
    }

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap, onCapture: onCapture) }

    final class Coordinator: NSObject {
        var onTap: (CGPoint, CGSize) -> Void
        var onCapture: () -> Void
        var interaction: AVCaptureEventInteraction?
        init(onTap: @escaping (CGPoint, CGSize) -> Void, onCapture: @escaping () -> Void) {
            self.onTap = onTap
            self.onCapture = onCapture
        }
        @objc func tap(_ g: UITapGestureRecognizer) { if let v = g.view { onTap(g.location(in: v), v.bounds.size) } }
    }
}
