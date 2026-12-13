import QuartzCore
import SwiftUI

/// Simulator self-test (PL_DEMO_BENCH=1): drives the dial with a synthetic 2 s drag + fling and
/// records display-link frame intervals, so smoothness is measured rather than eyeballed.
@MainActor
final class DialBench: NSObject {
    static let shared = DialBench()
    var drive: ((CGFloat?) -> Void)?       // translation in points, nil = release
    private var link: CADisplayLink?
    private var t0: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var intervals: [Double] = []
    private var onDone: (() -> Void)?

    func run() {
        intervals = []; t0 = 0
        link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = l.timestamp
        if t0 == 0 { t0 = now; last = now; return }
        intervals.append((now - last) * 1000); last = now
        let t = now - t0
        if t < 2.0 {
            // slow sweep left, then right: sine of ±240 pt
            drive?(CGFloat(sin(t * .pi) * -240))
        } else if t < 2.02 {
            drive?(nil)
        } else if t > 3.2 {
            link?.invalidate(); link = nil
            report()
        }
    }

    private func report() {
        let s = intervals.sorted()
        let p = { (q: Double) in s[min(s.count - 1, Int(Double(s.count) * q))] }
        #if !APP_EXTENSION
        let screen = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen
        let target = 1000.0 / Double(screen?.maximumFramesPerSecond ?? 60)
        #else
        let target = 1000.0 / 60.0
        #endif
        let hitches = intervals.filter { $0 > target * 1.5 }.count
        let msg = String(format: "DIAL_BENCH frames=%d target=%.1fms p50=%.1f p95=%.1f max=%.1f hitches(>1.5x)=%d", intervals.count, target, p(0.5), p(0.95), s.last ?? 0, hitches)
        print(msg)
        NSLog("%@", msg)
        try? msg.write(to: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("dial_bench.txt"), atomically: true, encoding: .utf8)
    }
}
