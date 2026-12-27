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
    private var onEnd: ((CGFloat, (() -> Void)?) -> Void)?
    private var pending: (key: String, tx: CGFloat, startTick: Int)?

    func attach(key: String, id: UUID, onDrag: @escaping (CGFloat, Int) -> Void, onEnd: @escaping (CGFloat, (() -> Void)?) -> Void) {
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

    func dragEnded(key: String, velocity vx: CGFloat, onSettled: (() -> Void)? = nil) {
        if pending?.key == key { pending = nil }
        if attachedKey == key, let onEnd {
            onEnd(vx, onSettled)
        } else {
            onSettled?()
        }
    }
}

enum DialColorStyle {
    case plain
    /// Cool Blue (2500K) → Neutral White (5500K) → Warm Amber/Yellow (10000K)
    case wbTemp
    /// Green (-50) → Neutral White (0) → Magenta (+50)
    case wbTint

    func tickColor(fraction f: Double) -> Color {
        let t = min(1, max(0, f))
        switch self {
        case .plain:
            return .white
        case .wbTemp:
            // Blue (0.28, 0.64, 1.0) → White (1,1,1) at t=0.40 (5500K) → Amber (1.0, 0.72, 0.20)
            if t < 0.40 {
                let u = t / 0.40
                return Color(red: 0.28 + 0.72 * u, green: 0.64 + 0.36 * u, blue: 1.0)
            } else {
                let u = (t - 0.40) / 0.60
                return Color(red: 1.0, green: 1.0 - 0.26 * u, blue: 1.0 - 0.80 * u)
            }
        case .wbTint:
            // Green (0.22, 0.86, 0.48) → White (1,1,1) at t=0.50 → Magenta (0.96, 0.30, 0.80)
            if t < 0.50 {
                let u = t / 0.50
                return Color(red: 0.22 + 0.78 * u, green: 0.86 + 0.14 * u, blue: 0.48 + 0.52 * u)
            } else {
                let u = (t - 0.50) / 0.50
                return Color(red: 1.0 - 0.04 * u, green: 1.0 - 0.70 * u, blue: 1.0 - 0.20 * u)
            }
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
    var colorStyle: DialColorStyle = .plain
    var tickSpacing: CGFloat = DialRuler.spacing
    var bridgeKey: String = ""
    var bridge: DialBridge? = nil
    var onInteract: (() -> Void)? = nil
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
            let half = Int(size.width / tickSpacing / 2) + 2
            let first = max(0, Int(pos.rounded(.down)) - half), last = min(spec.steps, Int(pos.rounded(.up)) + half)
            let denom = max(1.0, Double(spec.steps))
            if spec.steps > 0, first <= last {
                for i in first...last {
                    let x = mid + (CGFloat(i) - pos) * tickSpacing
                    let k = ((i - spec.majorOffset) % spec.major + spec.major) % spec.major
                    let major = k == 0
                    let mid5 = spec.major % 2 == 0 && k == spec.major / 2
                    let fade = max(0, 1 - abs(x - mid) / max(mid, 1))
                    let h: CGFloat = major ? 12 : (mid5 ? 8 : 5)
                    let baseColor = colorStyle.tickColor(fraction: Double(i) / denom)
                    ctx.fill(Path(CGRect(x: x - (major ? 0.75 : 0.5), y: 11, width: major ? 1.5 : 1, height: h)),
                             with: .color(baseColor.opacity(0.24 + 0.72 * fade)))
                    if major {
                        ctx.draw(Text(spec.label(i)).font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                                    .foregroundStyle(baseColor.opacity(0.35 + 0.62 * fade)),
                                 at: CGPoint(x: x, y: 34))
                    }
                }
            }
            if let c = spec.center {
                let x = mid + (CGFloat(c) - pos) * tickSpacing
                ctx.fill(Path(ellipseIn: CGRect(x: x - 2, y: 4, width: 4, height: 4)), with: .color(.white.opacity(0.75)))
            }
            let needleColor: Color = colorStyle == .plain
                ? (active ? .yellow : .white)
                : colorStyle.tickColor(fraction: Double(pos) / denom)
            ctx.fill(Path(CGRect(x: mid - 1, y: 6, width: 2, height: 21)), with: .color(needleColor))
        }
        .frame(height: 42)
        .contentShape(Rectangle())
        .gesture(drag)
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.14),
                                     .init(color: .black, location: 0.86), .init(color: .clear, location: 1)],
                             startPoint: .leading, endPoint: .trailing))
        .onDisappear {
            coast?.cancel()
            coast = nil
            bridge?.detach(id: bridgeID)
            #if DEBUG
            DialBench.shared.drive = nil
            #endif
        }
        .onChange(of: active) { _, isActive in
            if !isActive { coast?.cancel(); coast = nil }
        }
        .onChange(of: tick) { _, newTick in
            if dragBase == nil, coast != nil, newTick != lastSent {
                coast?.cancel(); coast = nil
            }
        }
        .onAppear {
            if !bridgeKey.isEmpty {
                bridge?.attach(key: bridgeKey, id: bridgeID, onDrag: { dragChanged($0, startTick: $1) }, onEnd: { dragEnded(velocity: $0, onSettled: $1) })
            }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-PLBench") {
                DialBench.shared.drive = { tr in
                    if let tr { dragChanged(tr) } else { dragEnded(velocity: -1800) }
                }
            }
            #endif
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { g in
                onInteract?()
                dragChanged(g.translation.width)
            }
            .onEnded { g in dragEnded(velocity: g.velocity.width) }
    }

    private func dragChanged(_ tx: CGFloat, startTick: Int? = nil) {
        if dragBase == nil {
            coast?.cancel(); coast = nil
            let base = startTick ?? tick
            dragBase = CGFloat(base); offset = CGFloat(base); lastSent = base
            PLHaptics.prepareSelection()
        }
        set(dragBase! - tx / tickSpacing, final: false)
    }

    private func dragEnded(velocity vx: CGFloat, onSettled: (() -> Void)? = nil) {
                let v = -vx / tickSpacing        // ticks per second
                dragBase = nil
                guard abs(v) > 8 else { settle(); onSettled?(); return }
                coast = Task { @MainActor in
                    var vel = v, p = offset
                    var lastTime = CACurrentMediaTime()
                    while abs(vel) > 3, !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 8_333_333)
                        guard !Task.isCancelled else { break }
                        let now = CACurrentMediaTime()
                        let dt = CGFloat(min(max(now - lastTime, 1.0 / 240.0), 1.0 / 20.0))
                        lastTime = now
                        p += vel * dt
                        vel *= pow(0.94, dt * 120.0)
                        if p <= 0 || p >= CGFloat(spec.steps) { p = min(max(p, 0), CGFloat(spec.steps)); break }
                        set(p, final: false)
                    }
                    guard !Task.isCancelled else { return }
                    offset = p
                    coast = nil
                    settle()
                    if !Task.isCancelled { onSettled?() }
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
        offset = CGFloat(t)
        if t != lastSent {
            lastSent = t
            PLHaptics.selection()
            onChange(t)
        }
    }
}
