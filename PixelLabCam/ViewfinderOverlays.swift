import SwiftUI
import UIKit

enum Stops {
    static let iso: [Double] = [25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250,
                                1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800]
    /// seconds, fast → slow
    static let shutter: [Double] = [1.0/16000, 1.0/12800, 1.0/10000, 1.0/8000, 1.0/6400, 1.0/5000, 1.0/4000, 1.0/3200, 1.0/2500,
        1.0/2000, 1.0/1600, 1.0/1250, 1.0/1000, 1.0/800, 1.0/640, 1.0/500, 1.0/400, 1.0/320, 1.0/250, 1.0/200, 1.0/160,
        1.0/125, 1.0/100, 1.0/80, 1.0/60, 1.0/50, 1.0/40, 1.0/30, 1.0/25, 1.0/20, 1.0/15, 1.0/13, 1.0/10, 1.0/8, 1.0/6,
        1.0/5, 1.0/4, 0.3, 0.4, 0.5, 0.6, 0.8, 1.0]
    static func within(_ t: [Double], _ lo: Double, _ hi: Double) -> [Double] { t.filter { $0 >= lo * 0.97 && $0 <= hi * 1.03 } }
    static func nearest(_ t: [Double], _ v: Double) -> Int {
        guard !t.isEmpty else { return 0 }
        return t.indices.min { abs(log2(t[$0] / v)) < abs(log2(t[$1] / v)) }!
    }
}

extension Comparable {
    func clamped(to r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) }
}

/// One visual language for every round control: 44 pt hit area, 40 pt dark disc with a hairline
/// rim, SF Symbol at 17 pt semibold. `accent` switches to the yellow "active" state.
/// Focus box with exposure (right, vertical) and white balance (bottom, horizontal) sliders.
/// Both sliders share one design: a hairline track that brightens while dragging, a thumb, and a
/// value pill that appears only when the value differs from auto or is being changed.
enum ViewfinderDragAxis { case ev, wb }

struct FocusReticle: View {
    let ev: Float
    let evRange: ClosedRange<Float>
    let kelvin: Float
    let kelvinManual: Bool
    let wbLocked: Bool
    let active: ViewfinderDragAxis?

    private let box: CGFloat = 70
    private let trackLen: CGFloat = 92
    private let gap: CGFloat = 12

    private var evFrac: CGFloat { CGFloat((ev - evRange.lowerBound) / max(0.01, evRange.upperBound - evRange.lowerBound)).clamped(to: 0...1) }
    private var wbFrac: CGFloat { CGFloat((kelvin - 2500) / 7500).clamped(to: 0...1) }
    private var evOn: Bool { active == .ev || abs(ev) > 0.05 }
    private var wbOn: Bool { active == .wb || kelvinManual }

    var body: some View {
        ZStack {
            corners
            evSlider.offset(x: box / 2 + gap)
            wbSlider.offset(y: box / 2 + gap)
        }
        .frame(width: box + 2 * (gap + 70), height: box + 2 * (gap + 40))
        .animation(.snappy(duration: 0.2), value: active)
        .animation(.snappy(duration: 0.2), value: evOn)
        .animation(.snappy(duration: 0.2), value: wbOn)
    }

    /// Bracket corners instead of a full square: lighter over the subject, same yellow.
    private var corners: some View {
        Canvas { ctx, size in
            let r = CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 0.75), l: CGFloat = 14
            var p = Path()
            for (o, dx, dy) in [(CGPoint(x: r.minX, y: r.minY), 1.0, 1.0), (CGPoint(x: r.maxX, y: r.minY), -1.0, 1.0),
                                (CGPoint(x: r.minX, y: r.maxY), 1.0, -1.0), (CGPoint(x: r.maxX, y: r.maxY), -1.0, -1.0)] {
                p.move(to: CGPoint(x: o.x + dx * l, y: o.y)); p.addLine(to: o); p.addLine(to: CGPoint(x: o.x, y: o.y + dy * l))
            }
            ctx.stroke(p, with: .color(.yellow), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            // centre tick
            var c = Path(); c.move(to: CGPoint(x: r.midX - 3, y: r.midY)); c.addLine(to: CGPoint(x: r.midX + 3, y: r.midY))
            c.move(to: CGPoint(x: r.midX, y: r.midY - 3)); c.addLine(to: CGPoint(x: r.midX, y: r.midY + 3))
            ctx.stroke(c, with: .color(.yellow.opacity(0.6)), lineWidth: 1)
        }
        .frame(width: box, height: box)
        .shadow(color: .black.opacity(0.35), radius: 1.5)
    }

    private func track(vertical: Bool, frac: CGFloat, highlighted: Bool, gradient: [Color]?) -> some View {
        let len = highlighted ? trackLen : trackLen * 0.72
        return ZStack {
            Capsule()
                .fill(gradient.map { AnyShapeStyle(LinearGradient(colors: $0, startPoint: .leading, endPoint: .trailing)) } ?? AnyShapeStyle(Color.white))
                .opacity(highlighted ? 0.85 : 0.35)
                .frame(width: vertical ? 1.5 : len, height: vertical ? len : 1.5)
            // centre detent
            Capsule().fill(.white.opacity(0.7)).frame(width: vertical ? 5 : 1, height: vertical ? 1 : 5)
        }
        .shadow(color: .black.opacity(0.4), radius: 1)
        .frame(width: vertical ? 20 : len, height: vertical ? len : 20)
        .overlay {
            let off = (frac - 0.5) * len
            thumb(vertical: vertical, highlighted: highlighted)
                .offset(x: vertical ? 0 : off, y: vertical ? -off : 0)
        }
    }

    @ViewBuilder private func thumb(vertical: Bool, highlighted: Bool) -> some View {
        if vertical {
            Image(systemName: "sun.max.fill")
                .font(.system(size: highlighted ? 15 : 12, weight: .semibold))
                .foregroundStyle(.yellow)
                .shadow(color: .black.opacity(0.55), radius: 2)
        } else {
            Circle().fill(.yellow)
                .frame(width: highlighted ? 11 : 8, height: highlighted ? 11 : 8)
                .overlay(Circle().strokeBorder(.black.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.55), radius: 2)
        }
    }

    private func pill(_ t: String, icon: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let icon { Image(systemName: icon).font(.system(size: 8, weight: .bold)) }
            Text(t).font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
        }
        .foregroundStyle(.yellow)
        .padding(.horizontal, 6).frame(height: 18)
        .background(Capsule().fill(.black.opacity(0.55)))
        .fixedSize()
    }

    private var evSlider: some View {
        track(vertical: true, frac: evFrac, highlighted: active == .ev, gradient: nil)
            .overlay(alignment: .leading) {
                if evOn {
                    pill(String(format: "%+.1f", ev))
                        .offset(x: 18, y: -(evFrac - 0.5) * (active == .ev ? trackLen : trackLen * 0.72))
                        .transition(.opacity)
                }
            }
    }

    private var wbSlider: some View {
        track(vertical: false, frac: wbFrac, highlighted: active == .wb,
              gradient: [Color(red: 0.55, green: 0.78, blue: 1), .white, Color(red: 1, green: 0.72, blue: 0.4)])
            .overlay(alignment: .top) {
                if wbOn {
                    pill("\(Int((kelvin / 100).rounded()) * 100)K", icon: wbLocked ? "lock.fill" : nil)
                        .offset(x: (wbFrac - 0.5) * (active == .wb ? trackLen : trackLen * 0.72), y: 18)
                        .transition(.opacity)
                }
            }
    }
}

/// Subtle press feedback shared by the round controls.
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

struct RoundControl<Label: View>: View {
    var accent = false
    var size: CGFloat = 40
    var rotation: Double = 0
    @ViewBuilder var label: () -> Label
    var body: some View {
        label()
            .font(.system(size: size >= 40 ? 17 : 15, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(accent ? Color.yellow : .white)
            .rotationEffect(.degrees(rotation))
            .frame(width: 44, height: 44)
            .glassEffect(
                accent ? .regular.tint(.yellow.opacity(0.28)).interactive() : .regular.interactive(),
                in: .circle
            )
            .contentShape(Circle())
    }
}

/// Pure white shutter core surrounded by a translucent Liquid Glass halo ring, in 4 selectable styles.
struct ShutterButtonFace: View {
    let style: ShutterStyle
    var busy = false
    var countdown: Int? = nil
    var scale: CGFloat = 1

    var body: some View {
        ZStack {
            // Style-specific outer rim detailing
            switch style {
            case .classicGlass:
                Circle()
                    .strokeBorder(.white.opacity(0.35), lineWidth: 1)
                    .frame(width: 74, height: 74)
            case .leicaAmber:
                Circle()
                    .strokeBorder(Color.yellow.opacity(0.6), lineWidth: 1.4)
                    .frame(width: 74, height: 74)
            case .minimalDial:
                Canvas { ctx, size in
                    let c = CGPoint(x: size.width / 2, y: size.height / 2)
                    let rOuter: CGFloat = 35.5, rInner: CGFloat = 31.5
                    for i in 0..<12 {
                        let a = Double(i) * .pi / 6
                        var p = Path()
                        p.move(to: CGPoint(x: c.x + CGFloat(cos(a)) * rInner, y: c.y + CGFloat(sin(a)) * rInner))
                        p.addLine(to: CGPoint(x: c.x + CGFloat(cos(a)) * rOuter, y: c.y + CGFloat(sin(a)) * rOuter))
                        ctx.stroke(p, with: .color(.white.opacity(i % 3 == 0 ? 0.8 : 0.35)), lineWidth: i % 3 == 0 ? 1.4 : 0.9)
                    }
                }
                .frame(width: 74, height: 74)
            case .cinemaRed:
                Circle()
                    .strokeBorder(.white.opacity(0.3), lineWidth: 1)
                    .frame(width: 74, height: 74)
            }

            // Crisp pure-white inner shutter disc
            Circle()
                .fill(.white)
                .frame(width: style == .minimalDial ? 54 : 56, height: style == .minimalDial ? 54 : 56)

            // Optional center accent
            if countdown != nil {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.red)
                    .frame(width: 22, height: 22)
            } else if busy {
                ProgressView().tint(.black)
            } else {
                switch style {
                case .classicGlass, .minimalDial:
                    EmptyView()
                case .leicaAmber:
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 10, height: 10)
                case .cinemaRed:
                    Circle()
                        .fill(Color(red: 0.92, green: 0.24, blue: 0.20))
                        .frame(width: 22, height: 22)
                }
            }
        }
        .frame(width: 74, height: 74)
        .glassEffect(outerGlass, in: .circle)
        .scaleEffect(scale)
        .contentShape(Circle())
    }

    private var outerGlass: Glass {
        switch style {
        case .leicaAmber: .regular.tint(.yellow.opacity(0.16)).interactive()
        case .cinemaRed: .regular.tint(.red.opacity(0.12)).interactive()
        case .classicGlass, .minimalDial: .regular.interactive()
        }
    }
}

struct LiveClockColumn: View {
    var size: CGFloat = 10
    var spacing: CGFloat = 2

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yy.MM.dd"
        return f
    }()
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            VStack(alignment: .trailing, spacing: spacing) {
                Text(Self.dateFmt.string(from: context.date))
                    .foregroundStyle(.white.opacity(0.55))
                Text(Self.timeFmt.string(from: context.date))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .font(.system(size: size, weight: .medium, design: .monospaced))
            .monospacedDigit()
        }
    }
}

struct CompositionGridOverlay: View {
    let mode: GridMode

    var body: some View {
        Canvas { ctx, size in
            var path = Path()
            switch mode {
            case .thirds, .golden:
                let fracs: [CGFloat] = mode == .golden ? [0.382, 0.618] : [1.0 / 3.0, 2.0 / 3.0]
                for f in fracs {
                    let x = size.width * f
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    let y = size.height * f
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
            case .diagonal:
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                path.move(to: CGPoint(x: size.width, y: 0))
                path.addLine(to: CGPoint(x: 0, y: size.height))
            case .crosshair:
                let mx = size.width / 2, my = size.height / 2
                path.move(to: CGPoint(x: mx, y: 0))
                path.addLine(to: CGPoint(x: mx, y: size.height))
                path.move(to: CGPoint(x: 0, y: my))
                path.addLine(to: CGPoint(x: size.width, y: my))
            }
            ctx.stroke(path, with: .color(.black.opacity(0.25)), lineWidth: 1.4)
            ctx.stroke(path, with: .color(.white.opacity(0.42)), lineWidth: 0.65)
        }
    }
}

enum WBFocusDial { case preset, temp, tint }

/// Borderless, directly-adjacent 4-patch neutral Gray Reference Ring overlay for judging WB color cast.
struct GrayReferenceRingOverlay: View {
    private let grays: [Double] = [0.18, 0.42, 0.68, 0.90]

    var body: some View {
        Canvas { ctx, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let r: CGFloat = 68
            let strokeW: CGFloat = 24
            for i in 0..<4 {
                let start = Angle.degrees(Double(i) * 90 - 90)
                let end = Angle.degrees(Double(i + 1) * 90 - 90)
                var arc = Path()
                arc.addArc(center: center, radius: r, startAngle: start, endAngle: end, clockwise: false)
                ctx.stroke(arc, with: .color(Color(white: grays[i])), style: StrokeStyle(lineWidth: strokeW, lineCap: .butt))
            }
        }
        .frame(width: 170, height: 170)
    }
}

struct LevelMeterOverlay: View {
    let angle: Double
    var isFlat: Bool = false
    var ballX: Double = 0
    var ballY: Double = 0
    var heading: Double = 0
    var hasCompass: Bool = false
    var threshold: Double = 1.2
    var ballSensitivity: Double = 1.8

    private var barAligned: Bool { abs(angle) < threshold }
    private var flatTiltDeg: Double { asin(min(1, hypot(ballX, ballY))) * 180 / .pi }
    private var ballAligned: Bool { flatTiltDeg < max(1.0, threshold * (2.2 / max(0.8, ballSensitivity))) }

    var body: some View {
        if isFlat {
            // Overhead / Upward 2D Eccentric Ball Spirit Level + Outer Magnetic North (N) embedded in the ring gap
            let outerR: CGFloat = 48
            let maxOffset: CGFloat = outerR - 11
            // Limit radial travel, preserving direction even at maximum sensitivity.
            let gain = 1.4 * ballSensitivity
            let scale = gain / max(1, hypot(ballX, ballY) * gain)
            let dx = CGFloat(ballX * scale) * maxOffset
            let dy = CGFloat(-ballY * scale) * maxOffset
            ZStack {
                // Outer ring with clean gap on both sides of 'N' when compass is active, rotating together at -heading
                ZStack {
                    Canvas { ctx, size in
                        let c = CGPoint(x: size.width / 2, y: size.height / 2)
                        var arc = Path()
                        if hasCompass {
                            // Leave a 28-degree gap centered at top (-90°), so 'N' sits cleanly inside the line
                            arc.addArc(center: c, radius: outerR, startAngle: .degrees(-90 + 14), endAngle: .degrees(270 - 14), clockwise: false)
                        } else {
                            arc.addArc(center: c, radius: outerR, startAngle: .degrees(0), endAngle: .degrees(360), clockwise: false)
                        }
                        ctx.stroke(arc, with: .color(ballAligned ? Color.yellow.opacity(0.85) : Color.white.opacity(0.55)),
                                   style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    }
                    .frame(width: outerR * 2 + 24, height: outerR * 2 + 24)

                    if hasCompass {
                        Text("N")
                            .font(.system(size: 11, weight: .black, design: .rounded))
                            .foregroundStyle(Color(red: 1.0, green: 0.28, blue: 0.24))
                            .shadow(color: .black.opacity(0.85), radius: 2)
                            .offset(y: -outerR)
                    }
                }
                .rotationEffect(.degrees(-heading))

                // Inner target ring + center crosshair
                Circle()
                    .strokeBorder(ballAligned ? Color.yellow : Color.white.opacity(0.55), lineWidth: 1.2)
                    .frame(width: 22, height: 22)
                Path { p in
                    p.move(to: CGPoint(x: outerR - 5, y: outerR)); p.addLine(to: CGPoint(x: outerR + 5, y: outerR))
                    p.move(to: CGPoint(x: outerR, y: outerR - 5)); p.addLine(to: CGPoint(x: outerR, y: outerR + 5))
                }
                .stroke(ballAligned ? Color.yellow : Color.white.opacity(0.45), lineWidth: 0.9)
                .frame(width: outerR * 2, height: outerR * 2)

                // Moving Eccentric Ball
                Circle()
                    .fill(ballAligned ? Color.yellow : Color.white.opacity(0.92))
                    .frame(width: 14, height: 14)
                    .shadow(color: (ballAligned ? Color.yellow : Color.black).opacity(0.65), radius: 3)
                    .offset(x: dx, y: dy)
                    .animation(.interactiveSpring(response: 0.14, dampingFraction: 0.85), value: dx)
                    .animation(.interactiveSpring(response: 0.14, dampingFraction: 0.85), value: dy)
            }
            .shadow(color: .black.opacity(0.55), radius: 3)
        } else {
            ZStack {
                // Fixed horizontal reference ticks on left & right
                HStack(spacing: 78) {
                    Capsule().fill(barAligned ? Color.yellow : Color.white.opacity(0.55)).frame(width: 14, height: 1.5)
                    Capsule().fill(barAligned ? Color.yellow : Color.white.opacity(0.55)).frame(width: 14, height: 1.5)
                }
                // Live rotating center bar
                Capsule()
                    .fill(barAligned ? Color.yellow : Color.white.opacity(0.9))
                    .frame(width: barAligned ? 78 : 66, height: barAligned ? 2 : 1.5)
                    .rotationEffect(.degrees(-angle))
                    .animation(.interactiveSpring(response: 0.16, dampingFraction: 0.88), value: angle)
            }
            .shadow(color: .black.opacity(0.55), radius: 2)
        }
    }
}


/// Isolated @Observable wrapper for LevelMeterOverlay: only this tiny view re-renders at 30Hz
/// when the phone tilts; `CameraScreen.body` never rebuilds on motion updates.
struct LiveLevelOverlayView: View {
    let motion: MotionState
    let threshold: Double
    let ballSensitivity: Double
    let haptics: Bool
    @State private var wasAligned = false

    var body: some View {
        LevelMeterOverlay(
            angle: motion.levelAngle,
            isFlat: motion.levelFlat,
            ballX: motion.levelBallX,
            ballY: motion.levelBallY,
            heading: motion.compassHeading,
            hasCompass: motion.hasCompass,
            threshold: threshold,
            ballSensitivity: ballSensitivity
        )
        .rotationEffect(.degrees(motion.levelFlat ? 0 : motion.uiRotation))
        .onChange(of: motion.levelAngle) { _, angle in
            guard !motion.levelFlat else { return }
            let aligned = abs(angle) < threshold
            if aligned && !wasAligned && haptics { PLHaptics.selection() }
            wasAligned = aligned
        }
        .onChange(of: motion.levelFlat) { _, _ in
            wasAligned = false
        }
        .onChange(of: motion.levelBallX) { _, _ in
            checkFlatAlignment()
        }
        .onChange(of: motion.levelBallY) { _, _ in
            checkFlatAlignment()
        }
    }

    private func checkFlatAlignment() {
        guard motion.levelFlat else { return }
        let tiltDeg = asin(min(1, hypot(motion.levelBallX, motion.levelBallY))) * 180 / .pi
        let aligned = tiltDeg < max(1.0, threshold * (2.2 / max(0.8, ballSensitivity)))
        if aligned && !wasAligned && haptics { PLHaptics.selection() }
        wasAligned = aligned
    }
}

/// Isolated @Observable wrapper for live histogram / waveform scope: updates at 15–30Hz
/// without triggering any `CameraScreen.body` re-evaluation.
struct LiveScopeView: View {
    let scope: ScopeState
    @Binding var showWaveform: Bool
    let height: CGFloat
    let labelSize: CGFloat

    var body: some View {
        if !scope.bins.isEmpty {
            ZStack(alignment: .topTrailing) {
                if showWaveform, let waveImg = scope.wave {
                    ZStack {
                        Canvas { context, size in
                            for frac in [0.25, 0.5, 0.75] {
                                let y = size.height * (1 - frac)
                                var path = Path()
                                path.move(to: CGPoint(x: 0, y: y))
                                path.addLine(to: CGPoint(x: size.width, y: y))
                                context.stroke(path, with: .color(.white.opacity(0.10)), lineWidth: 0.5)
                            }
                        }
                        Image(uiImage: waveImg)
                            .resizable()
                            .interpolation(.medium)
                    }
                    .accessibilityLabel("取景亮度波形图")
                } else {
                    Canvas { context, size in
                        let width = size.width / CGFloat(scope.bins.count)
                        for (i, bin) in scope.bins.enumerated() {
                            let h = size.height * CGFloat(bin)
                            let rect = CGRect(x: CGFloat(i) * width, y: size.height - h, width: max(1, width - 0.5), height: h)
                            context.fill(Path(rect), with: .color(i > 61 && scope.clip > 0.002 ? .orange : .white.opacity(0.76)))
                        }
                    }
                    .accessibilityLabel("取景亮度直方图")
                }
                Text(showWaveform ? "WAVE" : "HIST")
                    .font(.system(size: labelSize, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .frame(height: height)
            .contentShape(Rectangle())
            .onTapGesture {
                PLHaptics.impact(.light)
                showWaveform.toggle()
            }
        } else {
            Color.clear.frame(height: height)
        }
    }
}
