import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Photos
import UIKit
import Vision
import UniformTypeIdentifiers

/// Colour defaults for this phone's Bayer RAW, fitted against Apple's own renders of the same
/// shots (4 back/front pairs). CIRAWFilter's neutral render was 12–15% less saturated and, for
/// DNGs with a high BaselineExposure (front camera ≈ 1.6 EV), 0.6–0.9 EV brighter than Apple,
/// which washed colours out further.
enum RAWColor {
    static let saturation: Float = 1.12
    /// Exposure compensation from the DNG's BaselineExposure tag.
    static func exposureComp(baseline: Float) -> Float { -0.5 * max(0, baseline - 0.1) }
}

final class CaptureJob: @unchecked Sendable {
    let pipeline: Pipeline
    let lens: Lens
    let develop: DevelopSettings
    let mirrored: Bool
    /// Output aspect (width/height) to crop RAW to, nil = sensor native.
    let crop: CGFloat?
    var rawFrames: [(data: Data, exposure: Double)] = []
    var processedData: Data?
    var needsAppleRef = false
    var flashMode: AVCaptureDevice.FlashMode = .off
    var expectedFrames: Int = 1
    var capturedFrames: Int = 0
    var shutterReleased = false
    var tStart: CFAbsoluteTime = 0
    var tShutterReady: CFAbsoluteTime = 0
    var tDelivered: CFAbsoluteTime = 0
    var metadata: [String: Any] = [:]
    var iso: Float {
        let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        return (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? 0
    }
    var rawData: Data? { rawFrames.first?.data }
    init(pipeline: Pipeline, lens: Lens, develop: DevelopSettings, mirrored: Bool, crop: CGFloat?) {
        self.pipeline = pipeline; self.lens = lens; self.develop = develop; self.mirrored = mirrored; self.crop = crop
    }
}

enum Developer {
    struct Result: Sendable { let thumb: UIImage?; let message: String }

    private static let bgLock = NSLock()
    private static var _inBackground = false
    /// Tracks whether the app is in `.background` so Metal GPU RAW develops pause safely
    /// (iOS forbids Metal GPU submission in background) and auto-resume on foreground.
    static var isInBackground: Bool {
        get { bgLock.lock(); defer { bgLock.unlock() }; return _inBackground }
        set { bgLock.lock(); _inBackground = newValue; bgLock.unlock() }
    }

    /// Full-speed Metal GPU context (LivePreview has its own isolated userInteractive CIContext).
    static let ctx = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: false,
    ])
    static let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
    /// Output folder: defaults to the app's Documents, overridden to `sessionContentURL` in LockedCameraCapture.
    private static var _outputDirectory: URL?
    static var outputDirectory: URL? {
        get { bgLock.lock(); defer { bgLock.unlock() }; return _outputDirectory }
        set { bgLock.lock(); _outputDirectory = newValue; bgLock.unlock() }
    }
    static var docs: URL {
        outputDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static func didFlashFire(in metadata: [String: Any]) -> Bool {
        let exifDict = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        return (((exifDict?[kCGImagePropertyExifFlash as String] as? Int) ?? 0) & 1) != 0
    }

    /// Re-develops an existing DNG into a new versioned output (`<baseStem>_v2.heic` + `_v2.json`)
    /// so all versions stay grouped together under the original capture timestamp.
    static func processVersion(_ job: CaptureJob, baseStem: String) async -> (url: URL?, result: Result) {
        let fm = FileManager.default
        var ver = 2
        while fm.fileExists(atPath: docs.appendingPathComponent("\(baseStem)_v\(ver).heic").path) {
            ver += 1
        }
        let name = "\(baseStem)_v\(ver)"
        var notes: [String] = []
        let meta = cleanMetadata(job.metadata)
        guard !job.rawFrames.isEmpty, var (sdr, hdr) = developRAW(job, notes: &notes) else {
            return (nil, Result(thumb: nil, message: "RAW 冲洗失败"))
        }
        if job.develop.watermarkEnabled {
            sdr = applyWatermark(to: sdr, meta: meta, lens: job.lens, settings: job.develop)
            if job.develop.hdr { hdr = applyWatermark(to: hdr, meta: meta, lens: job.lens, settings: job.develop) }
        }
        guard let out = write(sdr: sdr, hdr: job.develop.hdr ? hdr : nil, meta: meta, name: name, quality: job.develop.outputQuality) else {
            return (nil, Result(thumb: nil, message: "保存副本失败"))
        }
        try? Recipe(job).store(nextTo: out)
        var message = "已保存 v\(ver)"
        if job.develop.saveToPhotos {
            message += await saveToPhotos(primary: out, dng: nil, apple: nil) ? " · 已存入相册" : " · 系统相册写入失败"
        }
        return (out, Result(thumb: thumbnail(sdr), message: message))
    }

    /// Safely persists raw frames + recipe to disk when entering background so zero photos are lost
    /// while Metal GPU is unavailable; automatically developed on next foreground activation.
    static func deferToDisk(_ job: CaptureJob) -> String? {
        let base = "PL_\(stamp())_\(job.lens.id)_\(UUID().uuidString.prefix(8))"
        if let raw = job.rawData {
            try? raw.write(to: docs.appendingPathComponent(base + ".dng"), options: .atomic)
            for (i, f) in job.rawFrames.dropFirst().enumerated() {
                try? f.data.write(to: docs.appendingPathComponent(base + "_b\(i + 1).dng"), options: .atomic)
            }
        }
        if let p = job.processedData, job.pipeline.isRAW, job.develop.keepApplePhoto {
            try? p.write(to: docs.appendingPathComponent(base + "_apple.heic"), options: .atomic)
        }
        let pendingURL = docs.appendingPathComponent(base + ".pending.json")
        guard (try? JSONEncoder().encode(Recipe(job)).write(to: pendingURL, options: .atomic)) != nil else {
            return nil
        }
        return base
    }

    /// Finds any `.pending.json` jobs deferred during background suspension.
    static func pendingBaseNames() -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.lastPathComponent.hasSuffix(".pending.json") }
            .map { $0.lastPathComponent.replacingOccurrences(of: ".pending.json", with: "") }
            .sorted()
    }

    /// Develops a previously deferred `.pending.json` + `.dng` job on full-speed Metal GPU.
    /// Wraps all CoreImage/CIRAWFilter/ImageIO work in `autoreleasepool` and clears CIContext caches
    /// after each shot so 15+ consecutive RAW bursts stay at constant memory without ever stalling.
    static func processDeferred(base: String) async -> (ok: Bool, result: Result)? {
        let pendingURL = docs.appendingPathComponent(base + ".pending.json")
        let dngURL = docs.appendingPathComponent(base + ".dng")
        guard let recData = try? Data(contentsOf: pendingURL),
              let recipe = try? JSONDecoder().decode(Recipe.self, from: recData) else {
            try? FileManager.default.removeItem(at: pendingURL)
            return nil
        }
        guard FileManager.default.fileExists(atPath: dngURL.path) else {
            try? FileManager.default.removeItem(at: pendingURL)
            return nil
        }

        // Run all heavy Objective-C/CoreImage/Metal allocations inside an explicit autoreleasepool
        // so Swift Concurrency cooperative threads release 100% of GPU/RAM buffers after each shot.
        let renderOutcome: (out: URL?, thumb: UIImage?, notes: [String]) = autoreleasepool {
            guard let rawData = try? Data(contentsOf: dngURL, options: .mappedIfSafe) else {
                return (nil, nil, ["读取 DNG 失败"])
            }
            let job = CaptureJob(pipeline: recipe.pro ? .proRAW : .raw, lens: recipe.lens,
                                 develop: recipe.settings, mirrored: recipe.mirrored, crop: recipe.crop)
            if let src = CGImageSourceCreateWithData(rawData as CFData, nil) {
                job.metadata = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] ?? [:]
            }
            job.rawFrames = [(rawData, recipe.exposures.first ?? 0)]
            for i in recipe.exposures.indices.dropFirst() {
                let bURL = docs.appendingPathComponent(base + "_b\(i).dng")
                if let bd = try? Data(contentsOf: bURL, options: .mappedIfSafe) {
                    job.rawFrames.append((bd, recipe.exposures[i]))
                }
            }
            var notes: [String] = []
            let meta = cleanMetadata(job.metadata)
            guard var (sdr, hdr) = developRAW(job, notes: &notes) else {
                ctx.clearCaches()
                return (nil, nil, notes.isEmpty ? ["RAW 冲洗失败"] : notes)
            }
            if job.develop.watermarkEnabled {
                sdr = applyWatermark(to: sdr, meta: meta, lens: job.lens, settings: job.develop)
                if job.develop.hdr { hdr = applyWatermark(to: hdr, meta: meta, lens: job.lens, settings: job.develop) }
            }
            let out = write(sdr: sdr, hdr: job.develop.hdr ? hdr : nil, meta: meta, name: base, quality: job.develop.outputQuality)
            let thumbImg = out != nil ? thumbnail(sdr) : nil
            ctx.clearCaches()
            return (out, thumbImg, notes)
        }

        guard let out = renderOutcome.out else {
            // Keep `.pending.json` on disk so if this failed due to background GPU suspension,
            // it will automatically retry on next foreground activation.
            return (false, Result(thumb: nil, message: renderOutcome.notes.first ?? "冲洗暂缓"))
        }

        try? recipe.store(nextTo: out)
        try? FileManager.default.removeItem(at: pendingURL)
        let appleURL = docs.appendingPathComponent(base + "_apple.heic")
        let hasApple = FileManager.default.fileExists(atPath: appleURL.path)
        let gain = (try? Data(contentsOf: out, options: .mappedIfSafe)).map(hasGainMap)
        let format = gain.map { $0 ? "HDR" : "SDR" } ?? "HEIF"
        var msg = "已保存 \(recipe.pro ? "ProRAW" : "RAW") · \(format)"
        if !renderOutcome.notes.isEmpty { msg += " · " + renderOutcome.notes.joined(separator: " · ") }
        if recipe.settings.saveToPhotos {
            msg += await saveToPhotos(primary: out, dng: recipe.settings.saveDNG ? dngURL : nil, apple: hasApple ? appleURL : nil) ? " · 已存入相册" : " · 相册写入失败"
        }
        if !recipe.settings.saveDNG {
            try? FileManager.default.removeItem(at: dngURL)
            for i in recipe.exposures.indices.dropFirst() {
                try? FileManager.default.removeItem(at: docs.appendingPathComponent(base + "_b\(i).dng"))
            }
        }
        return (true, Result(thumb: renderOutcome.thumb, message: msg))
    }

    static func process(_ job: CaptureJob) async -> Result {
        let base = "PL_\(stamp())_\(job.lens.id)_\(UUID().uuidString.prefix(8))"
        var dngURL: URL?
        var appleURL: URL?
        var notes: [String] = []

        if let raw = job.rawData, job.develop.saveDNG {
            let u = docs.appendingPathComponent(base + ".dng")
            if (try? raw.write(to: u, options: .atomic)) != nil { dngURL = u } else { notes.append("DNG 写入失败") }
            for (i, f) in job.rawFrames.dropFirst().enumerated() {
                if (try? f.data.write(to: docs.appendingPathComponent(base + "_b\(i + 1).dng"), options: .atomic)) == nil { notes.append("副帧写入失败") }
            }
        }
        if let p = job.processedData, job.pipeline.isRAW, job.develop.keepApplePhoto {
            let u = docs.appendingPathComponent(base + "_apple.heic")
            if (try? p.write(to: u, options: .atomic)) != nil { appleURL = u } else { notes.append("系统副本写入失败") }
        }

        let meta = cleanMetadata(job.metadata)
        var out: URL?
        var thumb: CIImage?

        if job.pipeline.isRAW {
            guard !job.rawFrames.isEmpty else { return Result(thumb: nil, message: "没有收到 RAW，未生成冲洗成片") }
            guard var (sdr, hdr) = developRAW(job, notes: &notes) else { return Result(thumb: nil, message: "RAW 冲洗失败") }
            if job.develop.watermarkEnabled {
                sdr = applyWatermark(to: sdr, meta: meta, lens: job.lens, settings: job.develop)
                if job.develop.hdr { hdr = applyWatermark(to: hdr, meta: meta, lens: job.lens, settings: job.develop) }
            }
            thumb = sdr
            out = write(sdr: sdr, hdr: job.develop.hdr ? hdr : nil, meta: meta, name: base, quality: job.develop.outputQuality)
        } else if let data = job.processedData {
            let untouched = job.develop.look == .natural && job.develop.grain == 0 && !job.develop.watermarkEnabled
            if untouched && (job.develop.hdr || !hasGainMap(data)) && aspectMatches(data, job.crop) {
                // Apple's file exactly as delivered (keeps its own gain map and EXIF).
                let u = docs.appendingPathComponent(base + ".heic")
                if (try? data.write(to: u, options: .atomic)) != nil { out = u }
                thumb = CIImage(data: data, options: [.applyOrientationProperty: true])
            } else if let hdrIn = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]) {
                let hdrC = cropTo(hdrIn, zoom: 1, aspect: job.crop)
                let hdrS = ctx.calculateHDRStats(for: hdrC) ?? hdrC
                let sdrIn = toneMap(hdrS)
                var sdr = LookOps.apply(job.develop.look, to: sdrIn, grain: job.develop.grain)
                var hdrOut = job.develop.hdr ? carryHeadroom(look: sdr, sdr: sdrIn, hdr: hdrS) : nil
                if job.develop.watermarkEnabled {
                    sdr = applyWatermark(to: sdr, meta: meta, lens: job.lens, settings: job.develop)
                    if let h = hdrOut { hdrOut = applyWatermark(to: h, meta: meta, lens: job.lens, settings: job.develop) }
                }
                thumb = sdr
                out = write(sdr: sdr, hdr: hdrOut, meta: meta, name: base, quality: job.develop.outputQuality)
            }
        }

        guard let out else { return Result(thumb: nil, message: "保存失败") }
        if dngURL != nil {
            do { try Recipe(job).store(nextTo: out) } catch { notes.append("配方保存失败") }
        }
        let gain = (try? Data(contentsOf: out, options: .mappedIfSafe)).map(hasGainMap)
        let format = gain.map { $0 ? "HDR" : "SDR" } ?? "格式未验证"
        var msg = "已保存 \(job.pipeline.title) · \(format)"
        if !notes.isEmpty { msg += " · " + notes.joined(separator: " · ") }
        if job.develop.saveToPhotos {
            msg += await saveToPhotos(primary: out, dng: dngURL, apple: appleURL) ? " · 已存入相册" : " · 相册写入失败"
        }
        return Result(thumb: thumb.flatMap(thumbnail), message: msg)
    }

    private static func watermarkUIFont(style: WatermarkFont, size: CGFloat, bold: Bool) -> UIFont {
        switch style {
        case .sans:
            return UIFont.systemFont(ofSize: size, weight: bold ? .bold : .medium)
        case .mono:
            return UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .medium)
        case .serif:
            let base = UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
            if let desc = base.fontDescriptor.withDesign(.serif) {
                return UIFont(descriptor: desc, size: size)
            }
            return UIFont(name: bold ? "Georgia-Bold" : "Georgia", size: size) ?? base
        }
    }

    /// Minimal pro-camera EXIF watermark (overlay strip or white frame) preserving HDR/SDR dimension parity.
    static func applyWatermark(to image: CIImage, meta: [String: Any], lens: Lens, settings: DevelopSettings) -> CIImage {
        let ext = image.extent
        let w = Int(ext.width.rounded()), h = Int(ext.height.rounded())
        guard w > 200, h > 200 else { return image }
        let style = settings.watermarkStyle ?? .overlay
        let position = settings.watermarkPosition ?? .split
        let fontStyle = settings.watermarkFont ?? .sans
        let scale = CGFloat((settings.watermarkScale ?? 1.0).clamped(to: 0.7...1.5))
        let showDevice = settings.watermarkShowDevice ?? true
        let showExif = settings.watermarkShowExif ?? true
        let showDate = settings.watermarkShowDate ?? false
        let isFrame = style == .frame

        let shortSide = CGFloat(min(w, h))
        let barH = max(isFrame ? 110 : 84, (shortSide * (isFrame ? 0.085 : 0.060) * max(0.88, scale)).rounded())
        let padX = max(28, (shortSide * 0.036).rounded())
        let fontSize = max(16, (shortSide * (isFrame ? 0.017 : 0.0155) * scale).rounded())

        let exif = meta[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = meta[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let model = (tiff?[kCGImagePropertyTIFFModel as String] as? String) ?? "iPhone"

        var rightParts: [String] = []
        if showExif {
            var specs: [String] = []
            if let fl = exif?[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Double, fl > 0 {
                let eff = Int((fl * Double(lens.cropZoom)).rounded())
                specs.append("\(eff)mm")
            }
            if let fnum = exif?[kCGImagePropertyExifFNumber as String] as? Double, fnum > 0 {
                specs.append(String(format: "f/%.1f", fnum))
            }
            if let exp = exif?[kCGImagePropertyExifExposureTime as String] as? Double, exp > 0 {
                specs.append(exp >= 0.5 ? String(format: "%.1fs", exp) : "1/\(Int((1 / exp).rounded()))s")
            }
            if let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.intValue, iso > 0 {
                specs.append("ISO \(iso)")
            }
            if !specs.isEmpty { rightParts.append(specs.joined(separator: "  ")) }
        }
        if showDate {
            let df = DateFormatter()
            df.dateFormat = "yy.MM.dd HH:mm"
            rightParts.append(df.string(from: Date()))
        }
        let rightText = rightParts.joined(separator: "  ·  ")

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = isFrame
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: CGFloat(w), height: barH), format: format)
        let strip = renderer.image { ctx in
            let cg = ctx.cgContext
            if isFrame {
                UIColor.white.setFill()
                cg.fill(CGRect(x: 0, y: 0, width: CGFloat(w), height: barH))
            } else {
                let colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.52).cgColor] as CFArray
                if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                    cg.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: barH), options: [])
                }
            }

            let primaryColor = isFrame ? UIColor(white: 0.1, alpha: 1) : UIColor.white.withAlphaComponent(0.95)
            let secondaryColor = isFrame ? UIColor(white: 0.42, alpha: 1) : UIColor.white.withAlphaComponent(0.75)

            let brandAttr = NSMutableAttributedString(
                string: "PixelLab",
                attributes: [
                    .font: watermarkUIFont(style: fontStyle, size: fontSize * 1.08, bold: true),
                    .foregroundColor: primaryColor,
                ]
            )
            if showDevice {
                brandAttr.append(NSAttributedString(
                    string: "  ·  \(model)",
                    attributes: [
                        .font: watermarkUIFont(style: fontStyle, size: fontSize * 0.92, bold: false),
                        .foregroundColor: secondaryColor,
                    ]
                ))
            }

            let metaAttr = NSAttributedString(
                string: rightText,
                attributes: [
                    .font: watermarkUIFont(style: fontStyle, size: fontSize * 0.92, bold: false),
                    .foregroundColor: isFrame ? UIColor(white: 0.25, alpha: 1) : UIColor.white.withAlphaComponent(0.88),
                ]
            )

            if position == .split {
                let leftSize = brandAttr.size()
                let leftY = isFrame ? (barH - leftSize.height) / 2 : barH - padX * 0.55 - leftSize.height
                brandAttr.draw(at: CGPoint(x: padX, y: leftY))

                if !rightText.isEmpty {
                    let rightSize = metaAttr.size()
                    let rightY = isFrame ? (barH - rightSize.height) / 2 : barH - padX * 0.55 - rightSize.height
                    metaAttr.draw(at: CGPoint(x: CGFloat(w) - padX - rightSize.width, y: rightY))
                }
            } else {
                let combined = NSMutableAttributedString(attributedString: brandAttr)
                if !rightText.isEmpty {
                    combined.append(NSAttributedString(
                        string: "   |   ",
                        attributes: [
                            .font: watermarkUIFont(style: fontStyle, size: fontSize * 0.85, bold: false),
                            .foregroundColor: secondaryColor.withAlphaComponent(0.55),
                        ]
                    ))
                    combined.append(metaAttr)
                }
                let sz = combined.size()
                let y = isFrame ? (barH - sz.height) / 2 : barH - padX * 0.55 - sz.height
                let x: CGFloat
                switch position {
                case .leading: x = padX
                case .center: x = (CGFloat(w) - sz.width) / 2
                case .trailing: x = CGFloat(w) - padX - sz.width
                case .split: x = padX
                }
                combined.draw(at: CGPoint(x: max(padX, x), y: y))
            }
        }
        guard let overlay = CIImage(image: strip) else { return image }
        if isFrame {
            let shifted = image
                .cropped(to: ext)
                .transformed(by: CGAffineTransform(translationX: 0, y: barH))
            let bar = overlay.transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))
            let newExt = CGRect(x: ext.minX, y: ext.minY, width: ext.width, height: ext.height + barH)
            return bar.composited(over: shifted).cropped(to: newExt)
        } else {
            let positioned = overlay.transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))
            return positioned.composited(over: image).cropped(to: ext)
        }
    }

    // MARK: RAW

    static func configure(_ f: CIRAWFilter, _ job: CaptureJob) {
        let d = job.develop
        let comp = job.pipeline == .raw ? RAWColor.exposureComp(baseline: f.baselineExposure) : 0
        f.exposure = d.exposure + comp
        f.boostAmount = 1
        if f.isContrastSupported { f.contrastAmount = d.contrast }
        if f.isSharpnessSupported { f.sharpnessAmount = 0 }
        if f.isDetailSupported { f.detailAmount = 0 }
        let frontNoise: Float = d.adaptive && job.lens.isFront ? min(1, max(0, (job.iso - 280) / 180)) : 0
        if f.isLuminanceNoiseReductionSupported {
            f.luminanceNoiseReductionAmount = min(1, d.noise(iso: job.iso) * (1 + 1.8 * frontNoise))
        }
        if f.isColorNoiseReductionSupported { f.colorNoiseReductionAmount = min(1, d.colorNR * (1 + 0.85 * frontNoise)) }
        if f.isLocalToneMapSupported { f.localToneMapAmount = job.pipeline == .proRAW ? 0.3 : 0 }
        if f.isLensCorrectionSupported { f.isLensCorrectionEnabled = d.lensCorrection }
        if f.isHighlightRecoverySupported { f.isHighlightRecoveryEnabled = true }
    }

    /// One HDR development; SDR is that image tone-mapped (highlights roll off instead of clipping).
    static func developRAW(_ job: CaptureJob, notes: inout [String]) -> (CIImage, CIImage)? {
        guard let refData = job.rawData, let f = CIRAWFilter(imageData: refData, identifierHint: UTType.dng.identifier) else { return nil }
        configure(f, job)
        let frames = job.rawFrames.map { RAWFrame(data: $0.data, exposure: $0.exposure) }
        var merged = false
        if let merge = Stacker.makeMerge(frames: frames, configure: { configure($0, job) }) {
            merge.protection = min(1, max(0, job.develop.highlights ?? 0))
            f.linearSpaceFilter = merge
            merged = true
            notes.append("堆栈 \(merge.stages.count + 1) 张")
        }
        if frames.count > 1 && !merged { notes.append("对齐失败，使用单帧") }
        // A RAW decoder strength is not a display multiplier. Extract a stable linear
        // source even if bracket alignment fails, then map to the requested headroom.
        let legacy = min(2, max(0.3, job.develop.hdrAmount) * (merged ? 1.5 : 1))
        f.extendedDynamicRangeAmount = job.develop.hdrPeak == nil ? legacy : 1.6
        guard var hdr = f.outputImage else { return nil }

        hdr = cropTo(hdr, zoom: job.lens.cropZoom, aspect: job.crop)
        if job.mirrored { hdr = mirror(hdr) }
        if job.develop.defringe == true { hdr = removeFringes(hdr) }
        hdr = cleanShadows(hdr, iso: job.iso, settings: job.develop)
        let flashFired = didFlashFire(in: job.metadata)
        if job.lens.isFront, job.develop.portraitFill == true, !flashFired {
            hdr = fillBacklitPortrait(hdr)
        }
        hdr = finish(hdr, job.develop)
        let sdrBase: CIImage
        let effectiveHighlights = flashFired ? max(job.develop.highlights ?? 0.75, 0.85) : (job.develop.highlights ?? 0)
        if let peak = job.develop.hdrPeak, let pair = naturalTone(hdr, exposure: frames.first?.exposure ?? 0, peak: peak, highlights: effectiveHighlights) {
            sdrBase = pair.sdr
            hdr = pair.hdr
        } else {
            hdr = ctx.calculateHDRStats(for: hdr) ?? hdr
            sdrBase = toneMap(hdr)
        }
        let sdr = LookOps.apply(job.develop.look, to: sdrBase, grain: job.develop.grain)
        if case .natural = job.develop.look, job.develop.grain == 0 { return (sdr, hdr) }
        return (sdr, carryHeadroom(look: sdr, sdr: sdrBase, hdr: hdr, peak: job.develop.hdrPeak))
    }

    static func cleanShadows(_ image: CIImage, iso: Float, settings d: DevelopSettings) -> CIImage {
        guard d.adaptive, iso > 250, let kernel = PLKernels.shadow else { return image }
        let strength = min(1, (iso - 250) / 250)
        let color = min(0.88, 2.2 * d.colorNR) * strength
        let luma = min(0.68, 5.5 * d.luminanceNR) * strength
        let low = image.clampedToExtent().applyingGaussianBlur(sigma: 1.1)
        let broad = image.clampedToExtent().applyingGaussianBlur(sigma: 2.6)
        return kernel.apply(extent: image.extent, roiCallback: { _, r in r },
                            arguments: [image, low, broad, luma, color]) ?? image
    }

    static func portraitEV(face: Float, background: Float) -> Float {
        guard face > 0.005, face < 0.23, background > 0.35 else { return 0 }
        let contrast = min(1, max(0, log2(background / face) - 1.5))
        return min(1.85, log2(0.23 / face)) * contrast
    }

    static func fillBacklitPortrait(_ image: CIImage) -> CIImage {
        guard let kernel = PLKernels.portrait else { return image }
        let e = image.extent
        let scale = 512 / max(e.width, e.height)
        let thumb = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = ctx.createCGImage(thumb, from: thumb.extent, format: .RGBA8,
                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return image }
        let request = VNDetectFaceRectanglesRequest()
        do { try VNImageRequestHandler(cgImage: cg).perform([request]) } catch { return image }
        guard let bounds = request.results?.filter({ $0.confidence > 0.5 })
            .max(by: { $0.boundingBox.width < $1.boundingBox.width })?.boundingBox,
              bounds.width > 0.1 else { return image }

        // Sample in CI's bottom-left coordinates, independent of bitmap row ordering.
        let preview = CIImage(cgImage: cg)
        func mean(_ region: CGRect) -> Float {
            let avg = preview.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: region)])
            var pixel = [Float](repeating: 0, count: 4)
            ctx.render(avg, toBitmap: &pixel, rowBytes: 16, bounds: avg.extent, format: .RGBAf, colorSpace: nil)
            return pixel[0] * 0.229 + pixel[1] * 0.6917 + pixel[2] * 0.0793
        }
        let rect = VNImageRectForNormalizedRect(bounds, cg.width, cg.height)
        let face = mean(rect.insetBy(dx: rect.width * 0.20, dy: rect.height * 0.20))
        let edge = preview.extent.width * 0.20
        let background = max(mean(CGRect(x: 0, y: 0, width: edge, height: preview.extent.height)),
                             mean(CGRect(x: preview.extent.width - edge, y: 0, width: edge, height: preview.extent.height)))
        let ev = portraitEV(face: face, background: background)
        guard ev > 0 else { return image }
        let ellipse = CIVector(x: e.minX + bounds.midX * e.width, y: e.minY + bounds.midY * e.height,
                               z: bounds.width * e.width * 0.62, w: bounds.height * e.height * 0.65)
        return kernel.apply(extent: e, roiCallback: { _, r in r }, arguments: [image, ellipse, ev]) ?? image
    }

    static func removeFringes(_ source: CIImage) -> CIImage {
        guard let kernel = PLKernels.defringe else { return source }
        return kernel.apply(extent: source.extent, roiCallback: { _, rect in
            rect.insetBy(dx: -6, dy: -6)
        }, arguments: [source.clampedToExtent()]) ?? source
    }

    static func naturalTone(_ source: CIImage, exposure: Double, peak: Float, highlights: Float = 0.75) -> (sdr: CIImage, hdr: CIImage)? {
        guard let kernel = PLKernels.tone, let logKernel = PLKernels.logLuma else { return nil }
        // ISO * seconds approximates inverse scene illuminance on the fixed-aperture Air.
        // Blend continuously between the two measured scenes; unknown EXIF stays conservative.
        let t = exposure > 0 && exposure.isFinite ? min(1, max(0, log2(2.4 / exposure) / 3.5)) : 0
        let daylight = Float(t * t * (3 - 2 * t))
        let cap = min(6, max(1.5, peak))
        let ext = source.extent

        // Build multi-scale log2-luminance envelopes on a fast downsampled pyramid (~1-2ms GPU).
        let envMid: CIImage
        let envBroad: CIImage
        let maxDim = max(ext.width, ext.height)
        if maxDim > 16 {
            let scale = min(1.0, 256.0 / maxDim)
            let toOrigin = CGAffineTransform(translationX: -ext.minX, y: -ext.minY)
            let down = source.transformed(by: toOrigin).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let downExt = down.extent
            let logSmall = logKernel.apply(extent: downExt, roiCallback: { _, r in r }, arguments: [down]) ?? down
            let midSmall = logSmall.clampedToExtent().applyingGaussianBlur(sigma: 3.0).cropped(to: downExt)
            let broadSmall = logSmall.clampedToExtent().applyingGaussianBlur(sigma: 14.0).cropped(to: downExt)
            let sx = ext.width / max(downExt.width, 1)
            let sy = ext.height / max(downExt.height, 1)
            let upTransform = CGAffineTransform(translationX: -downExt.minX, y: -downExt.minY)
                .concatenating(CGAffineTransform(scaleX: sx, y: sy))
                .concatenating(CGAffineTransform(translationX: ext.minX, y: ext.minY))
            envMid = midSmall.clampedToExtent().transformed(by: upTransform).cropped(to: ext)
            envBroad = broadSmall.clampedToExtent().transformed(by: upTransform).cropped(to: ext)
        } else {
            let logImg = logKernel.apply(extent: ext, roiCallback: { _, r in r }, arguments: [source]) ?? source
            envMid = logImg
            envBroad = logImg
        }

        func map(_ mode: Float) -> CIImage? {
            kernel.apply(extent: ext, roiCallback: { _, r in r },
                         arguments: [source, envMid, envBroad, daylight, cap, mode, min(1, max(0, highlights))])
        }
        guard let base = map(0), let hdr = map(1) else { return nil }
        return (base.settingContentHeadroom(1), hdr.settingContentHeadroom(0))
    }

    static func adjustZones(_ source: CIImage, _ d: DevelopSettings) -> CIImage {
        let values = [d.blackEV, d.shadowEV, d.highlightEV, d.whiteEV].map { min(1, max(-1, $0 ?? 0)) }
        guard values.contains(where: { $0 != 0 }) else { return source }
        return PLKernels.zones?.apply(extent: source.extent, roiCallback: { _, rect in rect },
                                      arguments: [source, values[0], values[1], values[2], values[3]]) ?? source
    }

    static func finish(_ source: CIImage, _ d: DevelopSettings) -> CIImage {
        let img = adjustZones(source, d)
        let low = d.sharpness > 0 ? img.clampedToExtent().applyingGaussianBlur(sigma: 1.2).cropped(to: img.extent) : img
        if let result = PLKernels.finish?.apply(extent: img.extent, roiCallback: { _, r in r },
                                                arguments: [img, low, d.sharpness, d.saturation, Float(d.adaptive ? 1 : 0)]) {
            return result
        }
        return saturate(img, d.saturation)
    }

    /// Luminance-preserving chroma scale in linear light.
    static func saturate(_ img: CIImage, _ s: Float) -> CIImage {
        guard abs(s - 1) > 0.001 else { return img }
        let r: CGFloat = 0.2290, g: CGFloat = 0.6917, b: CGFloat = 0.0793, k = CGFloat(s), o = 1 - k
        return img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: o * r + k, y: o * g, z: o * b, w: 0),
            "inputGVector": CIVector(x: o * r, y: o * g + k, z: o * b, w: 0),
            "inputBVector": CIVector(x: o * r, y: o * g, z: o * b + k, w: 0),
        ])
    }

    static func toneMap(_ hdr: CIImage) -> CIImage {
        let t = CIFilter.toneMapHeadroom()
        t.inputImage = hdr
        t.sourceHeadroom = max(1, Float(hdr.contentHeadroom))
        t.targetHeadroom = 1
        return t.outputImage ?? hdr
    }

    /// Centre crop for 2× and for the front camera's portrait/landscape frame.
    static func cropTo(_ img: CIImage, zoom: CGFloat, aspect: CGFloat?) -> CIImage {
        var e = img.extent
        if zoom > 1 { e = CGRect(x: e.midX - e.width / zoom / 2, y: e.midY - e.height / zoom / 2, width: e.width / zoom, height: e.height / zoom) }
        if let a = aspect {
            if e.width / e.height > a { let w = e.height * a; e = CGRect(x: e.midX - w / 2, y: e.minY, width: w, height: e.height) }
            else { let h = e.width / a; e = CGRect(x: e.minX, y: e.midY - h / 2, width: e.width, height: h) }
        }
        e = e.integral
        guard e != img.extent else { return img }
        return img.cropped(to: e).transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
    }

    static func mirror(_ img: CIImage) -> CIImage {
        let o = img.oriented(.upMirrored)
        return o.transformed(by: CGAffineTransform(translationX: -o.extent.minX, y: -o.extent.minY))
    }

    static func carryHeadroom(look: CIImage, sdr: CIImage, hdr: CIImage, peak: Float? = nil) -> CIImage {
        guard let k = PLKernels.carry else { return look }
        return k.apply(extent: look.extent, roiCallback: { _, r in r }, arguments: [look, sdr, hdr, peak.map { min(6, max(1.5, $0)) } ?? Float(16)]) ?? look
    }

    // MARK: Output

    /// Apple MakerNote keys 33 & 48 encoding `headroom` for legacy HDR readers (WeChat, Xiaohongshu, etc.).
    static func makerAppleHeadroom(_ headroom: Double) -> [String: Any] {
        let stops = max(0, min(3.0, log2(max(1.0, headroom))))
        let m48 = stops > 2.3 ? max(0.0, (3.0 - stops) / 70.0) : (2.303 - stops) / 0.303
        return ["33": 1.01, "48": m48]
    }

    /// Builds Apple legacy `kCGImageAuxiliaryDataTypeHDRGainMap` auxiliary info (8-bit sRGB grayscale)
    /// so apps that don't yet parse ISO 21496-1 gain maps still recognize and render HDR.
    static func appleGainMapAux(sdr: CIImage, hdr: CIImage, headroom: Double) -> [String: Any]? {
        guard let k = PLKernels.appleGainMap else { return nil }
        let e = sdr.extent
        let w = Int(e.width), h = Int(e.height)
        guard w > 0, h > 0,
              let gainImg = k.apply(extent: e, roiCallback: { _, r in r }, arguments: [sdr, hdr, Float(headroom)]) else {
            return nil
        }
        var bytes = Data(count: w * h)
        bytes.withUnsafeMutableBytes { buf in
            guard let ptr = buf.baseAddress else { return }
            ctx.render(gainImg, toBitmap: ptr, rowBytes: w, bounds: e, format: .L8, colorSpace: nil)
        }
        let meta = CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(meta, "http://ns.apple.com/HDRGainMap/1.0/" as CFString, "HDRGainMap" as CFString, nil)
        CGImageMetadataSetValueWithPath(meta, nil, "HDRGainMap:HDRGainMapVersion" as CFString, 131072 as CFNumber)
        CGImageMetadataSetValueWithPath(meta, nil, "HDRGainMap:HDRGainMapHeadroom" as CFString, headroom as CFNumber)
        return [
            kCGImageAuxiliaryDataInfoData as String: bytes,
            kCGImageAuxiliaryDataInfoDataDescription as String: [
                kCGImagePropertyWidth as String: w,
                kCGImagePropertyHeight as String: h,
                kCGImagePropertyBytesPerRow as String: w,
                kCGImagePropertyPixelFormat as String: kCVPixelFormatType_OneComponent8,
            ],
            kCGImageAuxiliaryDataInfoMetadata as String: meta,
        ]
    }

    static func encode(sdr: CIImage, hdr: CIImage?, meta: [String: Any], quality: HEIFQuality) -> Data? {
        let base = sdr.settingAlphaOne(in: sdr.extent).settingProperties(meta)
        let q = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let hdr else {
            return ctx.heifRepresentation(of: base, format: .RGBA8, colorSpace: p3, options: [q: quality.quality])
        }

        let extended = hdr.settingAlphaOne(in: hdr.extent)
        let e = base.extent
        let half = quality != .fine && e == extended.extent && e.width >= 64 && e.height >= 64
        let target = half
            ? CGRect(x: 0, y: 0, width: ceil(e.width / 2), height: ceil(e.height / 2))
            : CGRect(x: 0, y: 0, width: e.width, height: e.height)
        func sized(_ image: CIImage) -> CIImage {
            let shifted = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            guard half else { return shifted.cropped(to: target) }
            return shifted
                .transformed(by: CGAffineTransform(scaleX: target.width / e.width, y: target.height / e.height))
                .cropped(to: target)
        }

        let mapSDR = sized(base)
        let mapHDR = sized(extended)
        // Use Core Image to compute the ISO 21496-1 gain map and headroom, then write an 8-bit
        // Display P3 HEIC carrying both ISO and Apple legacy gain maps (matching Apple Camera).
        if let proxy = ctx.heifRepresentation(of: mapSDR, format: .RGBA8, colorSpace: p3,
                                              options: [q: 0.95, .hdrImage: mapHDR]),
           let src = CGImageSourceCreateWithData(proxy as CFData, nil),
           let isoAux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [String: Any],
           let headroom = CIImage(data: proxy, options: [.expandToHDR: true])?.contentHeadroom,
           headroom > 1.01,
           let cgBase = ctx.createCGImage(base, from: e, format: .RGBA8, colorSpace: p3) {
            let out = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(out, UTType.heic.identifier as CFString, 1, nil) {
                var props = meta
                props[kCGImageDestinationLossyCompressionQuality as String] = quality.quality
                var maker = props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] ?? [:]
                for (k, v) in makerAppleHeadroom(Double(headroom)) { maker[k] = v }
                props[kCGImagePropertyMakerAppleDictionary as String] = maker
                CGImageDestinationAddImage(dest, cgBase, props as CFDictionary)
                CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeISOGainMap, isoAux as CFDictionary)
                if let appleAux = appleGainMapAux(sdr: mapSDR, hdr: mapHDR, headroom: Double(headroom)) {
                    CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeHDRGainMap, appleAux as CFDictionary)
                }
                if CGImageDestinationFinalize(dest) {
                    return out as Data
                }
            }
        }
        // Fall back to standard 8-bit HEIC with ISO gain map if dual-map assembly fails.
        return ctx.heifRepresentation(of: base, format: .RGBA8, colorSpace: p3,
                                      options: [q: quality.quality, .hdrImage: extended])
    }

    static func write(sdr: CIImage, hdr: CIImage?, meta: [String: Any], name: String,
                      quality: HEIFQuality = .balanced) -> URL? {
        guard let data = encode(sdr: sdr, hdr: hdr, meta: meta, quality: quality) else { return nil }
        let u = docs.appendingPathComponent(name + ".heic")
        return (try? data.write(to: u, options: .atomic)) != nil ? u : nil
    }

    static func aspectMatches(_ data: Data, _ want: CGFloat?) -> Bool {
        guard let want else { return true }
        guard let s = CGImageSourceCreateWithData(data as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? CGFloat, let h = p[kCGImagePropertyPixelHeight] as? CGFloat else { return true }
        let o = (p[kCGImagePropertyOrientation] as? Int) ?? 1
        let a = o >= 5 ? h / w : w / h
        return abs(a - want) / want < 0.01
    }

    static func hasGainMap(_ data: Data) -> Bool {
        guard let s = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceCopyAuxiliaryDataInfoAtIndex(s, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
            || CGImageSourceCopyAuxiliaryDataInfoAtIndex(s, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
    }

    static func cleanMetadata(_ m: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for k in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyExifAuxDictionary] {
            if let v = m[k as String] { out[k as String] = v }
        }
        if var tiff = out[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            tiff[kCGImagePropertyTIFFSoftware as String] = "PixelLab"
            out[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        out[kCGImagePropertyOrientation as String] = 1
        return out
    }

    static func thumbnail(_ img: CIImage) -> UIImage? {
        let s = 240 / max(img.extent.width, img.extent.height)
        let small = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = ctx.createCGImage(small, from: small.extent, format: .RGBA8, colorSpace: p3) else { return nil }
        return UIImage(cgImage: cg)
    }

    static func saveToPhotos(primary: URL, dng: URL?, apple: URL?) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let r = PHAssetCreationRequest.forAsset()
                r.addResource(with: .photo, fileURL: primary, options: nil)
                if let dng {
                    let o = PHAssetResourceCreationOptions()
                    o.uniformTypeIdentifier = UTType.dng.identifier
                    r.addResource(with: .alternatePhoto, fileURL: dng, options: o)
                }
            }
            if let apple {
                try await PHPhotoLibrary.shared().performChanges { PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: apple, options: nil) }
            }
            return true
        } catch { return false }
    }

    static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: Date())
    }
}
