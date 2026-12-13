import SwiftUI
import UIKit

/// Every parameter is mapped onto the same ruler: `steps` equal ticks, one tick = one `step`
/// of the parameter, a labelled major tick every `major` ticks. Spacing is identical for all
/// parameters, so the dial feels the same whatever is being edited.
struct DialSpec {
    var steps: Int                      // number of ticks - 1
    var major: Int = 10                 // ticks between labels
    var majorOffset: Int = 0            // first labelled tick
    var center: Int? = nil              // detent tick (0 EV, default saturation…)
    var label: (Int) -> String          // label at a major tick
}

/// Bridges external horizontal drags (e.g. from parameter buttons) directly into `DialRuler`
/// so direction, fractional movement, center detent, and inertial coasting are 100% identical.
@MainActor final class DialBridge {
    private var owner: UUID?
    private var attachedKey: String?
    private var onDrag: ((CGFloat, Int) -> Void)?
    private var onEnd: ((CGFloat) -> Void)?
    private var pending: (key: String, tx: CGFloat, startTick: Int)?

    func attach(key: String, id: UUID, onDrag: @escaping (CGFloat, Int) -> Void, onEnd: @escaping (CGFloat) -> Void) {
        self.owner = id
        self.attachedKey = key
        self.onDrag = onDrag
        self.onEnd = onEnd
        if let p = pending, p.key == key {
            onDrag(p.tx, p.startTick)
        }
    }

    func detach(id: UUID) {
        guard owner == id else { return }
        owner = nil
        attachedKey = nil
        onDrag = nil
        onEnd = nil
    }

    func dragChanged(key: String, tx: CGFloat, startTick: Int) {
        pending = (key, tx, startTick)
        if attachedKey == key {
            onDrag?(tx, startTick)
        }
    }

    func dragEnded(key: String, velocity vx: CGFloat) {
        if pending?.key == key { pending = nil }
        if attachedKey == key {
            onEnd?(vx)
        }
    }
}

/// Zoom-ring ruler. Drag moves a local offset at 120 Hz without touching the model; the model is
/// updated only when the tick under the marker changes (throttled), and once more on release.
/// Releasing with speed coasts with deceleration and settles on a tick.
struct DialRuler: View {
    let spec: DialSpec
    /// Current tick in the model.
    let tick: Int
    let active: Bool
    var bridgeKey: String = ""
    var bridge: DialBridge? = nil
    let onChange: (Int) -> Void

    static let spacing: CGFloat = 12

    @State private var bridgeID = UUID()
    @State private var offset: CGFloat = 0           // live position in ticks (fractional)
    @State private var dragBase: CGFloat?
    @State private var lastSent: Int = .min
    @State private var coast: Task<Void, Never>?

    var body: some View {
        Canvas(rendersAsynchronously: false) { ctx, size in
            let mid = size.width / 2
            let pos = dragBase == nil && coast == nil ? CGFloat(tick) : offset
            let half = Int(size.width / Self.spacing / 2) + 2
            let first = max(0, Int(pos.rounded(.down)) - half), last = min(spec.steps, Int(pos.rounded(.up)) + half)
            if first <= last {
                for i in first...last {
                    let x = mid + (CGFloat(i) - pos) * Self.spacing
                    let k = ((i - spec.majorOffset) % spec.major + spec.major) % spec.major
                    let major = k == 0
                    let mid5 = spec.major % 2 == 0 && k == spec.major / 2
                    let fade = max(0, 1 - abs(x - mid) / mid)
                    let h: CGFloat = major ? 14 : (mid5 ? 9 : 5)
                    ctx.fill(Path(CGRect(x: x - (major ? 0.75 : 0.5), y: 20, width: major ? 1.5 : 1, height: h)),
                             with: .color(.white.opacity(0.18 + 0.7 * fade)))
                    if major {
                        ctx.draw(Text(spec.label(i)).font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.3 + 0.6 * fade)),
                                 at: CGPoint(x: x, y: 46))
                    }
                }
            }
            if let c = spec.center {
                let x = mid + (CGFloat(c) - pos) * Self.spacing
                ctx.fill(Path(ellipseIn: CGRect(x: x - 2, y: 12, width: 4, height: 4)), with: .color(.white.opacity(0.75)))
            }
            ctx.fill(Path(CGRect(x: mid - 1, y: 14, width: 2, height: 26)), with: .color(active ? .yellow : .white))
        }
        .frame(height: 58)
        .contentShape(Rectangle())
        .gesture(drag)
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.18),
                                     .init(color: .black, location: 0.82), .init(color: .clear, location: 1)],
                             startPoint: .leading, endPoint: .trailing))
        .onDisappear {
            coast?.cancel()
            bridge?.detach(id: bridgeID)
        }
        .onAppear {
            bridge?.attach(key: bridgeKey, id: bridgeID, onDrag: { dragChanged($0, startTick: $1) }, onEnd: { dragEnded(velocity: $0) })
            DialBench.shared.drive = { tr in
                if let tr { dragChanged(tr) } else { dragEnded(velocity: -1800) }
            }
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in dragChanged(g.translation.width) }
            .onEnded { g in dragEnded(velocity: g.velocity.width) }
    }

    private func dragChanged(_ tx: CGFloat, startTick: Int? = nil) {
        if dragBase == nil {
            coast?.cancel(); coast = nil
            let base = startTick ?? tick
            dragBase = CGFloat(base); offset = CGFloat(base); lastSent = base
            PLHaptics.prepareSelection()
        }
        set(dragBase! - tx / Self.spacing, final: false)
    }

    private func dragEnded(velocity vx: CGFloat) {
                let v = -vx / Self.spacing        // ticks per second
                dragBase = nil
                guard abs(v) > 8 else { settle(); return }
                coast = Task { @MainActor in
                    var vel = v, p = offset
                    let dt: CGFloat = 1.0 / 120
                    while abs(vel) > 3, !Task.isCancelled {
                        p += vel * dt; vel *= 0.94
                        if p <= 0 || p >= CGFloat(spec.steps) { p = min(max(p, 0), CGFloat(spec.steps)); break }
                        set(p, final: false)
                        try? await Task.sleep(nanoseconds: 8_333_333)
                    }
                    offset = p
                    coast = nil
                    settle()
                }
    }

    private func set(_ p: CGFloat, final: Bool) {
        var q = min(max(p, 0), CGFloat(spec.steps))
        if let c = spec.center, abs(q - CGFloat(c)) < 0.6 { q = CGFloat(c) }   // detent
        offset = q
        let t = Int(q.rounded())
        if t != lastSent {
            lastSent = t
            PLHaptics.selection()
            onChange(t)
        }
    }

    private func settle() {
        let t = Int(offset.rounded())
        withAnimation(.snappy(duration: 0.18)) { offset = CGFloat(t) }
        if t != lastSent { lastSent = t; onChange(t) }
    }
}
