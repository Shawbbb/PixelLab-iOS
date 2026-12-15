import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import UniformTypeIdentifiers
import Vision

/// Custom Core Image kernels from Kernels.metal.
enum PLKernels {
    static let library: Data? = Bundle.main.url(forResource: "default", withExtension: "metallib").flatMap { try? Data(contentsOf: $0) }
    static let highlightDetail = library.flatMap { try? CIKernel(functionName: "plHighlightDetail", fromMetalLibraryData: $0) }
    static let merge: CIKernel? = library.flatMap { try? CIKernel(functionName: "plHighlightMerge", fromMetalLibraryData: $0) }
    static let defringe: CIKernel? = library.flatMap { try? CIKernel(functionName: "plDefringe", fromMetalLibraryData: $0) }
    static let portrait = library.flatMap { try? CIKernel(functionName: "plPortraitFill", fromMetalLibraryData: $0) }
    static let shadow = library.flatMap { try? CIKernel(functionName: "plShadowClean", fromMetalLibraryData: $0) }
    static let logLuma: CIKernel? = library.flatMap { try? CIKernel(functionName: "plLogLuma", fromMetalLibraryData: $0) }
    static let tone: CIKernel? = library.flatMap { try? CIKernel(functionName: "plNaturalTone", fromMetalLibraryData: $0) }
    static let zones = library.flatMap { try? CIKernel(functionName: "plToneZones", fromMetalLibraryData: $0) }
    static let finish: CIKernel? = library.flatMap { try? CIKernel(functionName: "plFinish", fromMetalLibraryData: $0) }
    static let carry: CIKernel? = library.flatMap { try? CIKernel(functionName: "plCarryHeadroom", fromMetalLibraryData: $0) }
    static let appleGainMap: CIKernel? = library.flatMap { try? CIKernel(functionName: "plAppleGainMap", fromMetalLibraryData: $0) }
    static let focusPeaking: CIKernel? = library.flatMap { try? CIKernel(functionName: "plFocusPeaking", fromMetalLibraryData: $0) }
    static let highlightZebra: CIKernel? = library.flatMap { try? CIKernel(functionName: "plHighlightZebra", fromMetalLibraryData: $0) }
}

/// Passes the RAW pipeline's scene-linear image through unchanged and remembers it.
final class LinearProbe: CIFilter {
    @objc dynamic var inputImage: CIImage?
    private(set) var captured: CIImage?
    override var outputImage: CIImage? { captured = inputImage; return inputImage }
}

/// Replaces near-saturated pixels of the reference frame with darker, exposure-matched frames.
/// Runs as CIRAWFilter.linearSpaceFilter, i.e. before the tone curve and HDR handling, so the
/// merged image is developed exactly like a single frame with more highlight range.
final class LinearMerge: CIFilter {
    struct Stage { let image: CIImage; let clip: CIVector }
    @objc dynamic var inputImage: CIImage?
    var stages: [Stage] = []
    var protection: Float = 0
    override var outputImage: CIImage? {
        guard var img = inputImage, let k = PLKernels.merge else { return inputImage }
        for s in stages {
            img = k.apply(extent: img.extent, roiCallback: { _, r in r }, arguments: [img, s.image, s.clip, 0.69, 0.92]) ?? img
        }
        guard protection > 0, let k = PLKernels.highlightDetail else { return img }
        let guide = img.clampedToExtent().applyingGaussianBlur(sigma: 1.4)
        return k.apply(extent: img.extent, roiCallback: { index, r in
            index == 0 ? r.insetBy(dx: -17, dy: -17) : r
        }, arguments: [img.clampedToExtent(), guide, protection]) ?? img
    }
}

struct RAWFrame { let data: Data; let exposure: Double }

enum Stacker {
    static let ctx = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: false,
    ])

    /// Builds a merge filter for `frames` (brightest first = reference). Returns nil for one frame.
    /// `configure` must apply the same development settings to every CIRAWFilter.
    static func makeMerge(frames: [RAWFrame], configure: (CIRAWFilter) -> Void, log: (String) -> Void = { _ in }) -> LinearMerge? {
        guard PLKernels.merge != nil, frames.count > 1 else { return nil }
        let sorted = frames.sorted { $0.exposure > $1.exposure }
        guard let refE = sorted.first?.exposure, refE > 0 else { return nil }

        func linear(_ f: RAWFrame, wb: (Float, Float)?) -> CIImage? {
            guard let r = CIRAWFilter(imageData: f.data, identifierHint: UTType.dng.identifier) else { return nil }
            configure(r)
            if let wb { r.neutralTemperature = wb.0; r.neutralTint = wb.1 }
            let probe = LinearProbe()
            r.linearSpaceFilter = probe
            _ = r.outputImage
            return probe.captured
        }

        guard let refRAW = CIRAWFilter(imageData: sorted[0].data, identifierHint: UTType.dng.identifier) else { return nil }
        let wb = (refRAW.neutralTemperature, refRAW.neutralTint)
        guard let ref = linear(sorted[0], wb: nil) else { return nil }

        // Per-channel saturation level of the reference frame.
        var clip = channelMax(ref)
        var stages: [LinearMerge.Stage] = []
        for f in sorted.dropFirst() {
            guard f.exposure > 0, var dark = linear(f, wb: wb) else { continue }
            let gain = Float(refE / f.exposure)
            dark = dark.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(gain), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(gain), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(gain), w: 0),
            ])
            guard let shift = align(reference: ref, moving: dark) else { continue }
            if shift != .zero {
                dark = dark.transformed(by: CGAffineTransform(translationX: shift.x, y: shift.y)).clampedToExtent().cropped(to: ref.extent)
            }
            log(String(format: "stack: gain %.2f (%.1f EV) shift (%.1f, %.1f)", gain, log2(gain), shift.x, shift.y))
            stages.append(.init(image: dark, clip: clip))
            // After this stage, the merged image saturates where the darker frame saturates.
            clip = CIVector(x: clip.x * CGFloat(gain), y: clip.y * CGFloat(gain), z: clip.z * CGFloat(gain))
        }
        guard !stages.isEmpty else { return nil }
        let m = LinearMerge()
        m.stages = stages
        return m
    }

    static func channelMax(_ img: CIImage) -> CIVector {
        let f = CIFilter.areaMaximum()
        f.inputImage = img
        f.extent = img.extent
        var px = [Float](repeating: 0, count: 4)
        if let o = f.outputImage {
            ctx.render(o, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        }
        return CIVector(x: CGFloat(max(px[0], 1e-3)), y: CGFloat(max(px[1], 1e-3)), z: CGFloat(max(px[2], 1e-3)))
    }

    /// Global translation that maps `moving` onto `reference`, in full-resolution pixels.
    static func align(reference: CIImage, moving: CIImage) -> CGPoint? {
        let e = reference.extent
        let s = 1024 / max(e.width, e.height)
        let box = CGRect(x: 0, y: 0, width: (e.width * s).rounded(.down), height: (e.height * s).rounded(.down))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        func small(_ i: CIImage) -> CGImage? {
            let t = i.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY).scaledBy(x: s, y: s))
            return ctx.createCGImage(t.cropped(to: box), from: box, format: .RGBA8, colorSpace: srgb)
        }
        guard let a = small(reference), let b = small(moving) else { return nil }
        let req = VNTranslationalImageRegistrationRequest(targetedCGImage: b, options: [:])
        do { try VNImageRequestHandler(cgImage: a, options: [:]).perform([req]) } catch { return nil }
        guard let o = req.results?.first as? VNImageTranslationAlignmentObservation else { return nil }
        let t = o.alignmentTransform
        // Ignore implausible shifts (registration failure on low-texture scenes).
        guard abs(t.tx) < box.width * 0.08, abs(t.ty) < box.height * 0.08 else { return nil }
        return CGPoint(x: t.tx / s, y: t.ty / s)
    }
}
