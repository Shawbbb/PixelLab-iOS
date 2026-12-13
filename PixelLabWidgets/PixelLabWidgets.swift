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

@main
struct PixelLabWidgetBundle: WidgetBundle {
    var body: some Widget {
        PixelLabControl()
        PixelLabLockWidget()
    }
}
