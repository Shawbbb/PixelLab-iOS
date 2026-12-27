import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

// MARK: - GR looks (GR Color Engine by callmeSeva, PolyForm Noncommercial 1.0.0)

final class GRLooks: @unchecked Sendable {
    static let shared = GRLooks()
    struct Entry: Decodable { let id: String; let label: String; let mono: Bool; let localContrast: Double; let grain: Double }
    let entries: [Entry]
    private var cubes: [String: Data] = [:]
    private let lock = NSLock()
    static let size = 33

    private init() {
        let url = Bundle.main.url(forResource: "gr_manifest", withExtension: "json")
        entries = url.flatMap { try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: $0)) } ?? []
    }

    static let zh: [String: String] = [
        "standard": "GR 标准", "vivid": "GR 鲜艳", "positive-film": "GR 正片", "negative-film": "GR 负片",
        "bleach-bypass": "GR 漂白", "retro": "GR 复古", "hdr-tone": "GR HDR", "cross-processing": "GR 交叉",
        "monotone": "GR 黑白", "soft-monotone": "GR 柔黑白", "hard-monotone": "GR 硬黑白", "hi-contrast-bw": "GR 高对比黑白",
    ]
    func label(_ id: String) -> String { Self.zh[id] ?? entries.first { $0.id == id }?.label ?? id }
    func entry(_ id: String) -> Entry? { entries.first { $0.id == id } }

    /// RGBA float cube for CIColorCube (r fastest, then g, then b).
    func cube(_ id: String) -> Data? {
        lock.lock()
        if let c = cubes[id] { lock.unlock(); return c }
        lock.unlock()

        guard let url = Bundle.main.url(forResource: "gr_\(id)", withExtension: "lut"),
              let rgb = try? Data(contentsOf: url) else { return nil }
        let n = Self.size * Self.size * Self.size
        let neededBytes = n * 3 * MemoryLayout<Float>.size
        guard rgb.count >= neededBytes else { return nil }

        var rgba = [Float](repeating: 1, count: n * 4)
        rgb.withUnsafeBytes { raw in
            for i in 0..<n {
                let off = i * 3 * MemoryLayout<Float>.size
                rgba[i * 4] = raw.loadUnaligned(fromByteOffset: off, as: Float.self)
                rgba[i * 4 + 1] = raw.loadUnaligned(fromByteOffset: off + 4, as: Float.self)
                rgba[i * 4 + 2] = raw.loadUnaligned(fromByteOffset: off + 8, as: Float.self)
            }
        }
        let d = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        lock.lock()
        cubes[id] = d
        lock.unlock()
        return d
    }
}

// MARK: - Image ops shared by live preview and development

enum LookOps {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Applies an SDR look to a linear working-space image. Values are clamped to SDR by the cube.
    static func apply(_ look: Look, to img: CIImage, grain extraGrain: Float = 0, spatial: Bool = true) -> CIImage {
        var out = img
        if case .gr(let id) = look, let cube = GRLooks.shared.cube(id) {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = img
            f.cubeDimension = Float(GRLooks.size)
            f.cubeData = cube
            f.colorSpace = srgb
            f.extrapolate = false
            out = f.outputImage ?? img
            if spatial, let e = GRLooks.shared.entry(id) {
                if e.localContrast != 0 {
                    let u = CIFilter.unsharpMask()
                    u.inputImage = out
                    u.radius = Float(max(img.extent.width, img.extent.height) * 0.02)
                    u.intensity = Float(e.localContrast)
                    out = u.outputImage?.cropped(to: img.extent) ?? out
                }
                if e.grain > 0 { out = addGrain(out, amount: Float(e.grain) * 0.14) }
            }
        }
        if spatial && extraGrain > 0 { out = addGrain(out, amount: extraGrain * 0.12) }
        return out
    }

    static func addGrain(_ img: CIImage, amount: Float) -> CIImage {
        guard let noise = CIFilter.randomGenerator().outputImage else { return img }
        let m = CIFilter.colorMatrix()
        m.inputImage = noise.cropped(to: img.extent)
        let a = CGFloat(amount)
        m.rVector = CIVector(x: a, y: 0, z: 0, w: 0)
        m.gVector = CIVector(x: a, y: 0, z: 0, w: 0)
        m.bVector = CIVector(x: a, y: 0, z: 0, w: 0)
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        m.biasVector = CIVector(x: -a / 2, y: -a / 2, z: -a / 2, w: 0)
        guard let n = m.outputImage else { return img }
        let add = CIFilter.additionCompositing()
        add.inputImage = n
        add.backgroundImage = img
        return add.outputImage?.cropped(to: img.extent) ?? img
    }
}

