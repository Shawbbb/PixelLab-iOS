import SwiftUI
import XCTest
import UIKit
import AVFoundation
import simd
import CoreImage
@testable import PixelLab

final class ImagingTests: XCTestCase {
    @MainActor
    func testPhotoScrollZoomAndDismissal() throws {
        let scroll = PhotoScrollView()
        scroll.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { _ in }
        let url = URL(fileURLWithPath: "/sample.jpg")
        scroll.configure(image, url: url, viewport: nil, hdrAmount: 1, onPull: { _, _ in })
        scroll.layoutIfNeeded()
        XCTAssertTrue(scroll.canPull)
        XCTAssertEqual(scroll.contentSize.width, 390, accuracy: 1)
        XCTAssertEqual(scroll.contentSize.height, 260, accuracy: 1)
        scroll.setZoomScale(3, animated: false)
        XCTAssertFalse(scroll.canPull)
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
        scroll.contentOffset = CGPoint(x: 100, y: 50)
        scroll.layoutIfNeeded()
        scroll.configure(image, url: url, viewport: nil, hdrAmount: 0.8, onPull: { _, _ in })
        XCTAssertEqual(scroll.zoomScale, 3)
        XCTAssertEqual(scroll.contentOffset, CGPoint(x: 100, y: 50))
        scroll.configure(image, url: url.appendingPathExtension("new"), viewport: nil,
                         hdrAmount: 1, onPull: { _, _ in })
        XCTAssertEqual(scroll.zoomScale, 1)
        XCTAssertEqual(scroll.contentOffset, .zero)
        XCTAssertTrue(scroll.canPull)
        scroll.configure(image, url: url, viewport: nil, hdrAmount: 1, onPull: nil)
        XCTAssertFalse(scroll.canPull)
    }

    @MainActor
    func testPhotoPaging() throws {
        let pager = PhotoPages.Pager()
        let size = CGSize(width: 390, height: 700)
        pager.frame = CGRect(origin: .zero, size: size)
        let image = UIGraphicsImageRenderer(size: size).image { _ in }
        let pages = (0..<4).map { index in
            let url = URL(fileURLWithPath: "/page-\(index).jpg")
            return PhotoPages.Page(id: url, url: url, image: image)
        }
        var selected = pages[1].id
        func update(_ range: Range<Int>) {
            pager.update(PhotoPages(pages: Array(pages[range]), current: selected,
                                    viewport: size, hdrAmount: 1, onPage: { selected = $0 },
                                    onPull: { _, _ in }))
            pager.layoutIfNeeded()
        }
        update(0..<3)
        XCTAssertEqual(pager.contentOffset.x, size.width)
        let views = pager.subviews.compactMap { $0 as? PhotoScrollView }
        XCTAssertEqual(views.count, 3)
        let active = try XCTUnwrap(views.first(where: { $0.isUserInteractionEnabled }))
        active.layoutIfNeeded()
        active.setZoomScale(3, animated: false)
        XCTAssertFalse(active.atRest)
        XCTAssertTrue(active.panGestureRecognizer.isEnabled)
        update(0..<3)
        XCTAssertEqual(active.zoomScale, 3)
        active.setZoomScale(1, animated: false)
        XCTAssertTrue(active.atRest)
        XCTAssertFalse(active.panGestureRecognizer.isEnabled)
        XCTAssertTrue(pager.panGestureRecognizer.isEnabled)
        let next = try XCTUnwrap(views.first(where: { $0.frame.minX == size.width * 2 }))
        pager.contentOffset.x = size.width * 2
        pager.scrollViewDidEndDecelerating(pager)
        XCTAssertEqual(selected, pages[2].id)
        update(1..<4)
        XCTAssertEqual(pager.contentOffset.x, size.width)
        XCTAssertTrue(next.isUserInteractionEnabled)
        XCTAssertTrue(next.superview === pager)
        XCTAssertEqual(next.frame.minX, pager.contentOffset.x)
    }

    func testProLensSelection() {
        let pro = Lens.rearChoices(ultraWide: true, tele3x: true)
        XCTAssertEqual(pro.map(\.label), ["0.5×", "1×", "2×", "3×"])
        XCTAssertEqual(Lens.rearChoices(ultraWide: false, tele3x: false), [.back1x, .back2x])
        XCTAssertEqual(Lens.rearChoices(ultraWide: true, tele3x: false), [.ultraWide, .back1x, .back2x])
        XCTAssertTrue(Lens.back1x.sharesCamera(with: .back2x))
        XCTAssertFalse(Lens.back1x.sharesCamera(with: .ultraWide))
        XCTAssertFalse(Lens.back2x.sharesCamera(with: .tele3x))
        XCTAssertFalse(Lens.frontFallback.sharesCamera(with: .back1x))
        XCTAssertEqual(Lens.back2x.adjacent(in: pro, closer: true), .tele3x)
        XCTAssertEqual(Lens.back1x.adjacent(in: pro, closer: false), .ultraWide)
        XCTAssertNil(Lens.tele3x.adjacent(in: pro, closer: true))
        XCTAssertNil(Lens.ultraWide.adjacent(in: pro, closer: false))
    }

    func testPhysicalLensRecipe() throws {
        for lens in Lens.rearChoices(ultraWide: true, tele3x: true) + [.frontFallback, .front] {
            let job = CaptureJob(pipeline: .raw, lens: lens, develop: DevelopSettings(), mirrored: false, crop: nil)
            let data = try JSONEncoder().encode(Recipe(job))
            let recipe = try JSONDecoder().decode(Recipe.self, from: data)
            XCTAssertEqual(recipe.lens, lens)
            XCTAssertEqual(recipe.zoom, lens == .back2x ? 2 : 1)
            if lens == .back2x || lens == .back1x || lens == .front {
                var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                old.removeValue(forKey: "lensID")
                XCTAssertEqual(try JSONDecoder().decode(Recipe.self, from: JSONSerialization.data(withJSONObject: old)).lens, lens)
            }
        }
    }

    func testZoomAndCrop() {
        let img = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 3024, height: 4032))
        for pipe in Pipeline.allCases {
            for lens in Lens.rearChoices(ultraWide: true, tele3x: true) {
                XCTAssertEqual(pipe.hardwareZoom(lens) * pipe.previewZoom(lens), lens.cropZoom)
                if pipe.isRAW { XCTAssertEqual(pipe.hardwareZoom(lens), 1) }
            }
        }
        XCTAssertEqual(Developer.cropTo(img, zoom: 2, aspect: nil).extent, CGRect(x: 0, y: 0, width: 1512, height: 2016))
        XCTAssertEqual(Developer.cropTo(img, zoom: 1, aspect: 4/3).extent.height, 2268)
    }
    func testNoiseAndRecipe() throws {
        var d = DevelopSettings()
        XCTAssertEqual(d.noise(iso: 400), 0.1, accuracy: 0.001)
        XCTAssertLessThan(d.noise(iso: 100), d.noise(iso: 1600))
        d.adaptive = false
        XCTAssertEqual(d.noise(iso: 6400), d.luminanceNR)
        d.look = .gr("negative-film")
        let job = CaptureJob(pipeline: .raw, lens: .back2x, develop: d, mirrored: false, crop: nil)
        job.rawFrames = [(Data(), 4), (Data(), 1)]
        let copy = try JSONDecoder().decode(Recipe.self, from: JSONEncoder().encode(Recipe(job)))
        XCTAssertEqual(copy.settings, d)
        XCTAssertEqual(copy.exposures, [4,1])
        XCTAssertEqual(copy.zoom, 2)
    }
    func testKernelsAndLooks() throws {
        XCTAssertNotNil(PLKernels.finish)
        XCTAssertNotNil(PLKernels.merge)
        XCTAssertNotNil(PLKernels.carry)
        XCTAssertEqual(Look.choices.count, 13)
        for entry in GRLooks.shared.entries { XCTAssertNotNil(GRLooks.shared.cube(entry.id)) }
        let img = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4)).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        var d = DevelopSettings()
        d.sharpness = 0.5
        let result = Developer.finish(img, d)
        var pixel = [Float](repeating: 0, count: 4)
        Developer.ctx.render(result, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 12, y: 12, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        XCTAssertGreaterThan(pixel[0], 0.01)
        XCTAssertEqual(pixel[0], pixel[1], accuracy: 0.002)
        XCTAssertEqual(pixel[1], pixel[2], accuracy: 0.002)
    }
    func testToneZones() throws {
        XCTAssertNotNil(PLKernels.zones)
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        func sample(_ l: CGFloat, _ settings: DevelopSettings) throws -> Float {
            let color = try XCTUnwrap(CIColor(red: l, green: l, blue: l, alpha: 1, colorSpace: space))
            let source = CIImage(color: color).cropped(to: rect)
            var rgba = [Float](repeating: 0, count: 4)
            Developer.ctx.render(Developer.adjustZones(source, settings), toBitmap: &rgba, rowBytes: 16,
                                 bounds: rect, format: .RGBAf, colorSpace: space)
            return rgba[1]
        }
        let base = DevelopSettings()
        var d = base
        d.blackEV = -1
        d.shadowEV = 1
        d.highlightEV = -1
        d.whiteEV = 1
        let decoded = try JSONDecoder().decode(DevelopSettings.self, from: JSONEncoder().encode(d))
        XCTAssertEqual(decoded, d)
        for (l, gain) in [(0.004, 0.5), (0.032, 2.0), (0.18, 1.0), (0.72, 0.5), (5.0, 2.0)] {
            let neutral = try sample(l, base)
            XCTAssertEqual(try sample(l, decoded) / neutral, Float(gain), accuracy: 0.02)
        }
    }

    func testNaturalTone() throws {
        XCTAssertNotNil(PLKernels.tone)
        func value(_ image: CIImage) -> Float {
            var p = [Float](repeating: 0, count: 4)
            Developer.ctx.render(image, toBitmap: &p, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return p[1]
        }
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        for exposure in [0.18, 0.8, 6.0, 0.0] {
            var prevSDR: Float = 0, prevHDR: Float = 0
            for luma: CGFloat in [0, 0.01, 0.03, 0.05, 0.1, 0.18, 0.27, 0.34, 0.45, 0.55, 0.65, 0.72, 0.9, 1, 1.3, 2, 4, 8, 16] {
                let color = try XCTUnwrap(CIColor(red: luma, green: luma, blue: luma, alpha: 1, colorSpace: space))
                let src = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
                let pair = try XCTUnwrap(Developer.naturalTone(src, exposure: exposure, peak: 4.8))
                let low = try XCTUnwrap(Developer.naturalTone(src, exposure: exposure, peak: 1.5))
                let s = value(pair.sdr), h = value(pair.hdr)
                XCTAssertGreaterThanOrEqual(s, prevSDR)
                XCTAssertGreaterThanOrEqual(h, prevHDR)
                XCTAssertLessThanOrEqual(s, 1.001)
                XCTAssertLessThanOrEqual(h, 4.805)
                XCTAssertGreaterThanOrEqual(h, s - 0.001)
                XCTAssertEqual(value(low.sdr), s, accuracy: 0.001)
                XCTAssertLessThanOrEqual(value(low.hdr), 1.501)
                prevSDR = s
                prevHDR = h
            }
            XCTAssertGreaterThan(prevHDR, 3.2)
        }
    }

    func testLegacyHDRSettings() throws {
        let settings = DevelopSettings()
        XCTAssertEqual(settings.hdrPeak, 4.8)
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        data.removeValue(forKey: "hdrPeak")
        data.removeValue(forKey: "highlights")
        data.removeValue(forKey: "defringe")
        let old = try JSONDecoder().decode(DevelopSettings.self, from: JSONSerialization.data(withJSONObject: data))
        XCTAssertNil(old.hdrPeak)
        XCTAssertNil(old.highlights)
        XCTAssertNil(old.defringe)
        XCTAssertEqual(old.hdrAmount, 1)
    }

    func testDarkBracketEdge() throws {
        let merge = LinearMerge()
        let box = CGRect(x: 0, y: 0, width: 8, height: 8)
        merge.inputImage = CIImage(color: .white).cropped(to: box)
        merge.stages = [.init(image: CIImage(color: .black).cropped(to: box), clip: CIVector(x: 1, y: 1, z: 1))]
        let output = try XCTUnwrap(merge.outputImage)
        var px = [Float](repeating: 0, count: 4)
        Developer.ctx.render(output, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 2, y: 2, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        XCTAssertEqual(px[1], 1, accuracy: 0.002)
    }

    func testHighlightShoulder() throws {
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        func output(_ value: CGFloat, _ setting: Float) throws -> [Float] {
            let color = try XCTUnwrap(CIColor(red: value, green: value, blue: value, alpha: 1, colorSpace: space))
            let src = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
            let pair = try XCTUnwrap(Developer.naturalTone(src, exposure: 1.34, peak: 4.8, highlights: setting))
            return [pair.sdr, pair.hdr].map { image in
                var px = [Float](repeating: 0, count: 4)
                Developer.ctx.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                return px[1]
            }
        }
        let unprotected = try output(4.8, 0)
        let protected = try output(4.8, 0.75)
        let wall = try output(2.5, 0.75)
        for i in 0...1 {
            XCTAssertEqual(try output(0.18, 0)[i], try output(0.18, 1)[i], accuracy: 0.001)
            XCTAssertLessThan(protected[i], unprotected[i])
            XCTAssertGreaterThan(protected[i], wall[i])
        }
    }

    func testAutomaticDefringe() throws {
        XCTAssertNotNil(PLKernels.defringe)
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        func filtered(_ color: SIMD3<Float>, flat: Bool) -> SIMD3<Float> {
            var pixels = [Float]()
            for _ in 0..<16 {
                for x in 0..<32 {
                    let c = flat || x == 16 ? color : SIMD3<Float>(repeating: x < 16 ? 0.05 : 0.95)
                    pixels += [c.x,c.y,c.z,1]
                }
            }
            let src = CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: 32*16,
                              size: CGSize(width: 32, height: 16), format: .RGBAf, colorSpace: space)
            let result = Developer.removeFringes(src)
            XCTAssertEqual(src.extent, result.extent)
            var px = [Float](repeating: 0, count: 4)
            Developer.ctx.render(result, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 16, y: 8, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return SIMD3(px[0],px[1],px[2])
        }
        let w = SIMD3<Float>(0.229,0.6917,0.0793)
        for c in [SIMD3<Float>(0.66,0.32,0.64), SIMD3<Float>(0.27,0.56,0.56), SIMD3<Float>(0.3,0.6,0.3)] {
            let v = filtered(c, flat: false)
            XCTAssertLessThan(v.max() - v.min(), 0.09)
            XCTAssertEqual(simd_dot(v,w), simd_dot(c,w), accuracy: 0.001)
            XCTAssertLessThan(simd_distance(filtered(c, flat: true),c), 0.002)
        }
        let violet = SIMD3<Float>(0.75,0.02,0.86)
        XCTAssertLessThan(simd_distance(filtered(violet, flat: false),violet),0.002)
    }

    func testHistogramZoom() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &buffer)
        let pb = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pb, [])
        let ptr = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pb, 0))
        for y in 0..<128 {
            let row = ptr.advanced(by: y * CVPixelBufferGetBytesPerRowOfPlane(pb, 0))
            memset(row, 255, 128)
            if (32..<96).contains(y) { memset(row.advanced(by: 32), 40, 64) }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        XCTAssertEqual(LivePreview.histogram(pb).0, 0.75, accuracy: 0.001)
        XCTAssertEqual(LivePreview.histogram(pb, zoom: 2).0, 0)
    }

    func testBracketReplay() throws {
        guard let shot = Shot.list().first(where: { $0.recipe?.exposures.count == 3 }),
              let recipe = shot.recipe else { throw XCTSkip("No bracket sample") }
        let job = try shot.job(recipe.settings)
        XCTAssertEqual(job.rawFrames.count, 3)
        var notes = [String]()
        let output = try XCTUnwrap(Developer.developRAW(job, notes: &notes))
        XCTAssertTrue(notes.contains("堆栈 3 张"), notes.description)
        XCTAssertNotNil(Developer.thumbnail(output.0))
    }

    func testSDRAndHDR() throws {
        let shots = Shot.list().filter { $0.recipe?.zoom == 2 }
        guard shots.contains(where: { $0.recipe?.settings.hdr == true }),
              shots.contains(where: { $0.recipe?.settings.hdr == false }) else { throw XCTSkip("Need both 2x outputs") }
        for shot in shots {
            let recipe = try XCTUnwrap(shot.recipe)
            let data = try Data(contentsOf: shot.id)
            XCTAssertEqual(Developer.hasGainMap(data), recipe.settings.hdr)
            let img = try XCTUnwrap(CIImage(data: data))
            XCTAssertEqual(min(img.extent.width, img.extent.height), 1512)
            let job = try shot.job(recipe.settings)
            var notes = [String]()
            let replay = try XCTUnwrap(Developer.developRAW(job, notes: &notes))
            XCTAssertEqual(replay.0.extent.size, img.extent.size)
        }
    }

    func testAirRaw() async throws {
        guard let shot = Shot.list().first(where: { $0.hasRaw && $0.id.lastPathComponent.contains("_back1x") && ($0.recipe?.exposures.count ?? 1) == 1 }) else {
            throw XCTSkip("No local Air fixture")
        }
        var d = DevelopSettings()
        d.saveDNG = false
        d.saveToPhotos = false
        d.sharpness = 0.3
        let job = try shot.job(d)
        XCTAssertGreaterThan(job.iso, 0)
        let crop = CaptureJob(pipeline: .raw, lens: .back2x, develop: d, mirrored: false, crop: nil)
        crop.rawFrames = job.rawFrames
        crop.metadata = job.metadata
        var notes = [String]()
        let images = try XCTUnwrap(Developer.developRAW(crop, notes: &notes))
        XCTAssertEqual(images.0.extent.size, CGSize(width: 1512, height: 2016))
        let url = try XCTUnwrap(Developer.write(sdr: images.0, hdr: images.1, meta: [:], name: "test-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(Developer.hasGainMap(try Data(contentsOf: url)))
    }
}

extension ImagingTests {
    func testNaturalExport() throws {
        guard let shot = Shot.list().first(where: { $0.hasRaw && $0.recipe?.exposures.count == 1 }),
              var settings = shot.recipe?.settings else { throw XCTSkip("No local RAW with recipe") }
        settings.hdrPeak = DevelopSettings.defaultPeak
        let job = try shot.job(settings)
        var notes = [String]()
        let (base, hdr) = try XCTUnwrap(Developer.developRAW(job, notes: &notes))
        let url = try XCTUnwrap(Developer.write(sdr: base, hdr: hdr,
            meta: Developer.cleanMetadata(job.metadata), name: "test-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)
        let expanded = try XCTUnwrap(CIImage(data: data, options: [.expandToHDR: true]))
        XCTAssertLessThanOrEqual(expanded.contentHeadroom, DevelopSettings.defaultPeak + 0.05)
        if expanded.contentHeadroom > 1 { XCTAssertTrue(Developer.hasGainMap(data)) }
    }
}

extension ImagingTests {
    func testAutoBracketSelection() {
        XCTAssertEqual(StackMode.auto.offsets(clipped: 0.0004, capacity: 3), [0])
        XCTAssertEqual(StackMode.auto.offsets(clipped: 0.0015, capacity: 3), [0, -2])
        XCTAssertEqual(StackMode.auto.offsets(clipped: 0.005, capacity: 3), [0, -1.5, -3])
        XCTAssertEqual(StackMode.auto.offsets(clipped: 0.01, capacity: 2), [0, -2])
        XCTAssertEqual(StackMode.off.offsets(clipped: 1, capacity: 3), [0])
        XCTAssertEqual(StackMode.ev2.offsets(clipped: 1, capacity: 3), [0, -2])
    }

    func testLocalToneMappingContrast() throws {
        XCTAssertNotNil(PLKernels.logLuma)
        XCTAssertNotNil(PLKernels.tone)
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let box = CGRect(x: 0, y: 0, width: 256, height: 128)
        func patch(_ y: CGFloat, _ rect: CGRect) throws -> CIImage {
            let color = try XCTUnwrap(CIColor(red: y, green: y, blue: y, alpha: 1, colorSpace: space))
            return CIImage(color: color).cropped(to: rect)
        }
        // High-contrast split: dark interior on left (0.04), bright window on right (2.5) with a 2.0 detail bar inside.
        let dark = try patch(0.04, box)
        let bright = try patch(2.5, CGRect(x: 128, y: 0, width: 128, height: 128))
        let detail = try patch(1.9, CGRect(x: 190, y: 0, width: 16, height: 128))
        let scene = detail.composited(over: bright.composited(over: dark))
        let pair = try XCTUnwrap(Developer.naturalTone(scene, exposure: 0.25, peak: 4.8, highlights: 0.75))
        func sample(_ img: CIImage, _ x: Int) -> Float {
            var px = [Float](repeating: 0, count: 4)
            Developer.ctx.render(img, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: 64, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return px[1]
        }
        // Highlight detail inside the bright window remains clearly separated (not dead white).
        let windowBg = sample(pair.sdr, 160)
        let windowDetail = sample(pair.sdr, 198)
        XCTAssertLessThan(windowBg, 0.94)
        XCTAssertGreaterThan(windowBg - windowDetail, 0.025)
        // Shadow side near the bright boundary stays lifted cleanly without dark halo dip.
        let farShadow = sample(pair.sdr, 32)
        let edgeShadow = sample(pair.sdr, 120)
        XCTAssertGreaterThan(farShadow, 0.015)
        XCTAssertGreaterThan(edgeShadow, farShadow * 0.90)
    }

    func testPreviewOverlayKernels() throws {
        XCTAssertNotNil(PLKernels.focusPeaking)
        XCTAssertNotNil(PLKernels.highlightZebra)
        let rect = CGRect(x: 0, y: 0, width: 64, height: 64)
        let hot = CIImage(color: .white).cropped(to: rect)
        let zebra = try XCTUnwrap(PLKernels.highlightZebra?.apply(extent: rect, roiCallback: { _, r in r }, arguments: [hot, Float(0.95), Float(0)]))
        var px = [Float](repeating: 0, count: 4)
        Developer.ctx.render(zebra, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 1, y: 1, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        XCTAssertGreaterThan(px[0], 0.9)
    }

    func testHighlightTexture() throws {
        XCTAssertNotNil(PLKernels.highlightDetail)
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let box = CGRect(x: 0, y: 0, width: 128, height: 64)
        func patch(_ y: CGFloat, _ rect: CGRect) throws -> CIImage {
            let color = try XCTUnwrap(CIColor(red: y, green: y, blue: y, alpha: 1, colorSpace: space))
            return CIImage(color: color).cropped(to: rect)
        }
        let merge = LinearMerge()
        merge.protection = 0.75
        let paper = try patch(2.0, box)
        let fold = try patch(1.86, CGRect(x: 40, y: 0, width: 6, height: 64))
        let lamp = try patch(9, CGRect(x: 90, y: 0, width: 38, height: 64))
        merge.inputImage = lamp.composited(over: fold.composited(over: paper))
        let result = try XCTUnwrap(merge.outputImage)
        func sample(_ x: Int) -> Float {
            var px = [Float](repeating: 0, count: 4)
            Developer.ctx.render(result, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: 32, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return px[1]
        }
        XCTAssertLessThan(sample(43), sample(15) - 0.035)
        XCTAssertGreaterThan(sample(115), sample(15))
        XCTAssertEqual(sample(15), sample(81), accuracy: 0.012)
    }
}

extension ImagingTests {
    func testPortraitMetering() throws {
        XCTAssertEqual(Developer.portraitEV(face: 0.4, background: 0.9), 0)
        XCTAssertEqual(Developer.portraitEV(face: 0.04, background: 0.1), 0)
        XCTAssertEqual(Developer.portraitEV(face: 0.04, background: 0.65), 1.85)
        XCTAssertEqual(Developer.portraitEV(face: 0.07, background: 0.8), 1.72, accuracy: 0.02)
        XCTAssertTrue(DevelopSettings().portraitFill == true)
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(DevelopSettings())) as? [String: Any])
        data.removeValue(forKey: "portraitFill")
        let old = try JSONDecoder().decode(DevelopSettings.self, from: JSONSerialization.data(withJSONObject: data))
        XCTAssertNil(old.portraitFill)
    }

    func testFillIsolation() throws {
        let kernel = try XCTUnwrap(PLKernels.portrait)
        let box = CGRect(x: 0, y: 0, width: 128, height: 128)
        let ellipse = CIVector(x: 64, y: 64, z: 24, w: 32)
        func sample(_ y: CGFloat, x: Int) throws -> Float {
            let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
            let color = try XCTUnwrap(CIColor(red: y, green: y, blue: y, alpha: 1, colorSpace: space))
            let src = CIImage(color: color).cropped(to: box)
            let result = try XCTUnwrap(kernel.apply(extent: box, roiCallback: { _, r in r }, arguments: [src, ellipse, Float(1.85)]))
            var px = [Float](repeating: 0, count: 4)
            Developer.ctx.render(result, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: 64, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return px[1]
        }
        XCTAssertGreaterThan(try sample(0.06, x: 64), 0.15)
        XCTAssertEqual(try sample(0.06, x: 5), 0.06, accuracy: 0.001)
        XCTAssertEqual(try sample(2, x: 64), 2, accuracy: 0.002)
        XCTAssertEqual(try sample(0, x: 64), 0)
    }

    func testShadowOptOut() {
        XCTAssertNotNil(PLKernels.shadow)
        let src = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        var d = DevelopSettings()
        XCTAssertTrue(Developer.cleanShadows(src, iso: 125, settings: d) === src)
        d.adaptive = false
        XCTAssertTrue(Developer.cleanShadows(src, iso: 800, settings: d) === src)
    }
}

extension ImagingTests {
    func testHEIFQualityRecipe() throws {
        var settings = DevelopSettings()
        XCTAssertEqual(settings.outputQuality, .balanced)
        for mode in HEIFQuality.allCases {
            settings.heifQuality = mode
            let data = try JSONEncoder().encode(settings)
            XCTAssertEqual(try JSONDecoder().decode(DevelopSettings.self, from: data).outputQuality, mode)
        }
        settings.heifQuality = nil
        let old = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(DevelopSettings.self, from: old).outputQuality, .fine)
    }

    func testHEIFGainMapDimensions() throws {
        // A front crop can produce an odd gain-map width.
        let rect = CGRect(x: 0, y: 0, width: 514, height: 640)
        let base = CIImage(color: .white).cropped(to: rect)
        let hdr = base.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 1.5]).settingContentHeadroom(2.83)
        for mode in HEIFQuality.allCases {
            let data = try XCTUnwrap(Developer.encode(sdr: base, hdr: hdr, meta: [:], quality: mode))
            let expanded = try XCTUnwrap(CIImage(data: data, options: [.expandToHDR: true]))
            XCTAssertEqual(expanded.extent, rect)
            XCTAssertGreaterThan(expanded.contentHeadroom, 2)
            let map = try XCTUnwrap(CIImage(data: data, options: [.auxiliaryHDRGainMap: true]))
            XCTAssertEqual(map.extent.size, mode == .fine ? rect.size : CGSize(width: 257, height: 320))

            // Verify 8-bit Display P3 + dual gain maps (ISO + Apple legacy) + MakerApple 33/48.
            let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any])
            XCTAssertEqual(props[kCGImagePropertyDepth as String] as? Int, 8)
            XCTAssertNotNil(CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap))
            XCTAssertNotNil(CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap))
            let maker = try XCTUnwrap(props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any])
            XCTAssertNotNil(maker["33"])
            XCTAssertNotNil(maker["48"])

            let sdr = try XCTUnwrap(Developer.encode(sdr: base, hdr: nil, meta: [:], quality: mode))
            XCTAssertFalse(Developer.hasGainMap(sdr))
            XCTAssertEqual(CIImage(data: sdr)?.extent, rect)
        }
    }
}

@MainActor private final class PhotoMotionProbe: NSObject {
    let view: PhotoScrollView
    var stamps: [Double] = []
    init(_ view: PhotoScrollView) { self.view = view }

    @objc func step(_ link: CADisplayLink) {
        stamps.append(link.timestamp)
        let phase = (link.timestamp - stamps[0]) * .pi
        view.zoomScale = 2.5 - 1.5 * cos(phase)
        let size = view.contentSize
        view.contentOffset = CGPoint(x: max(0, size.width - view.bounds.width) * (0.5 + 0.45 * sin(phase)),
                                     y: max(0, size.height - view.bounds.height) * (0.5 + 0.45 * sin(2 * phase)))
    }
}

extension ImagingTests {
    @MainActor
    func testPhotoMotion() async throws {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
              let shot = Shot.list().first, let image = HDRLoader.loadHDR(from: shot.displayURL)
        else { throw XCTSkip("Needs a photo and visible app window") }
        let pager = PhotoPages.Pager()
        pager.frame = window.bounds
        pager.backgroundColor = .black
        window.addSubview(pager)
        defer { pager.removeFromSuperview() }
        let page = PhotoPages.Page(id: shot.id, url: shot.displayURL, image: image)
        pager.update(PhotoPages(pages: [page], current: shot.id, viewport: pager.bounds.size,
                                hdrAmount: 1, onPage: { _ in }, onPull: { _, _ in }))
        pager.layoutIfNeeded()
        let view = try XCTUnwrap(pager.subviews.compactMap { $0 as? PhotoScrollView }.first)
        let probe = PhotoMotionProbe(view)
        let link = CADisplayLink(target: probe, selector: #selector(PhotoMotionProbe.step))
        defer { link.invalidate() }
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        try await Task.sleep(for: .seconds(4))
        link.invalidate()
        let times = Array(probe.stamps.dropFirst(10))
        guard times.count > 2 else { return XCTFail("Missing frame samples") }
        let dt = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }.sorted()
        print("PhotoMotion ticks=\(dt.count) p50=\(dt[dt.count/2]) p95=\(dt[dt.count*95/100]) over25ms=\(dt.filter { $0 > 25 }.count)")
    }
}

extension ImagingTests {
    @MainActor
    func testRAWWorkspace() async throws {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
              let shot = Shot.list().first(where: { $0.hasRaw })
        else { throw XCTSkip("Requires a local RAW pair") }
        let host = UIHostingController(rootView: NavigationStack {
            Review(shot: shot, initialURL: shot.displayURL, onVersionsChanged: { _ in XCTFail("Unexpected save") })
        }.preferredColorScheme(.dark))
        host.view.frame = window.bounds
        window.addSubview(host.view)
        defer { host.view.removeFromSuperview() }
        try await Task.sleep(for: .seconds(3))
        func preview(_ view: UIView) -> PhotoScrollView? {
            if let photo = view as? PhotoScrollView { return photo }
            for subview in view.subviews {
                if let photo = preview(subview) { return photo }
            }
            return nil
        }
        let photo = try XCTUnwrap(preview(host.view))
        XCTAssertEqual(photo.bounds.width, window.bounds.width, accuracy: 1)
        let canvas = try XCTUnwrap(photo.viewForZooming(in: photo))
        XCTAssertTrue(photo.bounds.insetBy(dx: -1, dy: -1).contains(canvas.frame))
        XCTAssertGreaterThan(photo.contentInset.top, 44)
        XCTAssertTrue(photo.topEdgeEffect.isHidden)
        XCTAssertGreaterThanOrEqual(canvas.frame.minY - photo.contentOffset.y, photo.contentInset.top - 1)
        let initialImageHeight = canvas.bounds.height
        XCTAssertEqual(photo.bounds.height, window.bounds.height, accuracy: 1)
        XCTAssertLessThanOrEqual(canvas.frame.maxY - photo.contentOffset.y,
                                 photo.bounds.height - photo.contentInset.bottom + 1)
        photo.setZoomScale(3, animated: false)
        photo.contentOffset.y = 100
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(photo.topEdgeEffect.isHidden)
        XCTAssertGreaterThan(canvas.frame.maxY - photo.contentOffset.y,
                             photo.bounds.height - photo.contentInset.bottom)
        let zoomedSize = canvas.frame.size
        photo.previewBottom += 100
        photo.layoutIfNeeded()
        XCTAssertEqual(photo.zoomScale, 3)
        XCTAssertEqual(canvas.frame.size, zoomedSize)
        photo.setZoomScale(1, animated: false)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(photo.topEdgeEffect.isHidden)
        let compact = UIHostingController(rootView: NavigationStack {
            Review(shot: shot, initialURL: shot.displayURL, onVersionsChanged: { _ in }, collapsed: true)
        }.preferredColorScheme(.dark))
        compact.view.frame = window.bounds
        window.addSubview(compact.view)
        defer { compact.view.removeFromSuperview() }
        try await Task.sleep(for: .seconds(1))
        let large = try XCTUnwrap(preview(compact.view))
        let largeCanvas = try XCTUnwrap(large.viewForZooming(in: large))
        XCTAssertGreaterThanOrEqual(largeCanvas.bounds.height, initialImageHeight)
        XCTAssertEqual(large.bounds.height, window.bounds.height, accuracy: 1)
        XCTAssertTrue(large.topEdgeEffect.isHidden)
        XCTAssertEqual(large.contentInset.bottom, 80 + 8 + 12, accuracy: 1)
        let expanded = UIHostingController(rootView: NavigationStack {
            Review(shot: shot, initialURL: shot.displayURL, onVersionsChanged: { _ in }, listHeight: 1000)
        }.preferredColorScheme(.dark))
        expanded.view.frame = window.bounds
        window.addSubview(expanded.view)
        defer { expanded.view.removeFromSuperview() }
        try await Task.sleep(for: .seconds(1))
        func list(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, !(view is PhotoScrollView) { return scroll }
            for child in view.subviews {
                if let match = list(child) { return match }
            }
            return nil
        }
        let inner = try XCTUnwrap(list(expanded.view))
        let visibleHeight = inner.bounds.height - inner.adjustedContentInset.top - inner.adjustedContentInset.bottom
        XCTAssertEqual(visibleHeight + 106, window.bounds.height / 2, accuracy: 1)
        XCTAssertTrue(inner.isScrollEnabled)
        XCTAssertFalse(try XCTUnwrap(list(host.view)).isScrollEnabled)
        XCTAssertGreaterThan(inner.contentSize.height, visibleHeight)
        let end = inner.contentSize.height + inner.adjustedContentInset.bottom - inner.bounds.height
        inner.contentOffset.y = end
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(inner.contentOffset.y, end, accuracy: 1)
        XCTAssertEqual(inner.bounds.height - inner.adjustedContentInset.top - inner.adjustedContentInset.bottom,
                       visibleHeight, accuracy: 1)
    }
}

extension ImagingTests {
    @MainActor
    func testGridTransitionAndPaging() async throws {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { throw XCTSkip("Needs a visible app window") }
        let shots = Array(Shot.list().prefix(3))
        guard shots.count == 3 else { throw XCTSkip("Requires three local images") }
        for shot in shots { _ = shot.image(320) }
        let tile = CGRect(x: 12, y: 165, width: 120, height: 120)
        var selected: URL? = shots[0].id
        func grid(_ index: Int, expanded: Bool) -> GridReviewPager {
            GridReviewPager(shots: shots, source: Binding(get: { selected }, set: { selected = $0 }),
                            current: shots[index], hasRaw: true, target: tile, expanded: expanded,
                            selectedVersion: .constant(nil), close: { XCTFail("Unexpected close") }, edit: { _ in })
        }
        let host = UIHostingController(rootView: grid(0, expanded: false))
        host.view.frame = window.bounds
        window.addSubview(host.view)
        defer { host.view.removeFromSuperview() }
        func findPager(_ view: UIView) -> PhotoPages.Pager? {
            if let pager = view as? PhotoPages.Pager { return pager }
            for subview in view.subviews {
                if let pager = findPager(subview) { return pager }
            }
            return nil
        }
        try await Task.sleep(for: .milliseconds(150))
        let pager = try XCTUnwrap(findPager(host.view))
        let first = try XCTUnwrap(pager.subviews.compactMap { $0 as? PhotoScrollView }.first { $0.isUserInteractionEnabled })
        let canvas = try XCTUnwrap(first.viewForZooming(in: first))
        let start = canvas.convert(canvas.bounds, to: window)
        XCTAssertEqual(start.width, tile.width, accuracy: 1)
        XCTAssertEqual(start.minX, tile.minX, accuracy: 1)
        withAnimation(.easeInOut(duration: 0.35)) { host.rootView = grid(0, expanded: true) }
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertTrue(pager.isUserInteractionEnabled)
        XCTAssertGreaterThan(canvas.bounds.width, tile.width)
        XCTAssertTrue(window.hitTest(CGPoint(x: window.bounds.midX, y: window.bounds.midY), with: nil)?.isDescendant(of: pager) == true)
        XCTAssertTrue(first.atRest)
        XCTAssertFalse(first.panGestureRecognizer.isEnabled)
        XCTAssertTrue(first.pinchGestureRecognizer?.isEnabled == true)
        XCTAssertTrue(pager.panGestureRecognizer.isEnabled)
        first.setZoomScale(2, animated: false)
        XCTAssertTrue(first.panGestureRecognizer.isEnabled)
        XCTAssertFalse(first.canPull)
        first.setZoomScale(1, animated: false)
        XCTAssertTrue(first.canPull)
        for index in [1, 0] {
            pager.contentOffset.x = CGFloat(index) * pager.bounds.width
            pager.scrollViewDidEndDecelerating(pager)
            XCTAssertEqual(selected, shots[index].id)
            host.rootView = grid(index, expanded: true)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(findPager(host.view) === pager)
            XCTAssertEqual(pager.contentOffset.x, CGFloat(index) * pager.bounds.width, accuracy: 1)
        }
    }
}

extension ImagingTests {
    func testVersionExportWithToneEdits() async throws {
        guard let shot = Shot.list().first(where: { $0.hasRaw && $0.recipe?.exposures.count == 1 }),
              var settings = shot.recipe?.settings else { throw XCTSkip("Needs a single-frame RAW pair") }
        settings.highlightEV = -0.42
        settings.shadowEV = 0.34
        settings.saveToPhotos = false
        settings.keepApplePhoto = false
        settings.saveDNG = false
        let job = try shot.job(settings)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let previous = Developer.outputDirectory
        Developer.outputDirectory = temp
        defer {
            Developer.outputDirectory = previous
            try? FileManager.default.removeItem(at: temp)
        }
        let result = await Developer.processVersion(job, baseStem: shot.baseStemName)
        let url = try XCTUnwrap(result.url)
        XCTAssertTrue(url.lastPathComponent.hasSuffix("_v2.heic"))
        XCTAssertNotNil(HDRLoader.loadHDR(from: url, maxSide: 640))
        let version = ShotVersion(url: url, label: "v2", order: 2)
        XCTAssertEqual(version.recipe?.settings.highlightEV, settings.highlightEV)
        XCTAssertEqual(version.recipe?.settings.shadowEV, settings.shadowEV)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shot.raw.path))
    }
}
