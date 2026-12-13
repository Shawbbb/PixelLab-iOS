import AVFoundation
import AVKit
import CoreImage
import MetalKit
import SwiftUI

/// Video frames → look LUT → Metal view, so the viewfinder shows the chosen look (GR etc.).
final class LivePreview: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, MTKViewDelegate, @unchecked Sendable {
    let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "pixellab.preview")
    private let device = MTLCreateSystemDefaultDevice()!
    private lazy var commandQueue = device.makeCommandQueue()!
    private let ctx = Developer.ctx
    private lazy var thumbCtx = CIContext(mtlDevice: device, options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: true,
    ])
    private let lock = NSLock()
    private var frame: CIImage?
    private var settings = DevelopSettings()
    private var zoom: CGFloat = 1
    private var raw = true
    private var pending = false
    private var scopeVisible = true
    weak var view: MTKView?

    func setScopeVisible(_ visible: Bool) {
        lock.lock()
        scopeVisible = visible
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

    private func snapshot() -> (CIImage?, DevelopSettings, Bool) {
        lock.lock()
        let image = frame, d = settings, z = zoom, isRaw = raw
        lock.unlock()
        return (image.map { Developer.cropTo($0, zoom: z, aspect: nil) }, d, isRaw)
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
        let (image, d, raw) = snapshot()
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
    /// Live highlight-clipping fraction, 64-bin histogram, and 64×24 luma waveform of the latest preview frame.
    var onScope: ((Float, [Float], [Float]) -> Void)?
    static let waveCols = 64
    static let waveRows = 24
    private var frameCount = 0

    override init() {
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
        DispatchQueue.main.async { [weak self] in self?.view?.draw() }
    }

    /// Loads LUTs and renders each look once on a tiny image so the first real frame doesn't stall.
    func warm(_ looks: [Look]) {
        let tiny = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        var px = [UInt8](repeating: 0, count: 8 * 8 * 4)
        for l in looks {
            ctx.render(LookOps.apply(l, to: tiny, spatial: false), toBitmap: &px, rowBytes: 32, bounds: tiny.extent, format: .RGBA8, colorSpace: nil)
        }
    }

    func redraw() {
        lock.lock()
        let schedule = !pending
        pending = true
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.pending = false; self.lock.unlock()
            self.view?.draw()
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
        (v.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        view = v
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.redraw() }
        return v
    }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let img = CIImage(cvPixelBuffer: pb)
        lock.lock(); frame = img; let z = zoom; let showScope = scopeVisible; let schedule = !pending; pending = true; lock.unlock()
        frameCount += 1
        if let cb = onScope {
            if showScope && frameCount % 2 == 0 {
                let (clip, bins, wave) = Self.scope(pb, zoom: z)
                cb(clip, bins, wave)
            } else if !showScope && frameCount % 12 == 0 {
                let (clip, _, _) = Self.scope(pb, zoom: z)
                cb(clip, [], [])
            }
        }
        if schedule {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock(); self.pending = false; self.lock.unlock()
                self.view?.draw()
            }
        }
    }

    /// Share of luma samples at the top of the range (full-range 8-bit Y plane, sparse sampling).
    static func histogram(_ pb: CVPixelBuffer, zoom: CGFloat = 1) -> (Float, [Float]) {
        let s = scope(pb, zoom: zoom)
        return (s.clip, s.bins)
    }

    /// Computes clip fraction, 64-bin luma histogram, and 64×24 luma waveform in a single pass.
    static func scope(_ pb: CVPixelBuffer, zoom: CGFloat = 1) -> (clip: Float, bins: [Float], wave: [Float]) {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return (0, [], []) }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = base.assumingMemoryBound(to: UInt8.self)
        let cols = waveCols, rows = waveRows
        var n = 0, c = 0
        var bins = [Float](repeating: 0, count: 64)
        var wave = [Float](repeating: 0, count: cols * rows)
        let dx = Int(CGFloat(w) * (1 - 1 / zoom) / 2), dy = Int(CGFloat(h) * (1 - 1 / zoom) / 2)
        let cropW = max(1, w - 2 * dx)
        let ySteps = max(1, (h - 2 * dy) / 8)
        for y in stride(from: dy, to: h - dy, by: 8) {
            let row = p + y * bpr
            for x in stride(from: dx, to: w - dx, by: 8) {
                let v = Int(row[x])
                n += 1
                bins[v >> 2] += 1
                let col = min(cols - 1, (x - dx) * cols / cropW)
                let r = min(rows - 1, (v * rows) >> 8)
                wave[col * rows + r] += 1
                if v >= 250 { c += 1 }
            }
        }
        let peak = max(1, bins.max() ?? 0)
        let norm = max(1, Float(ySteps) * 0.28)
        return (
            n > 0 ? Float(c) / Float(n) : 0,
            bins.map { sqrt($0 / peak) },
            wave.map { min(1, sqrt($0 / norm)) }
        )
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { redraw() }

    func draw(in view: MTKView) {
        let (img, d, raw) = snapshot()
        guard let img, let drawable = view.currentDrawable, let cb = commandQueue.makeCommandBuffer() else { return }
        let styled = LookOps.apply(d.look, to: Self.adjusted(img, d, raw: raw), grain: d.grain)
        let ds = view.drawableSize
        // aspect fill
        let s = max(ds.width / img.extent.width, ds.height / img.extent.height)
        var t = styled.transformed(by: CGAffineTransform(scaleX: s, y: s))
        t = t.transformed(by: CGAffineTransform(translationX: (ds.width - t.extent.width) / 2 - t.extent.minX, y: (ds.height - t.extent.height) / 2 - t.extent.minY))
        let dest = CIRenderDestination(width: Int(ds.width), height: Int(ds.height), pixelFormat: view.colorPixelFormat, commandBuffer: cb) { drawable.texture }
        dest.colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
        _ = try? ctx.startTask(toClear: dest)
        _ = try? ctx.startTask(toRender: t.cropped(to: CGRect(origin: .zero, size: ds)), to: dest)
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
