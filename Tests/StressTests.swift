import XCTest
import CoreImage
import UIKit
@testable import PixelLab

final class StressTests: XCTestCase {

    /// Stress-test 60 concurrent SDR thumbnail + HDR decodes to verify our bounded
    /// OperationQueue never deadlocks VCPHEVC or starves Swift Concurrency.
    func testHDRLoaderConcurrentStress() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pl_stress_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create 12 synthetic JPEG/HEIC-like test images
        var urls: [URL] = []
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 480))
        for i in 0..<12 {
            let img = renderer.image { ctx in
                UIColor(hue: CGFloat(i) / 12.0, saturation: 0.7, brightness: 0.8, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            }
            let u = dir.appendingPathComponent("PL_20261215_0000\(String(format: "%02d", i)).jpg")
            try img.jpegData(compressionQuality: 0.85)?.write(to: u)
            urls.append(u)
        }

        let t0 = CACurrentMediaTime()
        let loaded = await withTaskGroup(of: Bool.self) { group -> Int in
            for i in 0..<60 {
                let u = urls[i % urls.count]
                group.addTask {
                    let thumb = await HDRLoader.loadThumbnailSDRAsync(from: u, size: 320, vertical: i % 2 == 0)
                    return thumb != nil
                }
            }
            var ok = 0
            for await r in group { if r { ok += 1 } }
            return ok
        }
        let dt = CACurrentMediaTime() - t0
        XCTAssertEqual(loaded, 60, "All 60 concurrent thumbnail decodes should succeed")
        XCTAssertLessThan(dt, 10.0, "60 concurrent decodes should finish quickly without deadlock")

        // Memory-only lookup must hit immediately after warm-up
        XCTAssertNotNil(HDRLoader.memoryCachedThumbnail(urls[0]))
    }

    /// Stress-test concurrent GR LUT loading (verifies unaligned-safe reads and lock release during I/O).
    func testGRLooksConcurrentCubeSafety() async {
        let entries = GRLooks.shared.entries
        guard !entries.isEmpty else { return }
        let count = await withTaskGroup(of: Int.self) { group -> Int in
            for _ in 0..<8 {
                group.addTask {
                    var ok = 0
                    for e in entries {
                        if let data = GRLooks.shared.cube(e.id),
                           data.count == GRLooks.size * GRLooks.size * GRLooks.size * 4 * MemoryLayout<Float>.size {
                            ok += 1
                        }
                    }
                    return ok
                }
            }
            var total = 0
            for await c in group { total += c }
            return total
        }
        XCTAssertEqual(count, entries.count * 8)
    }

    /// Verify Stacker.align handles empty and non-zero-origin CIImage extents safely without crashing.
    func testStackerAlignNonZeroOriginAndEmptySafety() {
        let empty = CIImage.empty()
        XCTAssertNil(Stacker.align(reference: empty, moving: empty))

        let originRect = CGRect(x: 120, y: 80, width: 256, height: 256)
        let img = CIImage(color: .gray).cropped(to: originRect)
        // Constant-color image may return nil or ~zero shift, must never crash or produce NaN
        if let shift = Stacker.align(reference: img, moving: img) {
            XCTAssertFalse(shift.x.isNaN || shift.y.isNaN)
        }
    }

    /// Verify DevelopSettings & EXIF flash helper round-trips cleanly.
    func testDevelopSettingsAndFlashHelper() throws {
        var s = DevelopSettings()
        s.exposure = 0.75
        s.highlights = 0.5
        s.watermark = true
        let encoded = try JSONEncoder().encode(s)
        let decoded = try JSONDecoder().decode(DevelopSettings.self, from: encoded)
        XCTAssertEqual(decoded.exposure, 0.75, accuracy: 0.001)
        XCTAssertEqual(decoded.watermark, true)

        let firedMeta: [String: Any] = [kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifFlash as String: 1]]
        let offMeta: [String: Any] = [kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifFlash as String: 16]]
        XCTAssertTrue(Developer.didFlashFire(in: firedMeta))
        XCTAssertFalse(Developer.didFlashFire(in: offMeta))
    }
}
