import AVFoundation
import CoreImage
import MetalKit
import SwiftUI

/// Video frames → look LUT → Metal view, so the viewfinder shows the chosen look (GR etc.).
final class LivePreview: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, MTKViewDelegate, @unchecked Sendable {
    let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "pixellab.preview")
    private let device = MTLCreateSystemDefaultDevice()!
    private lazy var commandQueue = device.makeCommandQueue()!
    private lazy var ctx = CIContext(mtlDevice: device, options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!, .cacheIntermediates: false])
    private let lock = NSLock()
    private var frame: CIImage?
    private var _look: Look = .natural
    weak var view: MTKView?

    var look: Look {
        get { lock.lock(); defer { lock.unlock() }; return _look }
        set { lock.lock(); _look = newValue; lock.unlock(); redraw() }
    }
    /// Live highlight-clipping fraction of the latest preview frame (0…1).
    var onClip: ((Float) -> Void)?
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

    func redraw() { DispatchQueue.main.async { [weak self] in self?.view?.draw() } }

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
        lock.lock(); frame = img; lock.unlock()
        frameCount += 1
        if frameCount % 10 == 0, let cb = onClip { cb(Self.clipFraction(pb)) }
        DispatchQueue.main.async { [weak self] in self?.view?.draw() }
    }

    /// Share of luma samples at the top of the range (full-range 8-bit Y plane, sparse sampling).
    static func clipFraction(_ pb: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return 0 }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = base.assumingMemoryBound(to: UInt8.self)
        var n = 0, c = 0
        for y in stride(from: 0, to: h, by: 8) {
            let row = p + y * bpr
            for x in stride(from: 0, to: w, by: 8) { n += 1; if row[x] >= 250 { c += 1 } }
        }
        return n > 0 ? Float(c) / Float(n) : 0
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { redraw() }

    func draw(in view: MTKView) {
        lock.lock(); let img = frame; let lk = _look; lock.unlock()
        guard let img, let drawable = view.currentDrawable, let cb = commandQueue.makeCommandBuffer() else { return }
        let styled = LookOps.apply(lk, to: img, spatial: false)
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
    var onTap: (CGPoint, CGSize) -> Void
    func makeUIView(context: Context) -> MTKView {
        let v = preview.makeView()
        v.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:))))
        return v
    }
    func updateUIView(_ uiView: MTKView, context: Context) { context.coordinator.onTap = onTap }
    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }
    final class Coordinator: NSObject {
        var onTap: (CGPoint, CGSize) -> Void
        init(onTap: @escaping (CGPoint, CGSize) -> Void) { self.onTap = onTap }
        @objc func tap(_ g: UITapGestureRecognizer) { if let v = g.view { onTap(g.location(in: v), v.bounds.size) } }
    }
}
