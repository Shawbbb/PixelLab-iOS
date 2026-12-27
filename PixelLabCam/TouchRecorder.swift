import SwiftUI
import UIKit

#if !APP_EXTENSION
import ReplayKit
import AVFoundation

/// Passive touch logger + in-app ReplayKit screen recorder for UX gesture diagnostics.
/// Writes `Documents/manual_session.mp4` and `Documents/touch_trace.jsonl` so they can
/// be pulled directly over Wi-Fi via `devicectl` without interfering with any gesture.
@MainActor @Observable
final class TouchRecorder {
    static let shared = TouchRecorder()

    private(set) var isRecording = false
    private(set) var elapsedSeconds = 0
    private(set) var status = ""

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var sessionStarted = false
    private let writerQueue = DispatchQueue(label: "com.pixellab.touchrec.writer")
    private var traceHandle: FileHandle?
    private var startTime: CFTimeInterval = 0
    private var timer: Timer?

    private weak var observedWindow: UIWindow?
    private var probe: PassiveTouchProbe?
    private var trailView: TouchTrailView?

    static var videoURL: URL { Developer.docs.appendingPathComponent("manual_session.mp4") }
    static var traceURL: URL { Developer.docs.appendingPathComponent("touch_trace.jsonl") }

    func toggle() {
        if isRecording { stop() } else { start() }
    }

    func start() {
        guard !isRecording else { return }
        status = "正在启动录屏…"
        try? FileManager.default.removeItem(at: Self.videoURL)
        try? FileManager.default.removeItem(at: Self.traceURL)
        FileManager.default.createFile(atPath: Self.traceURL.path, contents: nil)
        traceHandle = try? FileHandle(forWritingTo: Self.traceURL)

        let screen = UIScreen.main.bounds.size
        let scale = UIScreen.main.scale
        let outW = Int((screen.width * scale / 2).rounded()) & ~1
        let outH = Int((screen.height * scale / 2).rounded()) & ~1

        do {
            let w = try AVAssetWriter(outputURL: Self.videoURL, fileType: .mp4)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: max(360, outW),
                AVVideoHeightKey: max(640, outH),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 3_000_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ],
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            if w.canAdd(input) { w.add(input) }
            writer = w
            videoInput = input
            sessionStarted = false
        } catch {
            status = "录制初始化失败"
            return
        }

        startTime = CACurrentMediaTime()
        elapsedSeconds = 0
        installTouchProbe()

        let recorder = RPScreenRecorder.shared()
        recorder.isMicrophoneEnabled = false
        recorder.startCapture { [weak self] sample, type, error in
            guard let self, error == nil, type == .video else { return }
            self.writerQueue.async {
                guard let w = self.writer, let input = self.videoInput else { return }
                if w.status == .unknown {
                    w.startWriting()
                    w.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
                    self.sessionStarted = true
                }
                if w.status == .writing, input.isReadyForMoreMediaData {
                    input.append(sample)
                }
            }
        } completionHandler: { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.status = "录屏未授权: \(error.localizedDescription)"
                    self.removeTouchProbe()
                    try? self.traceHandle?.close()
                    self.traceHandle = nil
                    self.writer = nil
                    self.videoInput = nil
                    return
                }
                self.isRecording = true
                self.status = "录制中"
                self.timer?.invalidate()
                self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.elapsedSeconds += 1 }
                }
            }
        }
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        timer?.invalidate()
        timer = nil
        status = "保存中…"
        removeTouchProbe()
        try? traceHandle?.close()
        traceHandle = nil

        RPScreenRecorder.shared().stopCapture { [weak self] _ in
            guard let self else { return }
            self.writerQueue.async {
                guard let w = self.writer, let input = self.videoInput else {
                    Task { @MainActor in self.status = "已保存" }
                    return
                }
                if self.sessionStarted && w.status == .writing {
                    input.markAsFinished()
                    w.finishWriting {
                        Task { @MainActor in
                            self.writer = nil
                            self.videoInput = nil
                            self.status = "已保存录屏与触控轨迹"
                        }
                    }
                } else {
                    w.cancelWriting()
                    Task { @MainActor in
                        self.writer = nil
                        self.videoInput = nil
                        self.status = "已保存触控轨迹"
                    }
                }
            }
        }
    }

    private func installTouchProbe() {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { return }
        observedWindow = window

        let trail = TouchTrailView(frame: window.bounds)
        trail.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        trail.isUserInteractionEnabled = false
        window.addSubview(trail)
        trailView = trail

        let p = PassiveTouchProbe { [weak self] phase, point, startPt, viewName in
            self?.recordTouch(phase: phase, point: point, start: startPt, viewName: viewName)
        }
        window.addGestureRecognizer(p)
        probe = p
    }

    private func removeTouchProbe() {
        if let p = probe, let w = observedWindow { w.removeGestureRecognizer(p) }
        probe = nil
        trailView?.removeFromSuperview()
        trailView = nil
        observedWindow = nil
    }

    private func recordTouch(phase: String, point: CGPoint, start: CGPoint, viewName: String) {
        let t = CACurrentMediaTime() - startTime
        let dx = point.x - start.x
        let dy = point.y - start.y
        let angle = (dx == 0 && dy == 0) ? 0 : atan2(dy, dx) * 180 / .pi
        trailView?.update(phase: phase, point: point)

        let screen = observedWindow?.bounds.size ?? .zero
        let line = String(
            format: "{\"t\":%.3f,\"phase\":\"%@\",\"x\":%.1f,\"y\":%.1f,\"dx\":%.1f,\"dy\":%.1f,\"angle\":%.1f,\"w\":%.0f,\"h\":%.0f,\"view\":\"%@\"}\n",
            t, phase, point.x, point.y, dx, dy, angle, screen.width, screen.height, viewName
        )
        if let data = line.data(using: .utf8) {
            traceHandle?.write(data)
        }
    }
}

/// Completely passive gesture recognizer that never transitions out of `.possible`
/// and never cancels or delays any touch event.
private final class PassiveTouchProbe: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let handler: (String, CGPoint, CGPoint, String) -> Void
    private var startPoint: CGPoint = .zero

    init(handler: @escaping (String, CGPoint, CGPoint, String) -> Void) {
        self.handler = handler
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
        delegate = self
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touches.first, let win = view else { return }
        let pt = t.location(in: win)
        startPoint = pt
        let hit = win.hitTest(pt, with: nil).map { String(describing: type(of: $0)) } ?? "nil"
        handler("began", pt, pt, hit)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touches.first, let win = view else { return }
        let pt = t.location(in: win)
        handler("moved", pt, startPoint, "")
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touches.first, let win = view else { return }
        let pt = t.location(in: win)
        handler("ended", pt, startPoint, "")
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touches.first, let win = view else { return }
        let pt = t.location(in: win)
        handler("cancelled", pt, startPoint, "")
    }
}

/// Draws a subtle yellow finger dot and swipe trail over the recorded screen.
private final class TouchTrailView: UIView {
    private var points: [CGPoint] = []
    private var active = false
    private let shape = CAShapeLayer()
    private let dot = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        shape.strokeColor = UIColor.systemYellow.withAlphaComponent(0.75).cgColor
        shape.fillColor = UIColor.clear.cgColor
        shape.lineWidth = 3.5
        shape.lineCap = .round
        shape.lineJoin = .round
        layer.addSublayer(shape)

        dot.fillColor = UIColor.systemYellow.withAlphaComponent(0.65).cgColor
        dot.strokeColor = UIColor.white.withAlphaComponent(0.9).cgColor
        dot.lineWidth = 2
        layer.addSublayer(dot)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(phase: String, point: CGPoint) {
        switch phase {
        case "began":
            active = true
            points = [point]
            redraw(current: point)
        case "moved":
            guard active else { return }
            points.append(point)
            if points.count > 40 { points.removeFirst() }
            redraw(current: point)
        default:
            active = false
            dot.path = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.active else { return }
                self.points.removeAll()
                self.shape.path = nil
            }
        }
    }

    private func redraw(current: CGPoint) {
        let path = UIBezierPath()
        if let first = points.first {
            path.move(to: first)
            for p in points.dropFirst() { path.addLine(to: p) }
        }
        shape.path = path.cgPath
        dot.path = UIBezierPath(ovalIn: CGRect(x: current.x - 16, y: current.y - 16, width: 32, height: 32)).cgPath
    }
}

/// Compact floating recording pill shown in PhotoLibrary so the user can record a manual trace.
struct TouchRecordPill: View {
    @State private var rec = TouchRecorder.shared

    var body: some View {
        Button {
            PLHaptics.selection()
            rec.toggle()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(rec.isRecording ? Color.red : Color.yellow)
                    .frame(width: 8, height: 8)
                Text(rec.isRecording ? String(format: "停止 %02d:%02d", rec.elapsedSeconds / 60, rec.elapsedSeconds % 60) : "录屏+坐标")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(.black.opacity(0.68), in: Capsule())
            .overlay(Capsule().stroke(rec.isRecording ? Color.red.opacity(0.8) : Color.white.opacity(0.22), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}
#endif
