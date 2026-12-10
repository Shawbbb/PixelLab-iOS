import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Photos
import UIKit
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
    var metadata: [String: Any] = [:]
    var rawData: Data? { rawFrames.first?.data }
    init(pipeline: Pipeline, lens: Lens, develop: DevelopSettings, mirrored: Bool, crop: CGFloat?) {
        self.pipeline = pipeline; self.lens = lens; self.develop = develop; self.mirrored = mirrored; self.crop = crop
    }
}

enum Developer {
    struct Result: Sendable { let thumb: UIImage?; let message: String }

    static let ctx = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: false,
    ])
    static let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
    static var docs: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    static func process(_ job: CaptureJob) async -> Result {
        let base = "PL_\(stamp())_\(job.lens.id)"
        var dngURL: URL?
        var appleURL: URL?
        var notes: [String] = []

        if let raw = job.rawData, job.develop.saveDNG {
            let u = docs.appendingPathComponent(base + ".dng")
            if (try? raw.write(to: u)) != nil { dngURL = u }
            for (i, f) in job.rawFrames.dropFirst().enumerated() {
                try? f.data.write(to: docs.appendingPathComponent(base + "_b\(i + 1).dng"))
            }
        }
        if let p = job.processedData, job.pipeline.isRAW, job.develop.keepApplePhoto {
            let u = docs.appendingPathComponent(base + "_apple.heic")
            if (try? p.write(to: u)) != nil { appleURL = u }
        }

        let meta = cleanMetadata(job.metadata)
        var out: URL?
        var thumb: CIImage?

        if job.pipeline.isRAW, !job.rawFrames.isEmpty {
            guard let (sdr, hdr) = developRAW(job, notes: &notes) else { return Result(thumb: nil, message: "RAW 冲洗失败") }
            thumb = sdr
            out = write(sdr: sdr, hdr: job.develop.hdr ? hdr : nil, meta: meta, name: base)
        } else if let data = job.processedData {
            let untouched: Bool = { if case .natural = job.develop.look { return job.develop.grain == 0 }; return false }()
            if untouched && (job.develop.hdr || !hasGainMap(data)) && aspectMatches(data, job.crop) {
                // Apple's file exactly as delivered (keeps its own gain map and EXIF).
                let u = docs.appendingPathComponent(base + ".heic")
                if (try? data.write(to: u)) != nil { out = u }
                thumb = CIImage(data: data, options: [.applyOrientationProperty: true])
            } else if let hdrIn = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]) {
                let hdrC = cropTo(hdrIn, zoom: 1, aspect: job.crop)
                let hdrS = ctx.calculateHDRStats(for: hdrC) ?? hdrC
                let sdrIn = toneMap(hdrS)
                let sdr = LookOps.apply(job.develop.look, to: sdrIn, grain: job.develop.grain)
                thumb = sdr
                out = write(sdr: sdr, hdr: job.develop.hdr ? carryHeadroom(look: sdr, sdr: sdrIn, hdr: hdrS) : nil, meta: meta, name: base)
            }
        }

        guard let out else { return Result(thumb: nil, message: "保存失败") }
        var msg = "已保存 \(job.pipeline.title) · \(job.develop.hdr ? "HDR" : "SDR")"
        if !notes.isEmpty { msg += " · " + notes.joined(separator: " · ") }
        if job.develop.saveToPhotos {
            msg += await saveToPhotos(primary: out, dng: dngURL, apple: appleURL) ? " · 已存入相册" : " · 相册写入失败"
        }
        return Result(thumb: thumb.flatMap(thumbnail), message: msg)
    }

    // MARK: RAW

    static func configure(_ f: CIRAWFilter, _ job: CaptureJob) {
        let d = job.develop
        let comp = job.pipeline == .raw ? RAWColor.exposureComp(baseline: f.baselineExposure) : 0
        f.exposure = d.exposure + comp
        f.boostAmount = 1
        if f.isContrastSupported { f.contrastAmount = d.contrast }
        if f.isSharpnessSupported { f.sharpnessAmount = d.sharpness }
        if f.isDetailSupported { f.detailAmount = d.sharpness }
        if f.isLuminanceNoiseReductionSupported { f.luminanceNoiseReductionAmount = d.luminanceNR }
        if f.isColorNoiseReductionSupported { f.colorNoiseReductionAmount = d.colorNR }
        if f.isLocalToneMapSupported { f.localToneMapAmount = job.pipeline == .proRAW ? 0.3 : 0 }
        if f.isLensCorrectionSupported { f.isLensCorrectionEnabled = d.lensCorrection }
        if f.isHighlightRecoverySupported { f.isHighlightRecoveryEnabled = true }
    }

    /// One HDR development; SDR is that image tone-mapped (highlights roll off instead of clipping).
    static func developRAW(_ job: CaptureJob, notes: inout [String]) -> (CIImage, CIImage)? {
        guard let refData = job.rawData, let f = CIRAWFilter(imageData: refData, identifierHint: UTType.dng.identifier) else { return nil }
        configure(f, job)
        let frames = job.rawFrames.map { RAWFrame(data: $0.data, exposure: $0.exposure) }
        if let merge = Stacker.makeMerge(frames: frames, configure: { configure($0, job) }) {
            f.linearSpaceFilter = merge
            notes.append("堆栈 \(frames.count) 张")
        }
        f.extendedDynamicRangeAmount = max(0.3, job.develop.hdrAmount) * (frames.count > 1 ? 1.5 : 1)
        guard var hdr = f.outputImage else { return nil }

        hdr = cropTo(hdr, zoom: job.lens.cropZoom, aspect: job.crop)
        if job.mirrored { hdr = mirror(hdr) }
        hdr = saturate(hdr, job.develop.saturation)
        hdr = ctx.calculateHDRStats(for: hdr) ?? hdr

        let sdrBase = toneMap(hdr)
        let sdr = LookOps.apply(job.develop.look, to: sdrBase, grain: job.develop.grain)
        if case .natural = job.develop.look, job.develop.grain == 0 { return (sdr, hdr) }
        return (sdr, carryHeadroom(look: sdr, sdr: sdrBase, hdr: hdr))
    }

    /// Luminance-preserving chroma scale in linear light.
    static func saturate(_ img: CIImage, _ s: Float) -> CIImage {
        guard abs(s - 1) > 0.001 else { return img }
        let r: CGFloat = 0.2126, g: CGFloat = 0.7152, b: CGFloat = 0.0722, k = CGFloat(s), o = 1 - k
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

    static func carryHeadroom(look: CIImage, sdr: CIImage, hdr: CIImage) -> CIImage {
        guard let k = PLKernels.carry else { return look }
        return k.apply(extent: look.extent, roiCallback: { _, r in r }, arguments: [look, sdr, hdr]) ?? look
    }

    // MARK: Output

    /// One HEIF: SDR base plus, when `hdr` is given, an ISO 21496-1 / Apple gain map.
    static func write(sdr: CIImage, hdr: CIImage?, meta: [String: Any], name: String) -> URL? {
        let sdrImg = sdr.settingAlphaOne(in: sdr.extent).settingProperties(meta)
        let q = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        var opts: [CIImageRepresentationOption: Any] = [q: 0.95]
        if let hdr { opts[.hdrImage] = hdr.settingAlphaOne(in: hdr.extent) }
        guard let data = try? ctx.heif10Representation(of: sdrImg, colorSpace: p3, options: opts) else { return nil }
        let u = docs.appendingPathComponent(name + ".heic")
        return (try? data.write(to: u)) != nil ? u : nil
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
