import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct PixelLabControl: ControlWidget {
    static let kind = "com.shaw.pixellab.control.open"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenPixelLabIntent()) {
                Label("PixelLab", systemImage: "camera.aperture")
            }
        }
        .displayName("PixelLab 相机")
        .description("从锁屏底部快捷按钮或控制中心快速打开 PixelLab")
    }
}

private struct PixelLabEntry: TimelineEntry {
    let date: Date
}

private struct PixelLabProvider: TimelineProvider {
    func placeholder(in context: Context) -> PixelLabEntry { .init(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (PixelLabEntry) -> Void) {
        completion(.init(date: .now))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<PixelLabEntry>) -> Void) {
        completion(.init(entries: [.init(date: .now)], policy: .never))
    }
}

struct PixelLabLockWidget: Widget {
    static let kind = "com.shaw.pixellab.widget.lock"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: PixelLabProvider()) { _ in
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "camera.aperture")
                    .font(.system(size: 24, weight: .medium))
            }
            .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("PixelLab 相机")
        .description("在锁屏时钟下方快速打开 PixelLab")
        .supportedFamilies([.accessoryCircular])
    }
}

struct DevelopLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DevelopActivityAttributes.self) { context in
            let s = context.state
            let accent: Color = s.isDone ? .green : .yellow
            let progress = Double(s.completed) / Double(max(1, s.total))
            HStack(spacing: 12) {
                Image(systemName: s.isDone ? "checkmark.circle.fill" : "camera.aperture")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(accent)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(s.isDone ? "RAW 冲洗完成" : "正在冲洗 RAW")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Spacer()
                        Text(s.isDone ? "共 \(s.total) 张" : "剩余 \(s.pending) 张")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(accent)
                            .contentTransition(.numericText())
                    }
                    ProgressView(value: s.isDone ? 1.0 : max(0.08, progress))
                        .tint(accent)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .activityBackgroundTint(.black.opacity(0.88))
            .activitySystemActionForegroundColor(accent)
        } dynamicIsland: { context in
            let s = context.state
            let accent: Color = s.isDone ? .green : .yellow
            let progress = Double(s.completed) / Double(max(1, s.total))
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: s.isDone ? "checkmark.circle.fill" : "camera.aperture")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(accent)
                        .contentTransition(.symbolEffect(.replace))
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(s.isDone ? "完成" : "\(s.completed)/\(s.total)")
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(accent)
                        .contentTransition(.numericText())
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(s.status)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 4) {
                        ProgressView(value: s.isDone ? 1.0 : max(0.08, progress))
                            .tint(accent)
                        HStack {
                            Text("PixelLab")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.55))
                            Spacer()
                            Text(s.isDone ? "已存入图库与相册" : "后台处理中 · 剩余 \(s.pending) 张")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                }
            } compactLeading: {
                Image(systemName: s.isDone ? "checkmark.circle.fill" : "camera.aperture")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accent)
                    .contentTransition(.symbolEffect(.replace))
            } compactTrailing: {
                if s.isDone {
                    Text("完成")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.green)
                        .transition(.scale.combined(with: .opacity))
                } else {
                    Text("\(s.pending)张")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.yellow)
                        .contentTransition(.numericText())
                }
            } minimal: {
                Image(systemName: s.isDone ? "checkmark.circle.fill" : "camera.aperture")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
                    .contentTransition(.symbolEffect(.replace))
            }
            .keylineTint(accent)
        }
    }
}

@main
struct PixelLabWidgetBundle: WidgetBundle {
    var body: some Widget {
        PixelLabControl()
        PixelLabLockWidget()
        DevelopLiveActivityWidget()
    }
}
