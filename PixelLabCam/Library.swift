import SwiftUI
import CoreImage
import ImageIO

extension Look {
    static var choices: [Look] { [.natural] + GRLooks.shared.entries.map { .gr($0.id) } }
}

struct LookPicker: View {
    let preview: LivePreview
    @Binding var selection: Look
    @State private var samples = [Look: UIImage]()
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 14)], spacing: 16) {
                    ForEach(Look.choices) { look in
                        let selected = selection == look
                        Button {
                            selection = look
                            dismiss()
                        } label: {
                            VStack(spacing: 6) {
                                Color.white.opacity(0.06).aspectRatio(1, contentMode: .fit)
                                    .overlay {
                                        if let image = samples[look] {
                                            Image(uiImage: image).resizable().scaledToFill()
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12)
                                            .stroke(selected ? .yellow : .white.opacity(0.12), lineWidth: selected ? 2 : 0.75)
                                    )
                                Text(look.label)
                                    .font(.caption.weight(selected ? .bold : .medium))
                                    .foregroundStyle(selected ? .yellow : .white.opacity(0.85))
                            }
                        }.accessibilityIdentifier("look-" + look.id)
                    }
                }.padding()
            }
            .background(Color.black)
            .navigationTitle("影像风格").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.yellow)
        .task {
            let looks = Look.choices
            while !Task.isCancelled {
                let batch = await Task.detached(priority: .userInitiated) { [preview] in preview.thumbnails(looks) }.value
                if !batch.isEmpty { samples = batch }
                try? await Task.sleep(for: .milliseconds(66))
            }
        }
    }
}

struct Recipe: Codable {
    var settings: DevelopSettings
    var pro: Bool
    var front: Bool
    var zoom: CGFloat
    var crop: CGFloat?
    var mirrored: Bool
    var exposures: [Double]

    init(_ job: CaptureJob) {
        settings = job.develop
        pro = job.pipeline == .proRAW
        front = job.lens.isFront
        zoom = job.lens.cropZoom
        crop = job.crop
        mirrored = job.mirrored
        exposures = job.rawFrames.map(\.exposure)
    }
    func store(nextTo url: URL) throws {
        try JSONEncoder().encode(self).write(to: url.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
    }
}

struct Shot: Identifiable, Hashable {
    let id: URL
    var stem: URL { id.deletingPathExtension() }
    var raw: URL { stem.appendingPathExtension("dng") }
    var hasRaw: Bool { FileManager.default.fileExists(atPath: raw.path) }
    var recipe: Recipe? {
        guard let data = try? Data(contentsOf: stem.appendingPathExtension("json")) else { return nil }
        return try? JSONDecoder().decode(Recipe.self, from: data)
    }
    static func list() -> [Shot] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: Developer.docs, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "heic" && $0.lastPathComponent.hasPrefix("PL_") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.map { Shot(id: $0) }
    }

    func image(_ size: Int) -> UIImage? {
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: size,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let src = CGImageSourceCreateWithURL(id as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    func job(_ d: DevelopSettings) throws -> CaptureJob {
        let r = recipe
        let front = r?.front ?? id.lastPathComponent.contains("_front")
        let lens: Lens = front ? .front : (r?.zoom == 2 ? .back2x : .back1x)
        let job = CaptureJob(pipeline: (r?.pro ?? front) ? .proRAW : .raw, lens: lens,
                             develop: d, mirrored: r?.mirrored ?? false, crop: r?.crop)
        let data = try Data(contentsOf: raw, options: .mappedIfSafe)
        if let src = CGImageSourceCreateWithData(data as CFData, nil) {
            job.metadata = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] ?? [:]
        }
        job.rawFrames = [(data, r?.exposures.first ?? 0)]
        if let r {
            for i in r.exposures.indices.dropFirst() {
                let url = stem.deletingLastPathComponent().appendingPathComponent(stem.lastPathComponent + "_b\(i).dng")
                job.rawFrames.append((try Data(contentsOf: url, options: .mappedIfSafe), r.exposures[i]))
            }
        }
        return job
    }
}

struct PhotoLibrary: View {
    @Environment(\.dismiss) var dismiss
    @State private var shots = [Shot]()
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) {
                    ForEach(shots) { shot in
                        NavigationLink(value: shot) { Tile(shot: shot) }
                            .accessibilityIdentifier("shot-" + shot.id.lastPathComponent)
                    }
                }
            }
            .background(Color.black)
            .overlay {
                if shots.isEmpty { ContentUnavailableView("暂无照片", systemImage: "photo", description: Text("拍摄后可在这里查看，保留 DNG 可再次冲洗。")) }
            }
            .navigationTitle("照片与冲洗").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.fontWeight(.semibold)
                }
            }
            .navigationDestination(for: Shot.self) { shot in Review(shot: shot) }
            .onAppear { shots = Shot.list() }
        }
        .preferredColorScheme(.dark)
        .tint(.yellow)
    }

    struct Tile: View {
        let shot: Shot
        @State var image: UIImage?
        var body: some View {
            Color.white.opacity(0.08).aspectRatio(1, contentMode: .fit)
                .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
                .clipped()
                .overlay(alignment: .bottomLeading) {
                    if shot.hasRaw {
                        Text("RAW")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.yellow)
                            .padding(4)
                    }
                }
                .task(id: shot.id) { image = await Task.detached { [shot] in shot.image(320) }.value }
        }
    }
}

private actor Renderer {
    static let shared = Renderer()
    func render(_ shot: Shot, _ d: DevelopSettings) throws -> UIImage? {
        try Task.checkCancellation()
        let job = try shot.job(d)
        var notes = [String]()
        guard let (img, _) = Developer.developRAW(job, notes: &notes) else { return nil }
        let scale = min(1, 1600 / max(img.extent.width, img.extent.height))
        let small = img.transformed(by: .init(scaleX: scale, y: scale))
        try Task.checkCancellation()
        guard let cg = Developer.ctx.createCGImage(small, from: small.extent, format: .RGBA8, colorSpace: Developer.p3) else { return nil }
        return UIImage(cgImage: cg)
    }
}

private enum EditTab: String, CaseIterable, Identifiable {
    case tone = "影调"
    case detail = "细节"
    case export = "输出"
    var id: String { rawValue }
}

private struct Review: View {
    let shot: Shot
    @State private var d = DevelopSettings()
    @State private var tab: EditTab = .tone
    @State private var original: UIImage?
    @State private var rendered: UIImage?
    @State private var edit = false
    @State private var before = false
    @State private var saving = false
    @State private var loading = false
    @State private var message = ""
    @State private var zoom: CGFloat = 1
    @State private var offset = CGSize.zero
    @GestureState private var drag = CGSize.zero
    @GestureState private var pinch: CGFloat = 1

    private var isFront: Bool {
        shot.recipe?.front ?? shot.id.lastPathComponent.contains("_front")
    }

    var body: some View {
        VStack(spacing: 10) {
            if let image = (edit && !before ? rendered : nil) ?? original {
                Image(uiImage: image).resizable().scaledToFit()
                    .scaleEffect(max(1, min(6, zoom * pinch)))
                    .offset(x: offset.width + drag.width, y: offset.height + drag.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped().contentShape(Rectangle())
                    .gesture(MagnifyGesture().updating($pinch) { v, state, _ in state = v.magnification }
                        .onEnded { v in zoom = max(1, min(6, zoom * v.magnification)); if zoom == 1 { offset = .zero } })
                    .simultaneousGesture(DragGesture().updating($drag) { v, state, _ in if zoom > 1 { state = v.translation } }
                        .onEnded { v in if zoom > 1 { offset.width += v.translation.width; offset.height += v.translation.height } })
                    .onTapGesture(count: 2) { zoom = zoom == 1 ? 2 : 1; offset = .zero }
                    .overlay { if loading { ProgressView().tint(.yellow) } }
            } else { Spacer() }
            if !message.isEmpty {
                Text(message)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(.white.opacity(0.08), in: Capsule())
            }
            if edit {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Button(before ? "查看调整" : "查看原片") { before.toggle() }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(before ? .black : .white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(before ? Color.yellow : Color.white.opacity(0.12), in: Capsule())

                        Button("重置") { d = shot.recipe?.settings ?? DevelopSettings(); before = false }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))

                        Spacer()

                        Button("保存副本") { save() }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14).padding(.vertical, 6)
                            .background(Color.yellow, in: Capsule())
                            .opacity(loading || rendered == nil ? 0.45 : 1)
                            .disabled(loading || rendered == nil)
                            .accessibilityIdentifier("saveCopy")
                    }

                    Picker("分组", selection: $tab) {
                        ForEach(EditTab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)

                    ScrollView {
                        VStack(spacing: 12) {
                            if shot.recipe == nil {
                                Text("旧版 DNG 没有配方，按全幅默认参数冲洗。")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            switch tab {
                            case .tone:
                                HStack {
                                    Text("影像风格").font(.subheadline)
                                    Spacer()
                                    Picker("风格", selection: $d.look) {
                                        ForEach(Look.choices) { Text($0.label).tag($0) }
                                    }
                                    .labelsHidden()
                                }
                                PLSliderRow(title: "曝光", value: $d.exposure, range: -3...3, step: 0.05, format: { String(format: "%+.2f", $0) })
                                PLSliderRow(title: "对比度", value: $d.contrast, range: -1...1, step: 0.05, format: { String(format: "%+.0f", $0 * 100) })
                                PLSliderRow(title: "饱和度", value: $d.saturation, range: 0...2, step: 0.05, format: { "\(Int(($0 * 100).rounded()))" })
                                HighlightControls(settings: $d, front: isFront, includeDefringe: false)
                            case .detail:
                                Toggle("自适应降噪与高光保护", isOn: $d.adaptive).font(.subheadline)
                                PLSliderRow(title: "明度降噪", value: $d.luminanceNR, range: 0...1, step: 0.05, format: { "\(Int(($0 * 100).rounded()))" })
                                PLSliderRow(title: "色彩降噪", value: $d.colorNR, range: 0...1, step: 0.05, format: { "\(Int(($0 * 100).rounded()))" })
                                PLSliderRow(title: "锐化", value: $d.sharpness, range: 0...1, step: 0.05, format: { "\(Int(($0 * 100).rounded()))" })
                                Toggle("自动去色边", isOn: Binding(get: { d.defringe ?? false }, set: { d.defringe = $0 })).font(.subheadline)
                                PLSliderRow(title: "颗粒", value: $d.grain, range: 0...1, step: 0.05, format: { "\(Int(($0 * 100).rounded()))" })
                            case .export:
                                HStack {
                                    Text("HEIF 质量").font(.subheadline)
                                    Spacer()
                                    Picker("HEIF 质量", selection: Binding(get: { d.outputQuality }, set: { d.heifQuality = $0 })) {
                                        ForEach(HEIFQuality.allCases, id: \.self) { Text($0.label).tag($0) }
                                    }
                                    .labelsHidden()
                                    .accessibilityIdentifier("heifQuality")
                                }
                                Toggle("输出 HDR · 预览为 SDR", isOn: $d.hdr).font(.subheadline)
                                if d.hdr { HDRControl(settings: $d) }
                                Toggle("同时存入相册", isOn: $d.saveToPhotos).font(.subheadline)
                            }
                        }
                        .padding(14)
                    }
                    .frame(height: 220)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                }
            } else if shot.hasRaw {
                Button("再次冲洗 RAW") { d = shot.recipe?.settings ?? DevelopSettings(); edit = true }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 22).padding(.vertical, 10)
                    .background(Color.yellow, in: Capsule())
                    .accessibilityIdentifier("editRaw")
            } else {
                Text("没有配套 DNG，仅可查看成片").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        .background(Color.black.ignoresSafeArea())
        .tint(.yellow)
        .disabled(saving)
        .navigationBarBackButtonHidden(saving)
        .navigationTitle(edit ? "RAW 冲洗" : "成片").navigationBarTitleDisplayMode(.inline)
        .toolbar { ShareLink(item: shot.id) { Label("分享原片", systemImage: "square.and.arrow.up") } }
        .task {
            original = await Task.detached { [shot] in shot.image(2400) }.value
            if original == nil { message = "无法读取成片" }
        }
        .task(id: edit ? d : nil) {
            guard edit else { return }
            loading = true
            message = ""
            let settings = d
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }
            let image = try? await Renderer.shared.render(shot, settings)
            guard !Task.isCancelled else { return }
            rendered = image
            if image == nil { message = "无法显影，请检查 DNG 与包围曝光副帧" }
            loading = false
        }
    }
    func save() {
        saving = true
        message = "正在导出全分辨率副本…"
        var settings = d
        #if DEBUG
        if ProcessInfo.processInfo.environment["PL_TEST_LOCAL"] == "1" { settings.saveToPhotos = false }
        #endif
        settings.saveDNG = false
        settings.keepApplePhoto = false
        Task {
            let result = await Task.detached(priority: .userInitiated) { [shot, settings] in
                guard let job = try? shot.job(settings) else { return "读取 DNG 失败" }
                return await Developer.process(job).message
            }.value
            message = result
            saving = false
        }
    }
}

struct PLSliderRow: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    var step: Float = 0.05
    var format: (Float) -> String = { String(format: "%.2f", $0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(format(value))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: step)
                .accessibilityLabel(title)
        }
    }
}

struct HEIFControl: View {
    @Binding var settings: DevelopSettings

    var body: some View {
        Picker("HEIF 质量", selection: Binding(get: { settings.outputQuality }, set: { settings.heifQuality = $0 })) {
            ForEach(HEIFQuality.allCases, id: \.self) { quality in
                Text(quality.label).tag(quality)
            }
        }.accessibilityIdentifier("heifQuality")
        if settings.hdr {
            Text(settings.outputQuality == .fine ? "HDR 增益图与主图同尺寸" : "HDR 增益图宽高各减半，主图保留原尺寸")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct HDRControl: View {
    @Binding var settings: DevelopSettings
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let peak = settings.hdrPeak {
                HStack {
                    Text("HDR 高光上限").font(.subheadline)
                    Spacer()
                    Text(String(format: "%.1f×", peak)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    if abs(peak - DevelopSettings.defaultPeak) >= 0.05 {
                        Button("默认") { settings.hdrPeak = DevelopSettings.defaultPeak }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                    }
                }
                Slider(value: Binding(get: { settings.hdrPeak ?? DevelopSettings.defaultPeak },
                                      set: { settings.hdrPeak = $0 }), in: 1.5...6, step: 0.1)
                    .accessibilityLabel("HDR 高光上限")
            } else {
                Button("旧版配方 · 使用自然 HDR 映射") { settings.hdrPeak = DevelopSettings.defaultPeak }
                    .font(.subheadline)
            }
        }
    }
}

struct HighlightControls: View {
    @Binding var settings: DevelopSettings
    let front: Bool
    var includeDefringe: Bool = true

    var body: some View {
        PLSliderRow(
            title: "高光压制",
            value: Binding(get: { settings.highlights ?? 0 }, set: {
                settings.highlights = $0
                if $0 > 0 && settings.hdrPeak == nil { settings.hdrPeak = DevelopSettings.defaultPeak }
            }),
            range: 0...1,
            step: 0.05,
            format: { $0.formatted(.percent.precision(.fractionLength(0))) }
        )
        if includeDefringe {
            Toggle("自动去色边", isOn: Binding(get: { settings.defringe ?? false },
                                           set: { settings.defringe = $0 }))
        }
        if front {
            Toggle("逆光人像补光", isOn: Binding(get: { settings.portraitFill ?? false },
                                          set: { settings.portraitFill = $0 }))
        }
    }
}
