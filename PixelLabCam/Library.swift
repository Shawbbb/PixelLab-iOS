import SwiftUI
import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers

extension Look {
    static var choices: [Look] { [.natural] + GRLooks.shared.entries.map { .gr($0.id) } }
}

// MARK: - True EDR / HDR Image View (iOS 17+ UIImageReader + preferredImageDynamicRange = .high)

// Keep pan/zoom on UIKit's scrolling path. Only a one-finger pull at fit
// scale sends interactive dismissal progress back to the SwiftUI pager.
private struct RAWPreview: UIViewRepresentable {
    let image: UIImage?
    let url: URL
    let top: CGFloat
    let bottom: CGFloat
    let active: Bool
    let animateInsets: Bool

    final class Surface: UIView {
        let photo = PhotoScrollView()
        var top: CGFloat = 0
        var active: Bool = false
        var targetBottom: CGFloat = 0

        init() {
            super.init(frame: .zero)
            backgroundColor = .black
            addSubview(photo)
            photo.topEdgeEffect.style = .soft
            photo.topEdgeEffect.isHidden = true
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            photo.frame = bounds
            let desiredTop: CGFloat = active ? (top + 6) : 0
            let desiredBottom: CGFloat = active ? targetBottom : 0
            photo.setPreviewInsets(top: desiredTop, bottom: desiredBottom, animated: false)
        }

        func applyInsets(top: CGFloat, bottom: CGFloat, active: Bool, animated: Bool) {
            let changed = (self.top != top || self.active != active || self.targetBottom != bottom)
            self.top = top
            self.active = active
            self.targetBottom = bottom
            guard changed else { return }
            if bounds.width > 0 {
                let desiredTop: CGFloat = active ? (top + 6) : 0
                let desiredBottom: CGFloat = active ? bottom : 0
                photo.setPreviewInsets(top: desiredTop, bottom: desiredBottom, animated: animated)
            } else {
                setNeedsLayout()
            }
        }
    }

    func makeUIView(context: Context) -> Surface { Surface() }

    func updateUIView(_ surface: Surface, context: Context) {
        if let image {
            surface.photo.configure(image, url: url, viewport: nil, hdrAmount: 1, onPull: nil)
        }
        surface.applyInsets(top: top, bottom: bottom, active: active, animated: animateInsets)
    }
}

final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
    private let canvas = UIView()
    // Keep HDR strictly underneath and always opaque (alpha = 1.0).
    // Fade the SDR `base` layer on top (1 -> 0) so Core Animation never forces
    // the HDR image through an 8-bit SDR off-screen blending group (zero flash!).
    private let hdr = UIImageView()
    private let base = UIImageView()
    private var url: URL?
    private var viewport: CGSize?
    private var lastSize = CGSize.zero
    private var hdrReady = false
    // Keep a full-screen scroll surface. The list only affects the fit scale.
    // Freeze that scale while inspecting a detail, even if the list moves.
    private var previewTop: CGFloat = 0
    private var previewBottom: CGFloat = 0

    func setPreviewInsets(top: CGFloat, bottom: CGFloat, animated: Bool) {
        guard abs(previewTop - top) > 0.5 || abs(previewBottom - bottom) > 0.5 else { return }
        previewTop = top
        previewBottom = bottom
        guard zoomScale == minimumZoomScale else { return }
        let apply = {
            self.contentInset.top = top
            self.contentInset.bottom = bottom
            if self.atRest {
                self.contentOffset = CGPoint(x: 0, y: -top)
            }
            self.lastSize = .zero
            self.layoutSubviews()
        }
        if animated && bounds.width > 0 && (base.image != nil || hdr.image != nil) {
            let duration = UIAccessibility.isReduceMotionEnabled ? 0.14 : 0.38
            UIView.animate(springDuration: duration, bounce: 0.04, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                apply()
            }
        } else {
            apply()
        }
    }
    private var onTap: (() -> Void)?

    var atRest: Bool {
        zoomScale == minimumZoomScale && !isZooming && !isZoomBouncing &&
        !isDecelerating && !isZoomAnimating
    }

    init() {
        super.init(frame: .zero)
        delegate = self
        maximumZoomScale = 6
        // Leave horizontal and downward pans to the pager and the pull
        // recognizer until a pinch or double tap actually enlarges the image.
        panGestureRecognizer.isEnabled = false
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        delaysContentTouches = false
        canvas.clipsToBounds = true
        addSubview(canvas)
        hdr.preferredImageDynamicRange = .high
        base.preferredImageDynamicRange = .standard
        for layer in [hdr, base] {
            layer.contentMode = .scaleAspectFill
            layer.clipsToBounds = true
            layer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            canvas.addSubview(layer)
        }
        hdr.alpha = 1
        base.alpha = 1
        let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: tap)
        addGestureRecognizer(singleTap)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ image: UIImage, url: URL, viewport: CGSize?, hdrAmount: CGFloat,
                   isHDRReady: Bool = true,
                   onPull: ((CGFloat, Bool) -> Void)? = nil, onTap: (() -> Void)? = nil) {
        self.onTap = onTap
        let urlChanged = self.url != url
        if urlChanged {
            self.url = url
            setZoomScale(1, animated: false)
            panGestureRecognizer.isEnabled = false
            hdrReady = false
            lastSize = .zero
        }
        if self.viewport != viewport {
            self.viewport = viewport
            lastSize = .zero
        }

        let currentImage = base.image ?? hdr.image
        if currentImage !== image || self.hdrReady != isHDRReady {
            if let old = currentImage?.size, old.height > 0, image.size.height > 0 {
                let oldAspect = old.width / old.height
                let newAspect = image.size.width / image.size.height
                if abs(oldAspect - newAspect) > 0.02 { lastSize = .zero }
            } else {
                lastSize = .zero
            }
            self.hdrReady = isHDRReady
            if isHDRReady {
                hdr.image = image
                base.image = image
            } else {
                base.image = image
                if urlChanged { hdr.image = nil }
            }
        }

        let targetBaseAlpha: CGFloat = isHDRReady ? (1 - min(1, max(0, hdrAmount))) : 1
        if abs(base.alpha - targetBaseAlpha) > 0.005 {
            if !urlChanged && window != nil && targetBaseAlpha == 0 {
                let animator = UIViewPropertyAnimator(
                    duration: UIAccessibility.isReduceMotionEnabled ? 0.16 : 0.42,
                    controlPoint1: CGPoint(x: 0.22, y: 1.0),
                    controlPoint2: CGPoint(x: 0.36, y: 1.0)
                ) {
                    self.base.alpha = 0
                }
                animator.isUserInteractionEnabled = true
                animator.startAnimation()
            } else {
                base.layer.removeAllAnimations()
                base.alpha = targetBaseAlpha
            }
        }
        if atRest && panGestureRecognizer.isEnabled { panGestureRecognizer.isEnabled = false }
        if lastSize == .zero { setNeedsLayout() }
    }

    private func fittedRect(for size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0,
              let photo = (base.image ?? hdr.image)?.size, photo.width > 0, photo.height > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        let area = viewport ?? CGSize(width: size.width, height: max(1, size.height - contentInset.top - contentInset.bottom))
        let fit = min(area.width / photo.width, area.height / photo.height)
        let fitted = CGSize(width: min(size.width, photo.width * fit),
                            height: min(size.height, photo.height * fit))
        let height = size.height - contentInset.top - contentInset.bottom
        return CGRect(x: (size.width - fitted.width) / 2,
                      y: (height - fitted.height) / 2,
                      width: fitted.width, height: fitted.height)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { centerPhoto() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // UIKit can reactivate its pan when the scroll view enters a window.
        // Keep the independent pinch recognizer available at minimum scale.
        if atRest && panGestureRecognizer.isEnabled { panGestureRecognizer.isEnabled = false }
        let size = bounds.size
        if zoomScale == minimumZoomScale && (contentInset.bottom != previewBottom || contentInset.top != previewTop) {
            contentInset.top = previewTop
            contentInset.bottom = previewBottom
            lastSize = .zero
        }
        guard size != lastSize, size.width > 0, size.height > 0,
              let photo = (base.image ?? hdr.image)?.size, photo.width > 0, photo.height > 0 else { return }
        lastSize = size

        let dest = fittedRect(for: size)
        canvas.bounds = CGRect(origin: .zero, size: dest.size)
        base.frame = canvas.bounds
        hdr.frame = canvas.bounds
        contentSize = canvas.frame.size
        clipsToBounds = (contentInset.top > 0 || contentInset.bottom > 0 || zoomScale > minimumZoomScale)
        if atRest && contentOffset.y != -contentInset.top {
            contentOffset.y = -contentInset.top
        }
        centerPhoto()
    }

    private func centerPhoto() {
        let lift = min(1, max(0, zoomScale - minimumZoomScale))
        let hasInsets = contentInset.top > 0 || contentInset.bottom > 0
        let centerY: CGFloat
        if !hasInsets && zoomScale == minimumZoomScale, let win = window {
            // Always center at the physical window midpoint so NavigationStack / TabView
            // safe-area inset changes never shift the photo vertically on open or chrome toggle.
            centerY = convert(CGPoint(x: win.bounds.midX, y: win.bounds.midY), from: win).y
        } else {
            let height = bounds.height - contentInset.top - contentInset.bottom * (1 - lift)
            centerY = max(height, contentSize.height) / 2
        }
        let center = CGPoint(x: max(bounds.width, contentSize.width) / 2, y: centerY)
        if canvas.center != center { canvas.center = center }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard contentInset.top > 0 else { return }
        // At fit the controls sit over pure black. Only the real, panned
        // image can contribute to the system's soft scroll edge.
        let hidden = canvas.frame.minY - contentOffset.y >= contentInset.top - 0.5 ||
            zoomScale <= minimumZoomScale
        if topEdgeEffect.isHidden != hidden { topEdgeEffect.isHidden = hidden }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        panGestureRecognizer.isEnabled = true
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        panGestureRecognizer.isEnabled = scale > minimumZoomScale
        if scale <= minimumZoomScale { setNeedsLayout() }
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        clipsToBounds = (contentInset.top > 0 || contentInset.bottom > 0 || zoomScale > minimumZoomScale)
        centerPhoto()
        if zoomScale == minimumZoomScale && previewBottom != contentInset.bottom { setNeedsLayout() }
        if contentInset.top > 0 { scrollViewDidScroll(self) }
        // Consume horizontal drags even when a zoomed portrait still fits across.
        let enlarged = zoomScale > minimumZoomScale
        if alwaysBounceHorizontal != enlarged { alwaysBounceHorizontal = enlarged }
        if !isZooming && !isZoomAnimating { panGestureRecognizer.isEnabled = enlarged }
    }

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === panGestureRecognizer && atRest && gesture.numberOfTouches < 2 {
            return false
        }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    @objc private func handleSingleTap() {
        onTap?()
    }

    @objc private func doubleTap(_ tap: UITapGestureRecognizer) {
        let duration = UIAccessibility.isReduceMotionEnabled ? 0.16 : 0.38
        if zoomScale > minimumZoomScale {
            UIView.animate(springDuration: duration, bounce: 0.0, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.setZoomScale(self.minimumZoomScale, animated: false)
                self.layoutIfNeeded()
            }
        } else {
            let p = tap.location(in: canvas)
            guard canvas.bounds.contains(p) else { return }
            let scale = min(maximumZoomScale, max(2, bounds.width / canvas.bounds.width,
                                                   bounds.height / canvas.bounds.height))
            let w = bounds.width / scale, h = bounds.height / scale
            let targetRect = CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h)
            UIView.animate(springDuration: duration, bounce: 0.0, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.zoom(to: targetRect, animated: false)
                self.layoutIfNeeded()
            }
        }
    }
}

enum HDRLoader {
    private static let thumbCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 260
        c.totalCostLimit = 96 * 1024 * 1024
        return c
    }()

    private static func imageCost(_ img: UIImage) -> Int {
        guard let cg = img.cgImage else { return 400_000 }
        return cg.bytesPerRow * cg.height
    }

    /// Bounded non-cooperative decode queues prevent VCPHEVC tile-decompression
    /// contention and Swift Concurrency cooperative thread pool starvation.
    private static let thumbQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.pixellab.thumbDecode"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInitiated
        return q
    }()

    private static let hdrQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.pixellab.hdrDecode"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()

    private static let diskCacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PLThumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static func diskCacheURL(for url: URL, size: Int) -> URL {
        let safe = url.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970).map { Int($0) } ?? 0
        return diskCacheDir.appendingPathComponent("\(safe)_\(mtime)_\(size).jpg")
    }

    /// Helper to run a cancellable blocking decode on a dedicated OperationQueue
    /// without ever touching Swift Concurrency's cooperative thread pool.
    private static func enqueueDecode(on queue: OperationQueue, _ work: @escaping () -> UIImage?) async -> UIImage? {
        if Task.isCancelled { return nil }
        let op = BlockOperation()
        let lock = NSLock()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                var resumed = false
                let finish: (UIImage?) -> Void = { img in
                    lock.lock()
                    let shouldResume = !resumed
                    resumed = true
                    lock.unlock()
                    if shouldResume { cont.resume(returning: img) }
                }
                op.addExecutionBlock {
                    if op.isCancelled { finish(nil); return }
                    let img = autoreleasepool { work() }
                    finish(img)
                }
                op.completionBlock = {
                    finish(nil)
                }
                queue.addOperation(op)
            }
        } onCancel: {
            op.cancel()
        }
    }

    /// Async HDR decode routed off the Swift cooperative thread pool.
    static func loadHDRAsync(from url: URL, maxSide: CGFloat = 2400) async -> UIImage? {
        await enqueueDecode(on: hdrQueue) { loadHDR(from: url, maxSide: maxSide) }
    }

    /// Async SDR thumbnail decode routed through the bounded queue + disk cache.
    static func loadThumbnailSDRAsync(from url: URL, size: Int, vertical: Bool = false) async -> UIImage? {
        let key = "\(url.path)#\(size)#\(vertical ? "v" : "n")" as NSString
        if let cached = thumbCache.object(forKey: key) { return cached }
        return await enqueueDecode(on: thumbQueue) { loadThumbnailSDR(from: url, size: size, vertical: vertical) }
    }

    /// Decodes a HEIC file preserving its ISO / Apple HDR Gain Map for true EDR display (detail view only).
    static func loadHDR(from url: URL, maxSide: CGFloat = 2400) -> UIImage? {
        #if !targetEnvironment(simulator)
        var cfg = UIImageReader.Configuration()
        cfg.prefersHighDynamicRange = true
        cfg.preparesImagesForDisplay = false
        if maxSide > 0 { cfg.preferredThumbnailSize = CGSize(width: maxSide, height: maxSide) }
        if let img = UIImageReader(configuration: cfg).image(contentsOf: url) {
            return img
        }
        #endif
        return loadThumbnailSDR(from: url, size: Int(maxSide))
    }

    static func loadHDR(from data: Data) -> UIImage? {
        #if !targetEnvironment(simulator)
        var cfg = UIImageReader.Configuration()
        cfg.prefersHighDynamicRange = true
        cfg.preparesImagesForDisplay = false
        if let img = UIImageReader(configuration: cfg).image(data: data) {
            return img
        }
        #endif
        return UIImage(data: data)
    }

    /// Pure RAM lookup safe for synchronous SwiftUI `body` and 120Hz `CADisplayLink` paths (zero disk I/O).
    static func memoryCachedThumbnail(_ url: URL) -> UIImage? {
        thumbCache.object(forKey: "\(url.path)#320#n" as NSString)
    }

    static func cachedThumbnail(_ url: URL) -> UIImage? {
        let key = "\(url.path)#320#n" as NSString
        if let hit = thumbCache.object(forKey: key) { return hit }
        // Fast ~0.3ms fallback to tiny 15KB disk JPEG cache so opening a photo
        // never shows a loading spinner even if NSCache evicted the entry.
        for size in [320, 480] {
            let diskURL = diskCacheURL(for: url, size: size)
            if let data = try? Data(contentsOf: diskURL), let img = UIImage(data: data) {
                thumbCache.setObject(img, forKey: key, cost: imageCost(img))
                return img
            }
        }
        return nil
    }

    /// Fast cached SDR thumbnail (RAM + disk JPEG cache) for instant 120fps scrolling.
    static func loadThumbnailSDR(from url: URL, size: Int, vertical: Bool = false) -> UIImage? {
        let key = "\(url.path)#\(size)#\(vertical ? "v" : "n")" as NSString
        if size <= 512, let cached = thumbCache.object(forKey: key) { return cached }

        let diskURL = diskCacheURL(for: url, size: size)
        if size <= 512, let data = try? Data(contentsOf: diskURL), let diskImg = UIImage(data: data) {
            if vertical && size == 480 {
                thumbCache.setObject(diskImg, forKey: "\(url.path)#320#n" as NSString, cost: imageCost(diskImg))
            }
            let img = vertical ? diskImg.sensorOrientedVertical() : diskImg
            thumbCache.setObject(img, forKey: key, cost: imageCost(img))
            return img
        }

        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: size,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let original = UIImage(cgImage: cg)
        if size <= 512 {
            if let jpeg = original.jpegData(compressionQuality: 0.86) {
                try? jpeg.write(to: diskURL, options: .atomic)
            }
            if vertical && size == 480 {
                thumbCache.setObject(original, forKey: "\(url.path)#320#n" as NSString, cost: imageCost(original))
            }
            let img = vertical ? original.sensorOrientedVertical() : original
            thumbCache.setObject(img, forKey: key, cost: imageCost(img))
            return img
        }
        return vertical ? original.sensorOrientedVertical() : original
    }
}

extension UIImage {
    /// Rotates landscape images 90° clockwise so every filmstrip frame shares the unified vertical 3:2 CMOS orientation.
    func sensorOrientedVertical() -> UIImage {
        guard size.width > size.height * 1.02 else { return self }
        guard let cg = cgImage else { return self }
        let nextOrient: UIImage.Orientation
        switch imageOrientation {
        case .up: nextOrient = .right
        case .right: nextOrient = .down
        case .down: nextOrient = .left
        case .left: nextOrient = .up
        case .upMirrored: nextOrient = .rightMirrored
        case .rightMirrored: nextOrient = .downMirrored
        case .downMirrored: nextOrient = .leftMirrored
        case .leftMirrored: nextOrient = .upMirrored
        @unknown default: nextOrient = .right
        }
        return UIImage(cgImage: cg, scale: scale, orientation: nextOrient)
    }
}

// MARK: - Look Picker

struct LookPicker: View {
    let preview: LivePreview
    @Binding var selection: Look
    @State private var samples = [Look: UIImage]()
    @Environment(\.dismiss) var dismiss
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 14)], spacing: 16) {
                    ForEach(Look.choices) { look in
                        let selected = selection == look
                        Button {
                            selection = look
                            dismiss()
                        } label: {
                            VStack(spacing: 6) {
                                Color.white.opacity(0.06).aspectRatio(1, contentMode: .fit)
                                    .overlay {
                                        if let image = samples[look] {
                                            Image(uiImage: image).resizable().scaledToFill()
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12)
                                            .stroke(selected ? .yellow : .white.opacity(0.12), lineWidth: selected ? 2 : 0.75)
                                    )
                                Text(look.label)
                                    .font(.caption.weight(selected ? .bold : .medium))
                                    .foregroundStyle(selected ? .yellow : .white.opacity(0.85))
                            }
                        }.accessibilityIdentifier("look-" + look.id)
                    }
                }.padding()
            }
            .background(Color.black)
            .navigationTitle("影像风格").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.yellow)
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            let looks = Look.choices
            while !Task.isCancelled {
                let batch = await Task.detached(priority: .userInitiated) { [preview] in preview.thumbnails(looks) }.value
                guard !Task.isCancelled else { break }
                if !batch.isEmpty { samples = batch }
                try? await Task.sleep(for: .milliseconds(66))
            }
        }
    }
}

// MARK: - Recipe & Multi-Version Shot Model

struct Recipe: Codable {
    var settings: DevelopSettings
    var pro: Bool
    var front: Bool
    var zoom: CGFloat
    var lensID: String?
    var crop: CGFloat?
    var mirrored: Bool
    var exposures: [Double]

    init(_ job: CaptureJob) {
        settings = job.develop
        pro = job.pipeline == .proRAW
        front = job.lens.isFront
        zoom = job.lens.cropZoom
        lensID = job.lens.id
        crop = job.crop
        mirrored = job.mirrored
        exposures = job.rawFrames.map(\.exposure)
    }
    var lens: Lens {
        switch lensID {
        case Lens.ultraWide.id: .ultraWide
        case Lens.tele3x.id: .tele3x
        case Lens.frontFallback.id: .frontFallback
        default: front ? .front : (zoom == 2 ? .back2x : .back1x)
        }
    }
    func store(nextTo url: URL) throws {
        try JSONEncoder().encode(self).write(to: url.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
    }
}

struct ShotVersion: Identifiable, Hashable {
    let url: URL
    let label: String
    let order: Int
    var id: URL { url }
    var recipe: Recipe? {
        guard let data = try? Data(contentsOf: url.deletingPathExtension().appendingPathExtension("json")) else { return nil }
        return try? JSONDecoder().decode(Recipe.self, from: data)
    }
}

struct Shot: Identifiable, Hashable {
    let id: URL
    var versions: [ShotVersion] = []
    var hasRaw: Bool = false

    var stem: URL { id.deletingPathExtension() }
    var baseStemName: String { Self.baseStem(of: id) }
    var baseStemURL: URL { id.deletingLastPathComponent().appendingPathComponent(baseStemName) }
    var raw: URL { baseStemURL.appendingPathExtension("dng") }
    var displayURL: URL { versions.last?.url ?? id }
    var recipe: Recipe? {
        if let v = versions.last?.recipe { return v }
        guard let data = try? Data(contentsOf: baseStemURL.appendingPathExtension("json")) else { return nil }
        return try? JSONDecoder().decode(Recipe.self, from: data)
    }

    static func baseStem(of url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        if let range = name.range(of: #"_v\d+$"#, options: .regularExpression) {
            return String(name[..<range.lowerBound])
        }
        return name
    }

    private static func versionOrder(of url: URL) -> (Int, String) {
        let name = url.deletingPathExtension().lastPathComponent
        if let range = name.range(of: #"_v(\d+)$"#, options: .regularExpression) {
            let numStr = name[range].dropFirst(2)
            let n = Int(numStr) ?? 2
            return (n, "v\(n)")
        }
        return (1, "原片")
    }

    /// Groups all versions (`<base>.heic`, `<base>_v2.heic`, …) under one Shot and sorts strictly
    /// by original capture timestamp (`PL_yyyyMMdd_HHmmss`, newest first).
    static func list() -> [Shot] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: Developer.docs, includingPropertiesForKeys: nil)) ?? []
        var dngStems = Set<String>()
        var grouped: [String: [URL]] = [:]
        for u in urls {
            let n = u.lastPathComponent
            guard n.hasPrefix("PL_") else { continue }
            let ext = u.pathExtension.lowercased()
            if ext == "dng" {
                dngStems.insert(u.deletingPathExtension().lastPathComponent)
            } else if ext == "heic" && !n.hasSuffix("_apple.heic") {
                grouped[baseStem(of: u), default: []].append(u)
            }
        }
        return grouped.keys.sorted(by: >).compactMap { base in
            guard let list = grouped[base], !list.isEmpty else { return nil }
            let vers = list.map { u -> ShotVersion in
                let (ord, lbl) = versionOrder(of: u)
                return ShotVersion(url: u, label: lbl, order: ord)
            }.sorted { $0.order < $1.order }
            let primaryURL = vers.first?.url ?? list[0]
            return Shot(id: primaryURL, versions: vers, hasRaw: dngStems.contains(base))
        }
    }

    func image(_ size: Int) -> UIImage? {
        HDRLoader.loadThumbnailSDR(from: displayURL, size: size)
    }

    func job(_ d: DevelopSettings) throws -> CaptureJob {
        let r = recipe
        let front = r?.front ?? baseStemName.contains("_front")
        let lens = r?.lens ?? (front ? Lens.front : .back1x)
        let job = CaptureJob(pipeline: (r?.pro ?? front) ? .proRAW : .raw, lens: lens,
                             develop: d, mirrored: r?.mirrored ?? false, crop: r?.crop)
        let data = try Data(contentsOf: raw, options: .mappedIfSafe)
        if let src = CGImageSourceCreateWithData(data as CFData, nil) {
            job.metadata = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] ?? [:]
        }
        job.rawFrames = [(data, r?.exposures.first ?? 0)]
        if let r {
            for i in r.exposures.indices.dropFirst() {
                let url = baseStemURL.deletingLastPathComponent().appendingPathComponent(baseStemName + "_b\(i).dng")
                job.rawFrames.append((try Data(contentsOf: url, options: .mappedIfSafe), r.exposures[i]))
            }
        }
        return job
    }
}

// MARK: - Photo Library (Grid Mode & Light Table Filmstrip Mode)

struct PhotoLibrary: View {
    @Environment(\.dismiss) var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("galleryStyle") private var galleryStyle: GalleryStyle = .grid
    @Namespace private var gridZoom
    @State private var openedPhoto: OpenedPhoto?
    @State private var activeGridID: URL?
    @State private var gridWidth: CGFloat = 0
    @State private var selectedVersion: URL?
    private struct OpenedPhoto: Identifiable, Hashable {
        let id: URL
    }
    private struct EditRequest: Identifiable, Hashable {
        let id = UUID()
        let shot: Shot
        let url: URL
        static func == (lhs: EditRequest, rhs: EditRequest) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    private var title: String {
        if zoomedFilmShot != nil { return "胶卷观片" }
        return galleryStyle == .filmstrip ? "胶卷看片台" : "照片与冲洗"
    }

    @State private var shots = [Shot]()
    @State private var loaded = false
    @State private var selecting = false
    @State private var selectedIDs: Set<URL> = []
    @State private var zoomedFilmShot: Shot? = nil
    @State private var rawEditShot: EditRequest? = nil

    private func switchGallery() {
        PLHaptics.selection()
        galleryStyle = galleryStyle == .grid ? .filmstrip : .grid
    }

    private func toggleSelectionMode() {
        PLHaptics.selection()
        withAnimation(.spring(duration: reduceMotion ? 0.14 : 0.28, bounce: 0.0)) {
            selecting.toggle()
            if !selecting { selectedIDs.removeAll() }
        }
    }

    private static let columns = 3
    private static let spacing: CGFloat = 3

    private func gridTile(_ shot: Shot) -> some View {
        let checked = selectedIDs.contains(shot.id)
        return Button {
            guard selecting else {
                selectedVersion = nil
                activeGridID = shot.id
                openedPhoto = OpenedPhoto(id: shot.id)
                return
            }
            PLHaptics.selection()
            withAnimation(.spring(duration: reduceMotion ? 0.12 : 0.24, bounce: 0.12)) {
                if checked { selectedIDs.remove(shot.id) } else { selectedIDs.insert(shot.id) }
            }
        } label: {
            Tile(shot: shot)
                .overlay(alignment: .bottomTrailing) {
                    if selecting {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 23, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(checked ? Color.black : .white, Color.yellow)
                            .background(.black.opacity(0.35), in: Circle())
                            .shadow(color: .black.opacity(0.45), radius: 1)
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .matchedTransitionSource(id: shot.id, in: gridZoom) { source in
            source.background(.clear)
        }
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityIdentifier("shot-" + shot.id.lastPathComponent)
        .id(shot.id)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if shots.isEmpty {
                    Color.black.ignoresSafeArea()
                        .overlay {
                            if loaded {
                                ContentUnavailableView("暂无照片", systemImage: "photo", description: Text("拍摄后可在这里查看，保留 DNG 可再次冲洗。"))
                            }
                        }
                } else if galleryStyle == .filmstrip {
                    FilmstripLightTableContainer(
                        shots: shots,
                        selecting: selecting,
                        selectedIDs: $selectedIDs,
                        zoomedShot: $zoomedFilmShot,
                        onOpenRawEdit: { shot in
                            rawEditShot = EditRequest(shot: shot, url: shot.displayURL)
                        }
                    )
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 1.06, anchor: .bottom)))
                    .zIndex(1)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: Self.columns), spacing: Self.spacing) {
                                ForEach(shots) { shot in
                                    gridTile(shot)
                                }
                            }
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
                            .gesture(GridBrush(enabled: selecting && openedPhoto == nil,
                                               width: gridWidth, columns: Self.columns, spacing: Self.spacing,
                                               shots: shots, selected: $selectedIDs))
                        }
                        .background(Color.black)
                        .onChange(of: activeGridID) { _, id in
                            if let id, openedPhoto != nil {
                                var tx = Transaction(animation: nil)
                                tx.disablesAnimations = true
                                withTransaction(tx) { proxy.scrollTo(id) }
                            }
                        }
                    }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
                }
            }
            .ignoresSafeArea(.container, edges: .bottom)
            .background(Color.black.ignoresSafeArea())
            .toolbar(.hidden, for: .bottomBar)
            .animation(.spring(duration: reduceMotion ? 0.18 : 0.42, bounce: 0.0), value: galleryStyle)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if zoomedFilmShot != nil {
                        Button {
                            PLHaptics.impact(.light)
                            withAnimation(.spring(duration: reduceMotion ? 0.16 : 0.36, bounce: 0.0)) { zoomedFilmShot = nil }
                        } label: {
                            Label("总览", systemImage: "chevron.left")
                        }
                    } else {
                        Button(action: switchGallery) {
                            Image(systemName: galleryStyle == .filmstrip ? "square.grid.3x3" : "film")
                        }
                        .accessibilityLabel("切换图库样式")
                        if !shots.isEmpty {
                            Button(selecting ? "取消(\(selectedIDs.count))" : "多选", action: toggleSelectionMode)
                                .font(.subheadline.weight(.medium))
                                .fixedSize()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if selecting, !selectedIDs.isEmpty {
                        ShareLink(items: shots.filter { selectedIDs.contains($0.id) }.map(\.displayURL)) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("分享选中照片")
                    } else if zoomedFilmShot == nil {
                        Button("完成") { dismiss() }
                            .fontWeight(.semibold)
                            .fixedSize()
                    }
                }
            }
            .navigationDestination(item: $rawEditShot) { request in
                Review(
                    shot: request.shot,
                    initialURL: request.url,
                    onVersionsChanged: { url in
                        Task {
                            let updated = await Task.detached(priority: .userInitiated) { Shot.list() }.value
                            shots = updated
                            if zoomedFilmShot?.id == request.shot.id {
                                zoomedFilmShot = updated.first { $0.id == request.shot.id }
                            }
                        }
                    }
                )
            }
            .task {
                let updated = await Task.detached(priority: .userInitiated) { Shot.list() }.value
                if updated != shots { shots = updated }
                loaded = true
            }
        }
        // Grid Detail presented in its own fullScreenCover + NavigationStack with native iOS Zoom Transition.
        // Avoids sibling navigationDestination conflicts and gives 100% native pull-to-dismiss at any angle.
        .fullScreenCover(item: $openedPhoto) { opened in
            GridReviewPager(
                shots: shots,
                activeID: $activeGridID,
                initialID: opened.id,
                selectedVersion: $selectedVersion,
                onVersionsChanged: { shotID, newURL in
                    Task {
                        let updated = await Task.detached(priority: .userInitiated) { Shot.list() }.value
                        shots = updated
                        if activeGridID == shotID { selectedVersion = newURL }
                    }
                }
            )
            .navigationTransition(.zoom(sourceID: activeGridID ?? opened.id, in: gridZoom))
        }
        // A detail swipe belongs to the inner zoom transition, even for a fast flick.
        .interactiveDismissDisabled(openedPhoto != nil || zoomedFilmShot != nil || rawEditShot != nil)
        .preferredColorScheme(.dark)
        .tint(.yellow)
    }

    /// Overview tile: fast cached SDR thumbnail only (zero HDR overhead in overview).
    struct Tile: View {
        let shot: Shot
        @State var image: UIImage?
        var body: some View {
            Color.white.opacity(0.08).aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image = image ?? HDRLoader.memoryCachedThumbnail(shot.displayURL) {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                }
                .clipped()
                .overlay(alignment: .bottomLeading) {
                    if shot.hasRaw {
                        Text("RAW")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.yellow)
                            .padding(4)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if shot.versions.count > 1 {
                        Text("\(shot.versions.count)版")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.72), in: Capsule())
                            .foregroundStyle(.white)
                            .padding(4)
                    }
                }
                .task(id: shot.displayURL) {
                    let url = shot.displayURL
                    if let cached = HDRLoader.memoryCachedThumbnail(url) {
                        image = cached
                        return
                    }
                    image = await HDRLoader.loadThumbnailSDRAsync(from: url, size: 320)
                }
        }
    }
}

// MARK: - Grid Detail Pager (True HDR Preview + Left/Right Swipe Between Photos)

/// The initial direction distinguishes a selection stroke from a normal scroll.
/// Apply the range to the original selection so reversing the drag restores it.
private struct GridBrush: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let width: CGFloat
    let columns: Int
    let spacing: CGFloat
    let shots: [Shot]
    @Binding var selected: Set<URL>

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var initial = Set<URL>()
        var start = 0
        var last: Int?
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y)
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView else { return false }
            return other === scroll.panGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        pan.isEnabled = enabled
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        pan.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard enabled, width > 0, !shots.isEmpty else { return }
        let state = context.coordinator
        let pitch = (width + spacing) / CGFloat(columns)
        func index(_ point: CGPoint) -> Int {
            let column = min(columns - 1, max(0, Int((point.x + spacing / 2) / pitch)))
            let row = max(0, Int((point.y + spacing / 2) / pitch))
            return min(shots.count - 1, row * columns + column)
        }
        let point = context.converter.localLocation
        switch pan.state {
        case .began:
            let d = context.converter.localTranslation ?? .zero
            state.start = index(CGPoint(x: point.x - d.x, y: point.y - d.y))
            state.initial = selected
            state.last = nil
            PLHaptics.selection()
        case .changed: break
        case .cancelled, .failed:
            selected = state.initial
            return
        default: return
        }
        let end = index(point)
        guard state.last != end, shots.indices.contains(state.start) else { return }
        state.last = end
        let range = min(state.start, end)...max(state.start, end)
        let ids = shots[range].map(\.id)
        selected = state.initial.contains(shots[state.start].id)
            ? state.initial.subtracting(ids) : state.initial.union(ids)
    }
}

/// Keep the current page and nearby neighbours decoded in an LRU window of 7
/// so rapid back-and-forth swiping never re-decodes or flashes SDR thumbnails.
@MainActor @Observable
private final class GridPhotoStore {
    private(set) var images: [URL: UIImage] = [:]

    func prepare(_ shots: [Shot], around id: URL) async {
        guard let index = shots.firstIndex(where: { $0.id == id }) else { return }
        let keepIndices = [index, index + 1, index - 1, index + 2, index - 2, index + 3, index - 3].filter { shots.indices.contains($0) }
        let keepURLs = Set(keepIndices.map { shots[$0].displayURL })
        images = images.filter { keepURLs.contains($0.key) }

        // Prioritize the active photo first, then ±1 and ±2 neighbours so rapid swipes never flash.
        let loadIndices = [index, index + 1, index - 1, index + 2, index - 2].filter { shots.indices.contains($0) }
        for i in loadIndices {
            guard !Task.isCancelled else { return }
            let url = shots[i].displayURL
            if images[url] != nil { continue }
            if let img = await HDRLoader.loadHDRAsync(from: url, maxSide: 2400) {
                guard !Task.isCancelled else { return }
                images[url] = img
            }
        }
    }
}

struct GridReviewPager: View {
    let shots: [Shot]
    @Binding var activeID: URL?
    let initialID: URL
    @Binding var selectedVersion: URL?
    let onVersionsChanged: (URL, URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentID: URL
    @State private var chromeHidden = false
    @State private var store = GridPhotoStore()
    @State private var versionImage: (url: URL, image: UIImage)?
    @State private var editRequest: EditTarget?

    private struct EditTarget: Identifiable, Hashable {
        let id = UUID()
        let shot: Shot
        let url: URL
        static func == (lhs: EditTarget, rhs: EditTarget) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    init(shots: [Shot], activeID: Binding<URL?>, initialID: URL,
         selectedVersion: Binding<URL?>, onVersionsChanged: @escaping (URL, URL) -> Void) {
        self.shots = shots
        self._activeID = activeID
        self.initialID = initialID
        self._selectedVersion = selectedVersion
        self.onVersionsChanged = onVersionsChanged
        self._currentID = State(initialValue: activeID.wrappedValue ?? initialID)
    }

    private var currentIndex: Int {
        shots.firstIndex(where: { $0.id == currentID }) ?? 0
    }
    private var current: Shot? {
        shots.indices.contains(currentIndex) ? shots[currentIndex] : shots.first
    }
    private var currentURL: URL? {
        guard let current else { return nil }
        return selectedVersion ?? current.displayURL
    }
    private var versions: [ShotVersion] {
        guard let current else { return [] }
        return current.versions.isEmpty ? [ShotVersion(url: current.id, label: "原片", order: 1)] : current.versions
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // Host TabView in an overlay over an ignoresSafeArea canvas so NavigationStack's
                // top bar inset NEVER pushes TabView down or shifts photo height during transitions.
                Color.black
                    .ignoresSafeArea()
                    .overlay {
                        TabView(selection: $currentID) {
                            ForEach(shots) { shot in
                                GridPageCell(
                                    shot: shot,
                                    selectedVersion: shot.id == currentID ? selectedVersion : nil,
                                    versionImage: shot.id == currentID ? versionImage : nil,
                                    store: store,
                                    onTap: {
                                        withAnimation(.spring(duration: reduceMotion ? 0.14 : 0.30, bounce: 0.0)) {
                                            chromeHidden.toggle()
                                        }
                                    }
                                )
                                .ignoresSafeArea()
                                .tag(shot.id)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                        .ignoresSafeArea()
                    }
                    .ignoresSafeArea()

                // Floating version pills (top) and RAW 冲洗 button (bottom)
                if let current {
                    VStack {
                        if versions.count > 1 {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(versions) { v in
                                        let sel = v.url == (currentURL ?? current.displayURL)
                                        Button {
                                            PLHaptics.selection()
                                            withAnimation(.spring(duration: reduceMotion ? 0.12 : 0.26, bounce: 0.08)) {
                                                selectedVersion = v.url
                                            }
                                        } label: {
                                            Text(v.label)
                                                .font(.system(size: 12, weight: sel ? .bold : .medium, design: .rounded))
                                                .foregroundStyle(sel ? .black : .white.opacity(0.9))
                                                .padding(.horizontal, 12).padding(.vertical, 5)
                                                .background(sel ? Color.yellow : Color.black.opacity(0.55), in: Capsule())
                                        }
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                            .padding(.top, 8)
                        }
                        Spacer()
                        Group {
                            if current.hasRaw {
                                Button("RAW 冲洗") {
                                    editRequest = EditTarget(shot: current, url: currentURL ?? current.displayURL)
                                }
                                .font(.subheadline.weight(.semibold))
                                .buttonStyle(.glassProminent)
                                .tint(.yellow)
                                .foregroundStyle(.black)
                                .accessibilityIdentifier("editRaw")
                            } else {
                                Text("没有配套 DNG，仅可查看成片")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(.black.opacity(0.55), in: Capsule())
                            }
                        }
                        .padding(.bottom, 16)
                    }
                    .opacity(chromeHidden ? 0 : 1)
                    .allowsHitTesting(!chromeHidden)
                }
            }
            .containerBackground(.black, for: .navigation)
            .navigationTitle(current?.baseStemName.prefix(18).replacingOccurrences(of: "PL_", with: "") ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar(chromeHidden ? .hidden : .visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                    }
                    .tint(.yellow)
                    .accessibilityLabel("返回照片与冲洗")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if let current {
                        ShareLink(item: currentURL ?? current.displayURL) {
                            Label("分享当前成片", systemImage: "square.and.arrow.up")
                        }
                        .labelStyle(.iconOnly)
                        .tint(.yellow)
                    }
                }
            }
            .navigationDestination(item: $editRequest) { req in
                Review(
                    shot: req.shot,
                    initialURL: req.url,
                    initialImage: (versionImage?.url == req.url ? versionImage?.image : nil) ?? store.images[req.url],
                    onVersionsChanged: { newURL in
                        onVersionsChanged(req.shot.id, newURL)
                    }
                )
            }
            .onChange(of: currentID) { _, id in
                selectedVersion = nil
                versionImage = nil
                activeID = id
            }
            .task(id: current?.displayURL ?? currentID) {
                await store.prepare(shots, around: currentID)
            }
            .task(id: currentURL) {
                guard let url = currentURL, let current, url != current.displayURL else { return }
                if let full = await HDRLoader.loadHDRAsync(from: url, maxSide: 2400) {
                    guard !Task.isCancelled else { return }
                    versionImage = (url, full)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.yellow)
    }
}

/// Isolated per-page cell that observes `GridPhotoStore` for its own URL only,
/// preventing neighbour decodes from rebuilding the entire `TabView` mid-swipe.
private struct GridPageCell: View {
    let shot: Shot
    let selectedVersion: URL?
    let versionImage: (url: URL, image: UIImage)?
    let store: GridPhotoStore
    let onTap: () -> Void
    @State private var asyncThumb: UIImage?

    var body: some View {
        let url = selectedVersion ?? shot.displayURL
        let full: UIImage? = {
            if url != shot.displayURL {
                return versionImage?.url == url ? versionImage?.image : nil
            }
            return store.images[url]
        }()
        let fallback = HDRLoader.memoryCachedThumbnail(url) ?? asyncThumb ?? store.images[shot.displayURL]
        PhotoZoomCanvas(
            image: full ?? fallback,
            url: url,
            isHDRReady: full != nil,
            onTap: onTap
        )
        .task(id: url) {
            if full == nil && HDRLoader.memoryCachedThumbnail(url) == nil {
                asyncThumb = await HDRLoader.loadThumbnailSDRAsync(from: url, size: 320)
            }
        }
    }
}

/// Thin UIViewRepresentable wrapping a single `PhotoScrollView` for one page of `TabView`.
private struct PhotoZoomCanvas: UIViewRepresentable {
    let image: UIImage?
    let url: URL
    let isHDRReady: Bool
    let onTap: () -> Void

    func makeUIView(context: Context) -> PhotoScrollView { PhotoScrollView() }

    func updateUIView(_ view: PhotoScrollView, context: Context) {
        guard let image else { return }
        // Pin viewport to the window/screen size so NavigationBar layout transitions
        // never shift or resize the photo height on open or chrome toggle.
        let screenSize = view.window?.bounds.size ?? UIScreen.main.bounds.size
        view.configure(image, url: url, viewport: screenSize,
                       hdrAmount: isHDRReady ? 1 : 0,
                       isHDRReady: isHDRReady,
                       onTap: onTap)
    }
}

// MARK: - Backlit contact sheet

/// All dimensions derive from the exposed area. A crop masks the gate, never stretches it.
private struct FilmLayout {
    let rows: Int
    let gate: CGFloat
    let largeGate: CGFloat
    let inset: CGFloat
    let top: CGFloat
    let gap: CGFloat
    var strip: CGFloat { gate * 1.4 }
    var pitch: CGFloat { gate * 1.56 }
    var advance: CGFloat { largeGate * 1.56 }

    init(_ size: CGSize) {
        let width = max(1, size.width - 48) / 2
        let height = max(1, size.height - 28)
        let idealGate = width / 1.4
        // Prefer four full frames in portrait, with fewer on short displays.
        rows = max(1, min(4, Int(height / (min(idealGate, 105) * 1.56))))
        gate = min(idealGate, height / (CGFloat(rows) * 1.56))
        gap = max(16, min(32, (size.width - 2 * gate * 1.4) / 3))
        inset = max(0, (size.width - 2 * gate * 1.4 - gap) / 2)
        top = max(0, (size.height - CGFloat(rows) * gate * 1.56) / 2)
        largeGate = max(1, min((size.width - 36) / 1.4, (size.height - 168) / 1.56))
    }

    func center(_ index: Int, scroll: CGFloat) -> CGPoint {
        CGPoint(x: inset + strip / 2 + CGFloat(index / rows) * (strip + gap) - scroll,
                y: top + (CGFloat(index % rows) + 0.5) * pitch)
    }
}

/// One diffuser for the whole table. Multiply two feathered ramps once, so
/// scrolling and zooming only move a cached texture, with no opaque rect or shadow.
private enum FilmLight {
    static let color = UIColor(red: 1, green: 0.99, blue: 0.945, alpha: 1)
    static let spread: CGFloat = 1.15

    // Keep the half-light contour fixed. Both ramps use a quarter of their
    // original transition width, sampled at 32 intervals on each edge.
    private static func ramp(midpoint: CGFloat, width: CGFloat) -> CGGradient {
        var colors = [CGColor]()
        var stops = [CGFloat]()
        for edge in [false, true] {
            for i in 0...32 {
                let t = CGFloat(i) / 32
                let opacity = t * t * (3 - 2 * t)
                colors.append(color.withAlphaComponent(edge ? 1 - opacity : opacity).cgColor)
                stops.append((edge ? 1 - midpoint : midpoint) + width * (t - 0.5))
            }
        }
        return CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: stops)!
    }

    static let texture: UIImage = {
        let size = CGSize(width: 1536, height: 1536)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let ctx = renderer.cgContext
            let ramp = FilmLight.ramp(midpoint: (spread - 0.992) / (2 * spread), width: 0.152 / spread)
            ctx.drawLinearGradient(ramp, start: .zero, end: CGPoint(x: size.width, y: 0), options: [])
            ctx.setBlendMode(.destinationIn)
            ctx.drawLinearGradient(ramp, start: .zero, end: CGPoint(x: 0, y: size.height), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
    }()
}

private struct FilmstripLightTableContainer: View {
    let shots: [Shot]
    let selecting: Bool
    @Binding var selectedIDs: Set<URL>
    @Binding var zoomedShot: Shot?
    let onOpenRawEdit: (Shot) -> Void

    var body: some View {
        ZStack {
            Color(uiColor: FilmLight.color)
                .overlay(LinearGradient(colors: [.black.opacity(0.17), .clear, .black.opacity(0.14)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing))
            Rectangle().strokeBorder(.black.opacity(0.38), lineWidth: 8).blur(radius: 12)
            FilmSurface(shots: shots, selecting: selecting, selection: $selectedIDs, active: $zoomedShot)
        }
        .clipped()
        .overlay {
            if let shot = zoomedShot, let index = shots.firstIndex(where: { $0.id == shot.id }) {
                controls(shots[index], index: index).transition(.opacity)
            }
        }
        .background(Color(white: 0.055))
    }

    private func controls(_ active: Shot, index: Int) -> some View {
        VStack {
            Text(String(format: "%02d / %02d", index + 1, shots.count))
                .font(.caption.monospacedDigit()).foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.65), in: Capsule())
            Spacer()
            HStack(spacing: 14) {
                ShareLink(item: active.displayURL) { Label("分享", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.glass).tint(.white)
                if active.hasRaw {
                    Button { onOpenRawEdit(active) } label: {
                        Label("RAW 冲洗", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(.glassProminent).tint(.yellow).foregroundStyle(.black)
                }
            }
        }
        .padding(.top, 14)
        .padding(.bottom, 40)
    }
}

/// Only settled selections cross the SwiftUI boundary. The scroll offset and all
/// intermediate film positions stay in the same UIKit coordinate space.
private struct FilmSurface: UIViewRepresentable {
    let shots: [Shot]
    let selecting: Bool
    @Binding var selection: Set<URL>
    @Binding var active: Shot?

    func makeUIView(context: Context) -> FilmTable { FilmTable() }
    func updateUIView(_ table: FilmTable, context: Context) {
        table.onSelect = { id in
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        }
        table.onFocus = { shot in
            let duration = UIAccessibility.isReduceMotionEnabled ? 0.14 : 0.32
            withAnimation(.spring(duration: duration, bounce: 0.0)) { active = shot }
        }
        table.configure(shots, selecting: selecting, selection: selection, active: active)
    }
}

/// Exact analytical 1D damped harmonic oscillator for frame-rate-independent
/// physical spring motion with full gesture velocity preservation.
private struct Spring1D {
    var value: CGFloat
    var velocity: CGFloat = 0

    mutating func step(to target: CGFloat, dt: Double, response: Double, dampingRatio: Double) -> Bool {
        let dt = min(max(dt, 1.0 / 240.0), 1.0 / 20.0)
        let omega = 2.0 * .pi / max(0.05, response)
        let x0 = Double(value - target)
        let v0 = Double(velocity)
        let zeta = max(0.2, dampingRatio)

        let x: Double
        let v: Double
        if abs(zeta - 1.0) < 1e-4 {
            let expTerm = exp(-omega * dt)
            let c1 = x0
            let c2 = v0 + omega * x0
            x = (c1 + c2 * dt) * expTerm
            v = (c2 - omega * (c1 + c2 * dt)) * expTerm
        } else if zeta < 1.0 {
            let omegaD = omega * sqrt(1.0 - zeta * zeta)
            let expTerm = exp(-zeta * omega * dt)
            let cosTerm = cos(omegaD * dt)
            let sinTerm = sin(omegaD * dt)
            let c1 = x0
            let c2 = (v0 + zeta * omega * x0) / omegaD
            x = expTerm * (c1 * cosTerm + c2 * sinTerm)
            v = expTerm * ((c2 * omegaD - c1 * zeta * omega) * cosTerm
                           - (c1 * omegaD + c2 * zeta * omega) * sinTerm)
        } else {
            let s = sqrt(zeta * zeta - 1.0)
            let r1 = -omega * (zeta - s)
            let r2 = -omega * (zeta + s)
            let c1 = (v0 - r2 * x0) / (r1 - r2)
            let c2 = x0 - c1
            let e1 = exp(r1 * dt)
            let e2 = exp(r2 * dt)
            x = c1 * e1 + c2 * e2
            v = c1 * r1 * e1 + c2 * r2 * e2
        }

        value = target + CGFloat(x)
        velocity = CGFloat(v)
        let settled = abs(x) < 0.0005 && abs(v) < 0.002
        if settled {
            value = target
            velocity = 0
        }
        return settled
    }
}

private final class FilmTable: UIView, UIScrollViewDelegate {
    private let scroll = UIScrollView()
    private let shade = UIView()
    private let lamp = UIImageView(image: FilmLight.texture)
    private var cells = [Int: FilmFrame]()
    private var preparedColumns: Range<Int>?
    private var shots = [Shot]()
    private var selecting = false
    private var selection = Set<URL>()
    var onFocus: ((Shot?) -> Void)?
    var onSelect: ((URL) -> Void)?

    private var target: Int?
    private var anchor = 0
    private var positionSpring = Spring1D(value: 0)
    private var zoomSpring = Spring1D(value: 0)
    private var position: CGFloat {
        get { positionSpring.value }
        set { positionSpring.value = newValue }
    }
    private var zoom: CGFloat {
        get { zoomSpring.value }
        set { zoomSpring.value = newValue }
    }
    private var startPosition: CGFloat = 0
    private var returnDirection: CGFloat = 0
    private var startZoom: CGFloat = 1
    private var isOpening = false
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(dragFilm))
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var zoomSpec: (response: Double, damping: Double) = (0.42, 0.94)
    private var positionSpec: (response: Double, damping: Double) = (0.36, 0.88)
    private var layout: FilmLayout { FilmLayout(bounds.size) }

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        shade.backgroundColor = .black
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.decelerationRate = .normal
        scroll.showsHorizontalScrollIndicator = false
        scroll.scrollsToTop = false
        scroll.delegate = self
        addSubview(shade)
        addSubview(lamp)
        addSubview(scroll)
        pan.isEnabled = false
        addGestureRecognizer(pan)
        accessibilityIdentifier = "filmTransport"
        accessibilityTraits = .adjustable
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stop(resetVelocity: true)
            zoom = target == nil ? 0 : 1
            position = CGFloat(target ?? 0)
            scroll.isScrollEnabled = target == nil
        } else {
            setNeedsLayout()
        }
    }

    func configure(_ items: [Shot], selecting: Bool, selection: Set<URL>, active: Shot?) {
        let changed = self.selecting != selecting || self.selection != selection
        self.shots = items
        self.selecting = selecting
        self.selection = selection
        let next = active.flatMap { shot in items.firstIndex { $0.id == shot.id } }
        if next != target {
            focus(next, notify: false)
        } else if changed {
            let duration = UIAccessibility.isReduceMotionEnabled ? 0.14 : 0.30
            UIView.animate(springDuration: duration, bounce: 0.0, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.render()
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty else { return }
        let l = layout
        let columns = (shots.count + l.rows - 1) / l.rows
        scroll.frame = bounds
        scroll.contentSize = CGSize(width: max(bounds.width, 2 * l.inset + CGFloat(columns) * (l.strip + l.gap) - l.gap),
                                    height: bounds.height)
        shade.frame = bounds
        render()
    }

    private func columns(_ l: FilmLayout) -> Range<Int> {
        let offset = scroll.contentOffset.x
        let span = l.strip + l.gap
        let left = max(0, Int((offset - l.inset) / span) - 1)
        let right = Int((offset + bounds.width) / span) + 2
        return left..<max(left, right)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // UIScrollView moves existing layers. Only prepare views when the buffer changes.
        guard !bounds.isEmpty, target == nil, zoom == 0, preparedColumns != columns(layout) else { return }
        render()
    }

    private func choose(_ i: Int) {
        guard target == nil, zoom == 0, shots.indices.contains(i) else { return }
        PLHaptics.selection()
        if selecting { onSelect?(shots[i].id) }
        else { focus(i) }
    }

    private func focus(_ next: Int?, notify: Bool = true, zoomVelocity: CGFloat? = nil, positionVelocity: CGFloat? = nil) {
        let opening = target == nil
        if let next {
            guard shots.indices.contains(next) else { return }
            if opening {
                scroll.setContentOffset(scroll.contentOffset, animated: false)
                scroll.isScrollEnabled = false
                positionSpring = Spring1D(value: CGFloat(next))
            }
            anchor = next
            accessibilityLabel = "第 \(next + 1) 帧，共 \(shots.count) 帧"
        }
        isOpening = opening && next != nil
        target = next
        isAccessibilityElement = next != nil
        pan.isEnabled = next != nil
        if notify { onFocus?(next.map { shots[$0] }) }
        if let zoomVelocity { zoomSpring.velocity = zoomVelocity }
        if let positionVelocity { positionSpring.velocity = positionVelocity }
        let zSpec: (Double, Double) = next == nil ? (0.36, 1.0) : (opening ? (0.42, 0.94) : (0.34, 0.94))
        let pSpec: (Double, Double) = (0.36, 0.88)
        animate(zoomSpec: zSpec, positionSpec: pSpec)
    }

    override func accessibilityIncrement() { if let target { focus(target + 1) } }
    override func accessibilityDecrement() { if let target { focus(target - 1) } }

    // When crossing a column, move the hidden contact sheet just enough to
    // keep the new return destination in view. Never snap a free scroll.
    private func revealAnchor() {
        let l = layout
        let x = l.center(anchor, scroll: 0).x
        let margin = l.strip / 2 + l.inset
        let offset = max(x + margin - bounds.width, min(scroll.contentOffset.x, x - margin))
        scroll.contentOffset.x = max(0, min(offset, scroll.contentSize.width - bounds.width))
    }

    @objc private func dragFilm(_ gesture: UIPanGestureRecognizer) {
        guard let target else { return }
        let d = gesture.translation(in: self)
        let v = gesture.velocity(in: self)
        let pitch = layout.advance
        switch gesture.state {
        case .began:
            stop(resetVelocity: true)
            returnDirection = abs(v.x) > abs(v.y) ? (v.x < 0 ? -1 : 1) : 0
            startZoom = zoom
            startPosition = position
            if returnDirection != 0 && zoom == 1 { revealAnchor() }
        case .changed:
            if returnDirection != 0 {
                zoom = min(1, max(0, startZoom - returnDirection * d.x / (bounds.width * 0.76)))
            } else {
                let p = startPosition - d.y / pitch
                let bounded = max(0, min(CGFloat(shots.count - 1), p))
                position = bounded + (p - bounded) * 0.13
            }
            render()
        case .ended:
            if returnDirection != 0 {
                let span = max(1, bounds.width * 0.76)
                let zVel = min(12, max(-12, -returnDirection * v.x / span))
                let distance = returnDirection * d.x
                if distance > 80 || distance + returnDirection * v.x * 0.12 > 160 {
                    focus(nil, zoomVelocity: zVel)
                } else {
                    zoomSpring.velocity = zVel
                    animate(zoomSpec: (0.34, 0.92), positionSpec: (0.34, 0.90))
                }
            } else {
                let pVel = min(18, max(-18, -v.y / max(1, pitch)))
                // Crisp 1-frame mechanical film advance so a normal swipe never skips two frames.
                let step = abs(v.y) > 500 ? -v.y : -d.y
                let next = target + (step > 0 ? 1 : -1)
                if (abs(d.y) > pitch * 0.20 || abs(v.y) > 500), shots.indices.contains(next) {
                    PLHaptics.selection()
                    focus(next, positionVelocity: pVel)
                } else {
                    positionSpring.velocity = pVel
                    animate(zoomSpec: (0.34, 0.94), positionSpec: (0.34, 0.88))
                }
            }
        case .cancelled, .failed:
            animate(zoomSpec: (0.34, 0.94), positionSpec: (0.34, 0.88))
        default: break
        }
    }

    private func stop(resetVelocity: Bool = false) {
        link?.invalidate()
        link = nil
        lastTimestamp = 0
        if resetVelocity {
            zoomSpring.velocity = 0
            positionSpring.velocity = 0
        }
    }

    private func animate(zoomSpec: (Double, Double), positionSpec: (Double, Double)) {
        stop()
        if zoom >= 0.999 { revealAnchor() }
        guard window != nil else {
            zoomSpring = Spring1D(value: target == nil ? 0 : 1)
            positionSpring = Spring1D(value: CGFloat(anchor))
            isOpening = false
            scroll.isScrollEnabled = target == nil
            render()
            return
        }
        if UIAccessibility.isReduceMotionEnabled {
            self.zoomSpec = (0.16, 1.0)
            self.positionSpec = (0.16, 1.0)
        } else {
            self.zoomSpec = zoomSpec
            self.positionSpec = positionSpec
        }
        let display = CADisplayLink(target: self, selector: #selector(step(_:)))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        display.add(to: .main, forMode: .common)
        link = display
        render()
    }

    @objc private func step(_ display: CADisplayLink) {
        let dt = lastTimestamp == 0 ? (1.0 / 120.0) : (display.targetTimestamp - lastTimestamp)
        lastTimestamp = display.targetTimestamp
        let endZoom: CGFloat = target == nil ? 0 : 1
        let zoomSettled = zoomSpring.step(to: endZoom, dt: dt, response: zoomSpec.response, dampingRatio: zoomSpec.damping)
        let posSettled = positionSpring.step(to: CGFloat(anchor), dt: dt, response: positionSpec.response, dampingRatio: positionSpec.damping)
        if zoomSettled && posSettled {
            stop(resetVelocity: true)
            zoom = endZoom
            position = CGFloat(anchor)
            isOpening = false
            scroll.isScrollEnabled = target == nil
        }
        render()
    }

    private func render() {
        guard !bounds.isEmpty, !shots.isEmpty else { return }
        let l = layout
        let offset = scroll.contentOffset.x
        let visibleColumns = columns(l)
        preparedColumns = visibleColumns
        let first = min(shots.count, visibleColumns.lowerBound * l.rows)
        let last = min(shots.count, visibleColumns.upperBound * l.rows)
        var needed = Set(first..<last)
        let clampedZoom = min(1, max(0, zoom))
        if target != nil || clampedZoom > 0 {
            let middle = max(0, min(shots.count - 1, Int(position.rounded())))
            needed.formUnion(max(0, middle - 2)...min(shots.count - 1, middle + 2))
        }
        for i in cells.keys where !needed.contains(i) {
            cells[i]?.glow.removeFromSuperview()
            cells.removeValue(forKey: i)?.removeFromSuperview()
        }

        shade.alpha = selecting ? 0.76 : 0.96 * clampedZoom
        lamp.alpha = clampedZoom
        let gate = l.gate + (l.largeGate - l.gate) * zoom
        let source = l.center(anchor, scroll: offset)
        let cx = source.x + (bounds.midX - source.x) * zoom
        // The navigation bar is outside the table. Use the window midpoint for
        // both the transported frame and its diffuser, even during rotation.
        let rawScreenY = window.map { convert(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY), from: $0).y } ?? bounds.midY
        let screenY = max(48 + l.advance / 2, rawScreenY)
        let cy = source.y + (screenY - source.y) * zoom
        // Move one full-size light with the selected frame on entry/exit.
        // During transport cx/cy stay fixed while the strip slides past them.
        let light = CGRect(x: cx - l.largeGate * 0.7 * FilmLight.spread,
                           y: cy - l.advance * 0.5 * FilmLight.spread,
                           width: l.largeGate * 1.4 * FilmLight.spread, height: l.advance * FilmLight.spread)
        lamp.frame = light
        for i in needed {
            let shot = shots[i]
            let cell: FilmFrame
            if let existing = cells[i] { cell = existing }
            else {
                cell = FilmFrame(number: i + 1)
                cell.activate = { [weak self] in self?.choose(i) }
                // Keep overlapping pools below every strip, including neighbouring frames.
                scroll.insertSubview(cell.glow, at: 0)
                scroll.addSubview(cell)
                cells[i] = cell
            }
            let sameStrip = i / l.rows == anchor / l.rows
            let origin = l.center(i, scroll: offset)
            let inReel = sameStrip || clampedZoom >= 0.55
            let y: CGFloat
            let x: CGFloat
            if inReel {
                x = cx
                y = cy + (CGFloat(i) - position) * gate * 1.56
            } else {
                // Until they leave the table, neighbouring strips share the
                // selected strip’s transform, including its inter-column spacing.
                let scale = gate / l.gate
                x = cx + (origin.x - source.x) * scale
                y = cy + (origin.y - source.y) * scale
            }
            let visible = sameStrip ? 1 : (inReel ? (clampedZoom - 0.55) / 0.45 : 1 - clampedZoom / 0.55)
            let selected = selection.contains(shot.id)
            // Retain buffered thumbnails, but don't transform or composite offscreen
            // strips during zoom. Refresh them all before free scrolling resumes.
            let offscreen = abs(x - bounds.midX) > bounds.width / 2 + gate * 0.71
                || abs(y - bounds.midY) > bounds.height / 2 + gate * 0.79
            let detail = clampedZoom > 0 && abs(CGFloat(i) - position) < 1.75
            if clampedZoom > 0 && offscreen && !detail {
                cell.alpha = 0
                cell.endDetail()
                continue
            }
            cell.alpha = visible
            cell.center = CGPoint(x: x + offset, y: y)
            cell.transform = CGAffineTransform(scaleX: gate / FilmFrame.unit, y: gate / FilmFrame.unit)
            if selected {
                cell.glow.bounds.size = CGSize(width: l.strip * FilmLight.spread, height: l.pitch * FilmLight.spread)
                cell.glow.center = cell.center
            }
            cell.show(shot, selected: selected, dim: selecting && !selected,
                      detail: detail, exposure: clampedZoom,
                      light: light.offsetBy(dx: offset, dy: 0), opening: i == anchor && isOpening)
        }
    }
}

/// One physical frame for both layouts. Both exposures use the same decoded
/// image, geometry and layer transaction. Only the aperture mask moves locally.
private final class FilmFrame: UIView {
    static let unit: CGFloat = 280
    private static let acetate: UIImage = {
        let u = unit, size = CGSize(width: u * 1.4, height: u * 1.56)
        return UIGraphicsImageRenderer(size: size).image { renderer in
            let c = renderer.cgContext
            let colors = [UIColor(red: 0.15, green: 0.10, blue: 0.07, alpha: 1).cgColor,
                          UIColor(red: 0.065, green: 0.046, blue: 0.038, alpha: 1).cgColor,
                          UIColor(red: 0.12, green: 0.078, blue: 0.052, alpha: 1).cgColor]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil)!
            c.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: 0), options: [])
            c.setBlendMode(.clear)
            for i in 0..<8 {
                for x: CGFloat in [0.095, 1.305] {
                    let y = (CGFloat(i) + 0.5) * size.height / 8
                    let r = CGRect(x: u * (x - 0.047), y: y - u * 0.036, width: u * 0.094, height: u * 0.072)
                    UIBezierPath(roundedRect: r, cornerRadius: u * 0.013).fill()
                }
            }
        }
    }()

    var activate: (() -> Void)?
    private let sdr = UIImageView()
    private let lit = UIView()
    private let hdr = UIImageView()
    private let cover = UIImageView()
    private var exposure: CGFloat = 0
    // Complete the tone transition before exchanging the decoded full image
    // for a thumbnail. A tonal change and a resolution change never coincide.
    private var coverOpacity: CGFloat { min(1, (1 - exposure) / 0.8) }
    private var revealOnLoad = false
    private let windowMask = CALayer()
    private let badge = UILabel()
    let glow = UIImageView(image: FilmLight.texture)
    private var source: URL?
    private var thumbnail: UIImage?
    private var full: UIImage?
    private var thumbTask: Task<Void, Never>?
    private var hdrTask: Task<Void, Never>?

    init(number: Int) {
        let u = Self.unit
        super.init(frame: CGRect(origin: .zero, size: Self.acetate.size))
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "film-\(number)"
        accessibilityLabel = "第 \(number) 帧"
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        glow.alpha = 0
        // A continuous film base also fills crop margins. Never cut a second,
        // independently antialiased hole around the image.
        let base = UIImageView(image: Self.acetate)
        base.frame = bounds.insetBy(dx: 0, dy: -0.5)
        addSubview(base)
        let aperture = UIView(frame: bounds.insetBy(dx: u * 0.2, dy: u * 0.03))
        aperture.clipsToBounds = true
        addSubview(aperture)
        sdr.frame = aperture.bounds
        sdr.contentMode = .scaleAspectFit
        sdr.preferredImageDynamicRange = .standard
        aperture.addSubview(sdr)
        lit.frame = aperture.bounds
        aperture.addSubview(lit)
        for view in [hdr, cover] {
            view.frame = lit.bounds
            view.contentMode = .scaleAspectFit
            lit.addSubview(view)
        }
        hdr.preferredImageDynamicRange = .high
        cover.preferredImageDynamicRange = .standard
        windowMask.contents = FilmLight.texture.cgImage
        lit.isHidden = true
        for (text, x, y) in [(String(format: "%02dA", number), 0.10, 0.195), ("400", 1.30, 1.365)] {
            let label = UILabel()
            label.text = text
            label.font = .monospacedSystemFont(ofSize: 14, weight: .bold)
            label.textColor = UIColor(red: 1, green: 0.7, blue: 0.29, alpha: 0.90)
            label.sizeToFit()
            label.center = CGPoint(x: u * x, y: u * y)
            addSubview(label)
        }
        badge.font = .systemFont(ofSize: 14, weight: .bold)
        badge.textColor = .white
        badge.backgroundColor = .black.withAlphaComponent(0.65)
        addSubview(badge)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { thumbTask?.cancel(); hdrTask?.cancel() }
    @objc private func tapped() { activate?() }
    override func accessibilityActivate() -> Bool { activate?(); return true }

    func endDetail() {
        guard hdrTask != nil else { return }
        hdrTask?.cancel()
        hdrTask = nil
        lit.isHidden = true
        lit.layer.mask = nil
        cover.layer.removeAllAnimations()
        full = nil
        apply(thumbnail)
    }

    func show(_ shot: Shot, selected: Bool, dim: Bool, detail: Bool, exposure: CGFloat, light: CGRect, opening: Bool) {
        self.exposure = exposure
        let url = shot.displayURL
        if source != url {
            thumbTask?.cancel()
            endDetail()
            source = url
            thumbnail = HDRLoader.memoryCachedThumbnail(url)?.sensorOrientedVertical()
            full = nil
            apply(thumbnail)
            badge.isHidden = shot.versions.count < 2
            badge.text = " \(shot.versions.count)版 "
            badge.sizeToFit()
            badge.frame.origin = CGPoint(x: Self.unit * 1.17 - badge.bounds.width, y: Self.unit * 1.44)
            thumbTask = load(url, high: false)
        }
        if detail && hdrTask == nil {
            revealOnLoad = opening
            lit.isHidden = false
            cover.image = thumbnail
            hdrTask = load(url, high: true)
        } else if !detail {
            endDetail()
        }
        if accessibilityTraits.contains(.selected) != selected {
            accessibilityTraits = selected ? [.button, .selected] : .button
            glow.alpha = selected ? 1 : 0
        }
        sdr.alpha = dim ? 0.23 : 1 - 0.84 * exposure
        guard detail else { return }
        // Keep HDR opaque. Fade the same decoded image in SDR over it, so
        // reducing alpha never forces the HDR layer through a blended group.
        lit.alpha = min(1, exposure / 0.2)
        if full != nil {
            if exposure < 1 && !opening, cover.layer.animation(forKey: "intro") != nil {
                let opacity = cover.layer.presentation()?.opacity ?? 1
                cover.layer.removeAnimation(forKey: "intro")
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = opacity
                fade.duration = 0.18
                fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                cover.layer.add(fade, forKey: "settle")
            }
            cover.alpha = coverOpacity
        } else { cover.alpha = 1 }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Convert the exact same diffuser rect from the scroll view to the
        // aperture. Its physical dimensions never inherit the cell zoom.
        if let scroll = superview {
            let local = lit.convert(light, from: scroll)
            windowMask.frame = local
            // A centered frame needs no offscreen mask pass. Only apply it
            // where the film actually crosses the diffuser boundary.
            let inside = local.insetBy(dx: local.width * 0.08, dy: local.height * 0.08).contains(lit.bounds)
            if inside { lit.layer.mask = nil }
            else if lit.layer.mask == nil { lit.layer.mask = windowMask }
        }
        CATransaction.commit()
    }

    private func apply(_ image: UIImage?) {
        sdr.image = thumbnail ?? image
        cover.image = hdrTask == nil ? nil : image
        guard hdr.image !== full else { return }
        hdr.image = full
        guard full != nil else { return }
        cover.alpha = coverOpacity
        if revealOnLoad || exposure >= 0.8 {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.42
            fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            cover.layer.add(fade, forKey: "intro")
        }
    }

    private func load(_ url: URL, high: Bool) -> Task<Void, Never> {
        Task { [weak self] in
            guard !Task.isCancelled else { return }
            let image: UIImage?
            if high {
                image = await HDRLoader.loadHDRAsync(from: url, maxSide: 1600)?.sensorOrientedVertical()
            } else {
                image = await HDRLoader.loadThumbnailSDRAsync(from: url, size: 480, vertical: true)
            }
            guard !Task.isCancelled, let self, self.source == url, let image else { return }
            if high { self.full = image } else { self.thumbnail = image }
            self.apply(self.full ?? self.thumbnail)
        }
    }
}

// MARK: - Fast Cached RAW Preview Renderer (caches decoded linear DNG at preview resolution)

private actor Renderer {
    static let shared = Renderer()

    private struct CacheKey: Equatable {
        let stem: String
        let lumaNR: Float
        let colorNR: Float
        let adaptive: Bool
        let lensCorrection: Bool
        let defringe: Bool
        let portraitFill: Bool
        let protection: Float
        let legacyEDR: Float?
    }

    private var cachedKey: CacheKey?
    private var cachedLinear: CIImage?
    private var cachedExposure: Double = 0
    private var cachedMeta: [String: Any] = [:]
    private var cachedLens: Lens = .back1x

    func clearCache() {
        cachedKey = nil
        cachedLinear = nil
        cachedMeta = [:]
    }

    /// Fast interactive preview render (~15–25ms on GPU for exposure/contrast/saturation/look/highlights changes).
    func render(_ shot: Shot, _ d: DevelopSettings) throws -> UIImage? {
        try Task.checkCancellation()
        let key = CacheKey(
            stem: shot.baseStemName,
            lumaNR: d.luminanceNR,
            colorNR: d.colorNR,
            adaptive: d.adaptive,
            lensCorrection: d.lensCorrection,
            defringe: d.defringe ?? false,
            portraitFill: d.portraitFill ?? false,
            protection: d.highlights ?? 0, legacyEDR: d.hdrPeak == nil ? d.hdrAmount : nil
        )

        let baseLinear: CIImage
        let exp0: Double
        let meta: [String: Any]
        let lens: Lens

        if cachedKey == key, let hit = cachedLinear {
            baseLinear = hit
            exp0 = cachedExposure
            meta = cachedMeta
            lens = cachedLens
        } else {
            // Decode RAW once with neutral exposure/contrast so all subsequent tone edits run in ~20ms on GPU.
            var neutral = d
            neutral.exposure = 0
            neutral.contrast = 0
            let job = try shot.job(neutral)
            guard let refData = job.rawData,
                  let f = CIRAWFilter(imageData: refData, identifierHint: UTType.dng.identifier) else { return nil }
            Developer.configure(f, job)
            let frames = job.rawFrames.map { RAWFrame(data: $0.data, exposure: $0.exposure) }
            if let merge = Stacker.makeMerge(frames: frames, configure: { Developer.configure($0, job) }) {
                merge.protection = min(1, max(0, d.highlights ?? 0))
                f.linearSpaceFilter = merge
            }
            f.extendedDynamicRangeAmount = d.hdrPeak == nil ? min(2, max(0.3, d.hdrAmount)) : 1.6
            guard var lin = f.outputImage else { return nil }
            lin = Developer.cropTo(lin, zoom: job.lens.cropZoom, aspect: job.crop)
            if job.mirrored { lin = Developer.mirror(lin) }
            // Downscale once to 1280px preview resolution before caching
            let scale = min(1.0, 1280.0 / max(lin.extent.width, lin.extent.height))
            if scale < 1.0 {
                lin = lin.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            if d.defringe == true { lin = Developer.removeFringes(lin) }
            lin = Developer.cleanShadows(lin, iso: job.iso, settings: d)
            if job.lens.isFront, d.portraitFill == true, !Developer.didFlashFire(in: job.metadata) {
                lin = Developer.fillBacklitPortrait(lin)
            }

            // Materialize into an in-memory half-float texture so subsequent slider drags are instant
            guard let materialized = Developer.ctx.createCGImage(
                lin, from: lin.extent, format: .RGBAh,
                colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
            ) else { return nil }
            baseLinear = CIImage(cgImage: materialized)
            exp0 = frames.first?.exposure ?? 0
            meta = job.metadata
            lens = job.lens

            cachedKey = key
            cachedLinear = baseLinear
            cachedExposure = exp0
            cachedMeta = meta
            cachedLens = lens
        }

        try Task.checkCancellation()
        var working = baseLinear
        if abs(d.exposure) > 0.001 {
            working = working.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: d.exposure])
        }
        if abs(d.contrast) > 0.001 {
            working = working.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1 + d.contrast * 0.35])
        }
        working = Developer.finish(working, d)

        let sdrBase: CIImage
        let hdrOut: CIImage
        if let peak = d.hdrPeak, let pair = Developer.naturalTone(working, exposure: exp0, peak: peak, highlights: d.highlights ?? 0) {
            sdrBase = pair.sdr
            hdrOut = pair.hdr
        } else {
            hdrOut = Developer.ctx.calculateHDRStats(for: working) ?? working
            sdrBase = Developer.toneMap(hdrOut)
        }
        var sdr = LookOps.apply(d.look, to: sdrBase, grain: d.grain)
        var hdr = (d.look == .natural && d.grain == 0) ? hdrOut : Developer.carryHeadroom(look: sdr, sdr: sdrBase, hdr: hdrOut, peak: d.hdrPeak)
        if d.watermarkEnabled {
            sdr = Developer.applyWatermark(to: sdr, meta: meta, lens: lens, settings: d)
            if d.hdr { hdr = Developer.applyWatermark(to: hdr, meta: meta, lens: lens, settings: d) }
        }

        try Task.checkCancellation()
        // Render directly into a half-float Extended Display P3 CGImage for native
        // EDR display in ~10-15ms — eliminates the slow HEIF encode+decode round-trip.
        if d.hdr, let extP3 = CGColorSpace(name: CGColorSpace.extendedDisplayP3),
           let cg = Developer.ctx.createCGImage(hdr.settingAlphaOne(in: hdr.extent),
                                                from: hdr.extent, format: .RGBAh, colorSpace: extP3) {
            return UIImage(cgImage: cg)
        }
        guard let cg = Developer.ctx.createCGImage(sdr, from: sdr.extent, format: .RGBA8, colorSpace: Developer.p3) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Review & Fast RAW Editor with Multi-Version Switcher + True HDR Preview

private enum EditTab: String, CaseIterable, Identifiable {
    case tone = "影调"
    case detail = "细节"
    case export = "输出设置"
    var id: String { rawValue }
}

// Reject horizontal movement before recognition so sliders retain their own tracking.
private struct AdjustmentPan: UIGestureRecognizerRepresentable {
    let action: (UIPanGestureRecognizer) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var list: UIScrollView?

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            list = nil
            var view = touch.view
            while let current = view {
                if current is UISlider || current is UISwitch || current is UISegmentedControl {
                    return false
                }
                if let scroll = current as? UIScrollView,
                   scroll.contentSize.height + scroll.adjustedContentInset.top +
                   scroll.adjustedContentInset.bottom > scroll.bounds.height {
                    list = scroll
                    break
                }
                if current === gesture.view { break }
                view = current.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view?.window)
            guard abs(v.y) > abs(v.x) else { return false }
            // At the height limit the system list owns scrolling, except
            // when pulling down from its top. The handle always resizes.
            guard let list, list.isScrollEnabled else { return true }
            return v.y > 0 && list.contentOffset.y <= -list.adjustedContentInset.top + 0.5
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView else { return false }
            return other === scroll.panGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }
    func handleUIGestureRecognizerAction(_ gesture: UIPanGestureRecognizer, context: Context) {
        action(gesture)
    }
}

struct Review: View {
    let shot: Shot
    let initialURL: URL
    var initialImage: UIImage? = nil
    let onVersionsChanged: (URL) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var d = DevelopSettings()
    @State private var baseline = DevelopSettings()
    @State private var tab: EditTab = .tone
    @Environment(\.dismiss) private var dismiss
    @State private var original: UIImage?
    @State private var rendered: UIImage?
    @State private var before = false
    @State private var saving = false
    @State private var loading = true
    @State private var ready = false
    @State private var entered = false
    @State private var renderTask: Task<Void, Never>?
    @State private var pendingSettings: DevelopSettings?
    @State var collapsed = false
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var measuredHeight: CGFloat = 360
    @State private var toneRowHeight: CGFloat = 44
    @State private var dragStart: CGFloat?
    @State var listHeight: CGFloat?
    private static let compactHeight: CGFloat = 80
    @State private var message = ""
    @State private var savedURL: URL?
    @State private var savedSettings: DevelopSettings?
    @State private var isFront = false
    @State private var missingRecipe = false

    private var motion: Animation { .spring(duration: reduceMotion ? 0.14 : 0.38, bounce: 0.06) }

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            let full = geo.size.height + insets.top + insets.bottom
            // Leave room below the last visible slider for the display corners.
            let preferred = tab == .tone ? toneStop(rows: full >= 875 ? 5 : (full >= 800 ? 4 : 3)) : max(220, full * 0.38)
            let limit = min(measuredHeight, full / 2)
            let defaultHeight = min(limit, preferred)
            let requested = collapsed ? Self.compactHeight : (listHeight ?? defaultHeight)
            let panelHeight = min(limit, max(Self.compactHeight, requested))
            let progress = min(1, max(0, (140 - panelHeight) / (140 - Self.compactHeight)))
            // Equal side and bottom insets keep the floating glass concentric
            // with the display. The full height already includes the safe area.
            let panelInset: CGFloat = 12
            let width = max(0, geo.size.width - 2 * panelInset)
            let panelShape = ConcentricRectangle(uniformTopCorners: 28,
                                                  uniformBottomCorners: .concentric)
            ZStack(alignment: .bottom) {
                Color.black
                RAWPreview(image: (before ? original : rendered) ?? original ?? initialImage ?? HDRLoader.cachedThumbnail(initialURL),
                           url: initialURL,
                           top: insets.top,
                           bottom: min(panelHeight, defaultHeight) + panelInset + 8,
                           active: entered,
                           animateInsets: dragStart == nil)
                .frame(width: geo.size.width, height: full)

                VStack(spacing: 8) {
                    if !message.isEmpty {
                        Text(message).font(.caption.weight(.medium))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .glassEffect(.regular, in: .capsule)
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }
                    panel(progress: progress, height: panelHeight, limit: limit)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: width, height: panelHeight, alignment: .top)
                        .contentShape(panelShape)
                        .clipShape(panelShape)
                        .glassEffect(.regular.tint(.black.opacity(0.16)), in: panelShape)
                        .gesture(AdjustmentPan { pan in moveList(pan, from: panelHeight, preferred: defaultHeight, limit: limit) })
                        .onChange(of: tab) { _, _ in
                            scrollPosition.scrollTo(edge: .top)
                            withAnimation(motion) { listHeight = nil }
                        }
                }
                .animation(.spring(duration: reduceMotion ? 0.14 : 0.28, bounce: 0.0), value: message)
                .padding(.bottom, panelInset)
                .offset(y: entered ? 0 : panelHeight + 80)
                .opacity(entered ? 1 : 0)
            }
            .frame(width: geo.size.width, height: full)
            .ignoresSafeArea(.container, edges: .vertical)
        }
        .background(Color.black.ignoresSafeArea())
        .background(EnableInteractivePop())
        .tint(.yellow)
        .disabled(saving)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .bottomBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                }
                .tint(.yellow)
                .accessibilityLabel("返回照片")
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let savedURL, savedSettings == d {
                    ShareLink(item: savedURL) {
                        Label("分享新成片", systemImage: "square.and.arrow.up")
                    }
                    .tint(.yellow)
                } else {
                    Button("保存新版本") { save() }
                        .font(.subheadline.weight(.semibold))
                        .tint(.yellow)
                        .disabled(loading || rendered == nil || before || saving)
                        .accessibilityIdentifier("saveCopy")
                }
            }
        }
        .persistentSystemOverlays(.hidden)
        .task {
            if !ready {
                original = initialImage ?? HDRLoader.memoryCachedThumbnail(initialURL)
                let version = shot.versions.first { $0.url == initialURL }
                let recipe = version?.recipe ?? shot.recipe
                missingRecipe = recipe == nil
                isFront = recipe?.front ?? shot.baseStemName.contains("_front")
                baseline = recipe?.settings ?? DevelopSettings()
                d = baseline
                ready = true
                scheduleRender(baseline)
            }
            if !entered {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                withAnimation(.spring(duration: reduceMotion ? 0.14 : 0.36, bounce: 0.08)) {
                    entered = true
                }
            }
            if original == nil || initialImage == nil {
                let image = await HDRLoader.loadHDRAsync(from: initialURL, maxSide: 2400)
                if !Task.isCancelled, let image { original = image }
            }
        }
        .onChange(of: d) { _, newValue in
            guard ready else { return }
            scheduleRender(newValue)
        }
        .onDisappear {
            renderTask?.cancel()
            renderTask = nil
            pendingSettings = nil
            Task { await Renderer.shared.clearCache() }
        }
    }

    private func scheduleRender(_ settings: DevelopSettings) {
        pendingSettings = settings
        guard renderTask == nil else { return }
        if rendered == nil { loading = true }
        message = ""
        renderTask = Task {
            while let next = pendingSettings {
                pendingSettings = nil
                let image = try? await Renderer.shared.render(shot, next)
                if Task.isCancelled { break }
                if let image {
                    rendered = image
                    loading = false
                } else {
                    message = "无法显影，请检查 DNG 与包围曝光副帧"
                    loading = false
                }
            }
            renderTask = nil
        }
    }

    private func toggleList() {
        scrollPosition.scrollTo(edge: .top)
        withAnimation(motion) {
            collapsed.toggle()
            listHeight = nil
        }
    }

    private func toneStop(rows: Int) -> CGFloat {
        118 + CGFloat(rows) * (toneRowHeight + 6)
    }

    private func moveList(_ pan: UIPanGestureRecognizer, from visible: CGFloat, preferred: CGFloat, limit: CGFloat) {
        let window = pan.view?.window
        switch pan.state {
        case .began, .changed:
            let start = dragStart ?? visible
            let next = start - pan.translation(in: window).y
            var tx = Transaction(animation: nil)
            tx.disablesAnimations = true
            withTransaction(tx) {
                dragStart = start
                collapsed = false
                listHeight = min(limit, max(Self.compactHeight, next))
                if next > limit || start >= limit {
                    scrollPosition.scrollTo(y: max(0, next - limit))
                }
            }
        case .ended, .cancelled, .failed:
            let velocity = pan.state == .ended ? pan.velocity(in: window).y : 0
            let projected = (listHeight ?? visible) - min(260, max(-260, velocity * 0.16))
            let target: CGFloat
            if projected < 145 {
                target = Self.compactHeight
            } else if projected >= limit {
                target = limit
            } else if tab == .tone {
                let stops = (1...7).map { min(limit, toneStop(rows: $0)) } + [limit]
                target = stops.min { abs($0 - projected) < abs($1 - projected) } ?? preferred
            } else {
                target = abs(projected - preferred) < 28 ? preferred : min(limit, max(180, projected))
            }
            let currentHeight = listHeight ?? visible
            let delta = target - currentHeight
            let initialVelocity: Double = abs(delta) > 1 ? min(12, max(-12, Double(-velocity / delta))) : 0
            withAnimation(.interpolatingSpring(duration: reduceMotion ? 0.12 : 0.34, bounce: 0.04, initialVelocity: initialVelocity)) {
                dragStart = nil
                if target < limit { scrollPosition.scrollTo(edge: .top) }
                collapsed = target == Self.compactHeight
                listHeight = collapsed ? nil : target
            }
        default: break
        }
    }

    private func panel(progress: CGFloat, height: CGFloat, limit: CGFloat) -> some View {
        VStack(spacing: 10) {
            HStack {
                Button(before ? "查看调整" : "查看原片") { before.toggle() }
                    .disabled(original == nil || rendered == nil)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("重置") { d = baseline; before = false }
            }
            .font(.subheadline.weight(.medium)).buttonStyle(.borderless)
            .frame(height: 40)
            .overlay {
                Capsule()
                    .fill(.white.opacity(0.56))
                    .frame(width: 42, height: 5)
                    .frame(width: 112, height: 48)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleList() }
                    .accessibilityElement()
                    .accessibilityLabel(collapsed ? "展开调节面板" : "收起调节面板")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { toggleList() }
                    .accessibilityAdjustableAction { direction in
                        withAnimation(motion) {
                            collapsed = direction == .decrement
                            listHeight = collapsed ? nil : limit
                        }
                    }
            }
            .offset(y: 7 * progress)
            VStack(spacing: 10) {
                Picker("分组", selection: $tab) {
                    ForEach(EditTab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                ScrollView {
                    VStack(spacing: tab == .tone ? 6 : 14) {
                        if missingRecipe {
                            Text("旧版 DNG 没有配方，按全幅默认参数冲洗。").font(.caption)
                        }
                        adjustments
                    }
                    .padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { content in
                        guard content > 0 else { return }
                        withAnimation(motion) { measuredHeight = content + 106 }
                    }
                }
                .accessibilityIdentifier("rawAdjustments")
                .scrollPosition($scrollPosition)
                .scrollDisabled(height < limit || measuredHeight <= limit || dragStart != nil)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: max(1, height - 106))
            }
            .opacity(min(1, (1 - progress) * 2))
            .allowsHitTesting(!collapsed)
            .accessibilityHidden(collapsed)
        }
        .padding(.horizontal, 18).padding(.vertical, 7)
    }

    private func optionalTone(_ value: Binding<Float?>) -> Binding<Float> {
        Binding(get: { value.wrappedValue ?? 0 }, set: { value.wrappedValue = $0 })
    }

    private func toneRow(_ title: String, _ value: Binding<Float>,
                         range: ClosedRange<Float> = -1...1, ev: Bool = true) -> some View {
        let shown = abs(value.wrappedValue) < 0.005 ? Float(0) : value.wrappedValue
        return HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(ev ? String(format: "%+.2f EV", shown) :
                     String(format: "%+.0f", shown * 100))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.frame(minWidth: 74, alignment: .leading)
            Button {
                let stepped = ((value.wrappedValue - 0.01) * 100).rounded() / 100
                value.wrappedValue = max(range.lowerBound, stepped)
            } label: {
                Image(systemName: "minus").frame(width: 34, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("降低" + title)
            Slider(value: value, in: range, step: 0.01).accessibilityLabel(title)
            Button {
                let stepped = ((value.wrappedValue + 0.01) * 100).rounded() / 100
                value.wrappedValue = min(range.upperBound, stepped)
            } label: {
                Image(systemName: "plus").frame(width: 34, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("提高" + title)
        }.buttonStyle(.borderless)
    }

    @ViewBuilder private var adjustments: some View {
        switch tab {
        case .tone:
            toneRow("曝光", $d.exposure, range: -3...3)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { toneRowHeight = $0 }
            toneRow("高光", optionalTone($d.highlightEV))
            toneRow("阴影", optionalTone($d.shadowEV))
            toneRow("白色色阶", optionalTone($d.whiteEV))
            toneRow("黑色色阶", optionalTone($d.blackEV))
            toneRow("对比度", $d.contrast, ev: false)
            toneRow("饱和度", $d.saturation, range: 0...2, ev: false)
            HStack {
                Text("影像风格").font(.subheadline)
                Spacer()
                Picker("影像风格", selection: $d.look) {
                    ForEach(Look.choices) { Text($0.label).tag($0) }
                }
                .labelsHidden()
            }
        case .detail:
            HighlightControls(settings: $d, front: isFront, includeDefringe: false)
            Toggle("自适应降噪与高光保护", isOn: $d.adaptive).font(.subheadline)
            PLSliderRow(title: "明度降噪", value: $d.luminanceNR, range: 0...1, step: 0.01, format: { "\(Int(($0 * 100).rounded()))" })
            PLSliderRow(title: "色彩降噪", value: $d.colorNR, range: 0...1, step: 0.01, format: { "\(Int(($0 * 100).rounded()))" })
            PLSliderRow(title: "锐化", value: $d.sharpness, range: 0...1, step: 0.01, format: { "\(Int(($0 * 100).rounded()))" })
            Toggle("自动去色边", isOn: Binding(get: { d.defringe ?? false }, set: { d.defringe = $0 })).font(.subheadline)
            PLSliderRow(title: "颗粒", value: $d.grain, range: 0...1, step: 0.01, format: { "\(Int(($0 * 100).rounded()))" })
        case .export:
            HStack {
                Text("HEIF 质量").font(.subheadline)
                Spacer()
                Picker("HEIF 质量", selection: Binding(get: { d.outputQuality }, set: { d.heifQuality = $0 })) {
                    ForEach(HEIFQuality.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .accessibilityIdentifier("heifQuality")
            }
            Toggle("输出 HDR（实时 EDR 预览）", isOn: $d.hdr).font(.subheadline)
            if d.hdr { HDRControl(settings: $d) }
            Divider().opacity(0.25)
            Toggle("添加照片水印", isOn: Binding(get: { d.watermarkEnabled }, set: { d.watermark = $0 })).font(.subheadline)
            if d.watermarkEnabled {
                HStack {
                    Text("水印风格").font(.subheadline)
                    Spacer()
                    Picker("水印风格", selection: Binding(get: { d.watermarkStyle ?? .overlay }, set: { d.watermarkStyle = $0 })) {
                        ForEach(WatermarkStyle.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }
                HStack {
                    Text("水印位置").font(.subheadline)
                    Spacer()
                    Picker("水印位置", selection: Binding(get: { d.watermarkPosition ?? .split }, set: { d.watermarkPosition = $0 })) {
                        ForEach(WatermarkPosition.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }
                HStack {
                    Text("水印字体").font(.subheadline)
                    Spacer()
                    Picker("水印字体", selection: Binding(get: { d.watermarkFont ?? .sans }, set: { d.watermarkFont = $0 })) {
                        ForEach(WatermarkFont.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }
                PLSliderRow(
                    title: "字号大小",
                    value: Binding(get: { d.watermarkScale ?? 1.0 }, set: { d.watermarkScale = $0 }),
                    range: 0.7...1.5,
                    step: 0.01,
                    format: { "\(Int(($0 * 100).rounded()))%" }
                )
                Toggle("显示机型", isOn: Binding(get: { d.watermarkShowDevice ?? true }, set: { d.watermarkShowDevice = $0 })).font(.subheadline)
                Toggle("显示 EXIF 参数", isOn: Binding(get: { d.watermarkShowExif ?? true }, set: { d.watermarkShowExif = $0 })).font(.subheadline)
                Toggle("显示拍摄时间", isOn: Binding(get: { d.watermarkShowDate ?? false }, set: { d.watermarkShowDate = $0 })).font(.subheadline)
            }
            Divider().opacity(0.25)
            Toggle("保存新版本时也存入系统相册", isOn: $d.saveToPhotos).font(.subheadline)
        }
    }

    func save() {
        saving = true
        message = "正在导出全分辨率新版本…"
        var settings = d
        #if DEBUG
        if ProcessInfo.processInfo.environment["PL_TEST_LOCAL"] == "1" { settings.saveToPhotos = false }
        #endif
        settings.saveDNG = false
        settings.keepApplePhoto = false
        let base = shot.baseStemName
        Task {
            let (newURL, res) = await Task.detached(priority: .userInitiated) { [shot, settings] in
                guard let job = try? shot.job(settings) else {
                    return (nil as URL?, Developer.Result(thumb: nil, message: "读取 DNG 失败"))
                }
                return await Developer.processVersion(job, baseStem: base)
            }.value
            message = res.message
            saving = false
            if let newURL {
                savedURL = newURL
                savedSettings = d
                onVersionsChanged(newURL)
            }
        }
    }
}

/// Re-enables native left-edge interactive pop gesture when using a custom yellow Liquid Glass back button.
private struct EnableInteractivePop: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ uiViewController: Controller, context: Context) {}

    final class Controller: UIViewController {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            navigationController?.interactivePopGestureRecognizer?.isEnabled = true
            navigationController?.interactivePopGestureRecognizer?.delegate = nil
        }
    }
}

struct PLSliderRow: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    var step: Float = 0.05
    var format: (Float) -> String = { String(format: "%.2f", $0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(format(value))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: step)
                .accessibilityLabel(title)
        }
    }
}

struct HEIFControl: View {
    @Binding var settings: DevelopSettings

    var body: some View {
        Picker("HEIF 质量", selection: Binding(get: { settings.outputQuality }, set: { settings.heifQuality = $0 })) {
            ForEach(HEIFQuality.allCases, id: \.self) { quality in
                Text(quality.label).tag(quality)
            }
        }
        .accessibilityIdentifier("heifQuality")
        if settings.hdr {
            Text(settings.outputQuality == .fine ? "HDR 增益图与主图同尺寸" : "HDR 增益图宽高各减半，主图保留原尺寸")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct HDRControl: View {
    @Binding var settings: DevelopSettings
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let peak = settings.hdrPeak {
                HStack {
                    Text("HDR 高光上限").font(.subheadline)
                    Spacer()
                    Text(String(format: "%.1f×", peak)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    if abs(peak - DevelopSettings.defaultPeak) >= 0.05 {
                        Button("默认") { settings.hdrPeak = DevelopSettings.defaultPeak }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                    }
                }
                Slider(value: Binding(get: { settings.hdrPeak ?? DevelopSettings.defaultPeak },
                                      set: { settings.hdrPeak = $0 }), in: 1.5...6, step: 0.1)
                    .accessibilityLabel("HDR 高光上限")
            } else {
                Button("旧版配方 · 使用自然 HDR 映射") { settings.hdrPeak = DevelopSettings.defaultPeak }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
            }
        }
    }
}

struct HighlightControls: View {
    @Binding var settings: DevelopSettings
    let front: Bool
    var includeDefringe: Bool = true

    var body: some View {
        PLSliderRow(
            title: "高光压制",
            value: Binding(get: { settings.highlights ?? 0 }, set: {
                settings.highlights = $0
                if $0 > 0 && settings.hdrPeak == nil { settings.hdrPeak = DevelopSettings.defaultPeak }
            }),
            range: 0...1,
            step: 0.05,
            format: { $0.formatted(.percent.precision(.fractionLength(0))) }
        )
        if includeDefringe {
            Toggle("自动去色边", isOn: Binding(get: { settings.defringe ?? false },
                                           set: { settings.defringe = $0 }))
        }
        if front {
            Toggle("逆光人像补光", isOn: Binding(get: { settings.portraitFill ?? false },
                                          set: { settings.portraitFill = $0 }))
        }
    }
}
