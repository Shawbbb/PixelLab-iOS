import SwiftUI
import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers

extension Look {
    static var choices: [Look] { [.natural] + GRLooks.shared.entries.map { .gr($0.id) } }
}

// MARK: - True EDR / HDR Image View (iOS 17+ UIImageReader + preferredImageDynamicRange = .high)

// Keep pan/zoom on UIKit's scrolling path. Only a one-finger pull at fit
// scale sends interactive dismissal progress back to the SwiftUI pager.
private struct RAWPreview<Controls: View>: UIViewRepresentable, Animatable {
    let image: UIImage?
    let url: URL
    let top: CGFloat
    var bottom: CGFloat
    var animatableData: CGFloat {
        get { bottom }
        set { bottom = newValue }
    }
    @ViewBuilder var controls: () -> Controls

    final class Surface: UIView {
        let photo = PhotoScrollView()
        let header: UIView & UIContentView
        let edge = UIScrollEdgeElementContainerInteraction()
        var top: CGFloat = 0

        init(header: UIView & UIContentView) {
            self.header = header
            super.init(frame: .zero)
            backgroundColor = .black
            addSubview(photo)
            addSubview(header)
            photo.topEdgeEffect.style = .soft
            photo.topEdgeEffect.isHidden = true
            edge.scrollView = photo
            edge.edge = .top
            header.addInteraction(edge)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            photo.frame = bounds
            header.frame = CGRect(x: 0, y: top, width: bounds.width, height: 48)
            let inset = header.frame.maxY + 6
            if photo.contentInset.top != inset {
                photo.contentInset.top = inset
                if photo.atRest { photo.contentOffset.y = -inset }
            }
        }
    }

    private var configuration: some UIContentConfiguration {
        UIHostingConfiguration { controls() }.margins(.all, 0)
    }

    func makeUIView(context: Context) -> Surface {
        Surface(header: configuration.makeContentView())
    }

    func updateUIView(_ surface: Surface, context: Context) {
        surface.header.configuration = configuration
        surface.photo.previewBottom = bottom
        if surface.top != top {
            surface.top = top
            surface.setNeedsLayout()
        }
        if let image {
            surface.photo.configure(image, url: url, viewport: nil, hdrAmount: 1, onPull: nil)
        }
    }
}

final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
    private let canvas = UIView()
    private let base = UIImageView()
    private let hdr = UIImageView()
    private var url: URL?
    private var viewport: CGSize?
    private var lastSize = CGSize.zero
    // Keep a full-screen scroll surface. The list only affects the fit scale.
    // Freeze that scale while inspecting a detail, even if the list moves.
    var previewBottom: CGFloat = 0 {
        didSet {
            if previewBottom != oldValue && zoomScale == minimumZoomScale { setNeedsLayout() }
        }
    }
    private var onPull: ((CGSize, Bool) -> Void)?
    private lazy var pull = UIPanGestureRecognizer(target: self, action: #selector(pulling))
    private var tile = CGRect.zero
    private var opening: CGFloat = 1

    // The viewport and page stride never resize. Interpolate only the visible
    // photo rectangle so there is no second "unfold" when the aspect changes.
    func setTransition(from rect: CGRect, progress: CGFloat) {
        let next = rect.isEmpty || progress >= 0.9999 ? 1 : max(0, progress)
        guard next != opening || (next < 1 && tile != rect) else { return }
        tile = rect
        opening = next
        clipsToBounds = next == 1
        if next < 1 && zoomScale != 1 { setZoomScale(1, animated: false) }
        lastSize = .zero
        setNeedsLayout()
    }

    var atRest: Bool {
        zoomScale == minimumZoomScale && !isZooming && !isZoomBouncing &&
        !isDecelerating && !isZoomAnimating
    }
    var canPull: Bool { onPull != nil && atRest }

    init() {
        super.init(frame: .zero)
        delegate = self
        maximumZoomScale = 6
        // Leave horizontal and downward pans to the pager and the pull
        // recognizer until a pinch or double tap actually enlarges the image.
        panGestureRecognizer.isEnabled = false
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        delaysContentTouches = false
        addSubview(canvas)
        base.preferredImageDynamicRange = .standard
        hdr.preferredImageDynamicRange = .high
        for layer in [base, hdr] {
            layer.contentMode = .scaleAspectFill
            layer.clipsToBounds = true
            layer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            canvas.addSubview(layer)
        }
        pull.maximumNumberOfTouches = 1
        addGestureRecognizer(pull)
        let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ image: UIImage, url: URL, viewport: CGSize?, hdrAmount: CGFloat,
                   onPull: ((CGSize, Bool) -> Void)?) {
        self.onPull = onPull
        if self.url != url {
            self.url = url
            setZoomScale(1, animated: false)
            pull.isEnabled = true
            panGestureRecognizer.isEnabled = false
            lastSize = .zero
        }
        if self.viewport != viewport {
            self.viewport = viewport
            lastSize = .zero
        }
        if hdr.image !== image {
            if hdr.image?.size != image.size { lastSize = .zero }
            hdr.image = image
            base.image = image
        }
        hdr.alpha = hdrAmount
        base.isHidden = hdrAmount >= 1
        if atRest && panGestureRecognizer.isEnabled { panGestureRecognizer.isEnabled = false }
        if lastSize == .zero { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // UIKit can reactivate its pan when the scroll view enters a window.
        // Keep the independent pinch recognizer available at minimum scale.
        if atRest && panGestureRecognizer.isEnabled { panGestureRecognizer.isEnabled = false }
        let size = bounds.size
        if zoomScale == minimumZoomScale && contentInset.bottom != previewBottom {
            contentInset.bottom = previewBottom
            lastSize = .zero
        }
        guard size != lastSize, size.width > 0, size.height > 0,
              let photo = hdr.image?.size, photo.width > 0, photo.height > 0 else { return }
        lastSize = size

        let area = viewport ?? CGSize(width: size.width, height: max(1, size.height - contentInset.top - contentInset.bottom))
        let fit = min(area.width / photo.width, area.height / photo.height)
        let fitted = CGSize(width: min(size.width, photo.width * fit),
                            height: min(size.height, photo.height * fit))
        if opening < 1 {
            let destination = CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2,
                                     width: fitted.width, height: fitted.height)
            func blend(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * opening }
            canvas.frame = CGRect(x: blend(tile.minX, destination.minX), y: blend(tile.minY, destination.minY),
                                  width: blend(tile.width, fitted.width), height: blend(tile.height, fitted.height))
            return
        }
        canvas.bounds = CGRect(origin: .zero, size: fitted)
        contentSize = canvas.frame.size
        if contentInset.top > 0 && atRest && contentOffset.y != -contentInset.top {
            contentOffset.y = -contentInset.top
        }
        centerPhoto()
    }

    private func centerPhoto() {
        let lift = min(1, max(0, zoomScale - minimumZoomScale))
        let height = bounds.height - contentInset.top - contentInset.bottom * (1 - lift)
        let center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                             y: max(height, contentSize.height) / 2)
        if canvas.center != center { canvas.center = center }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard contentInset.top > 0 else { return }
        // At fit the controls sit over pure black. Only the real, panned
        // image can contribute to the system's soft scroll edge.
        let hidden = canvas.frame.minY - contentOffset.y >= contentInset.top - 0.5 ||
            zoomScale <= minimumZoomScale
        if topEdgeEffect.isHidden != hidden { topEdgeEffect.isHidden = hidden }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        // A pinch ending with one finger still down must never turn into a pull.
        pull.isEnabled = false
        panGestureRecognizer.isEnabled = true
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        pull.isEnabled = scale <= minimumZoomScale
        panGestureRecognizer.isEnabled = scale > minimumZoomScale
        if scale <= minimumZoomScale { setNeedsLayout() }
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerPhoto()
        if zoomScale == minimumZoomScale && previewBottom != contentInset.bottom { setNeedsLayout() }
        if contentInset.top > 0 { scrollViewDidScroll(self) }
        // Consume horizontal drags even when a zoomed portrait still fits across.
        let enlarged = zoomScale > minimumZoomScale
        if alwaysBounceHorizontal != enlarged { alwaysBounceHorizontal = enlarged }
        if !isZooming && !isZoomAnimating { panGestureRecognizer.isEnabled = enlarged }
    }

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === pull {
            let v = pull.velocity(in: window)
            return canPull && v.y > abs(v.x) * 1.25
        }
        if gesture === panGestureRecognizer && atRest && gesture.numberOfTouches < 2 {
            return false
        }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    @objc private func doubleTap(_ tap: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let p = tap.location(in: canvas)
            guard canvas.bounds.contains(p) else { return }
            let scale = min(maximumZoomScale, max(2, bounds.width / canvas.bounds.width,
                                                   bounds.height / canvas.bounds.height))
            let w = bounds.width / scale, h = bounds.height / scale
            zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
        }
    }

    @objc private func pulling(_ pan: UIPanGestureRecognizer) {
        let d = pan.translation(in: window)
        switch pan.state {
        case .began, .changed:
            onPull?(CGSize(width: d.x, height: max(0, d.y)), false)
        case .ended:
            let close = canPull && d.y > abs(d.x) * 1.25 && d.y > 30 &&
                (d.y > 120 || pan.velocity(in: window).y > 650)
            onPull?(.zero, close)
        case .cancelled, .failed:
            onPull?(.zero, false)
        default: break
        }
    }
}

enum HDRLoader {
    private static let thumbCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 260
        return c
    }()

    /// Decodes a HEIC file preserving its ISO / Apple HDR Gain Map for true EDR display (detail view only).
    static func loadHDR(from url: URL, maxSide: CGFloat = 2400) -> UIImage? {
        var cfg = UIImageReader.Configuration()
        cfg.prefersHighDynamicRange = true
        cfg.preparesImagesForDisplay = true
        cfg.pixelsPerInch = 0
        if maxSide > 0 { cfg.preferredThumbnailSize = CGSize(width: maxSide, height: maxSide) }
        if let img = UIImageReader(configuration: cfg).image(contentsOf: url) {
            return img
        }
        return loadThumbnailSDR(from: url, size: Int(maxSide))
    }

    static func loadHDR(from data: Data) -> UIImage? {
        var cfg = UIImageReader.Configuration()
        cfg.prefersHighDynamicRange = true
        cfg.preparesImagesForDisplay = true
        return UIImageReader(configuration: cfg).image(data: data) ?? UIImage(data: data)
    }

    static func cachedThumbnail(_ url: URL) -> UIImage? {
        thumbCache.object(forKey: "\(url.path)#320#n" as NSString)
    }

    /// Fast cached SDR thumbnail for instant scrolling in Grid & Filmstrip overviews (zero HDR overhead).
    static func loadThumbnailSDR(from url: URL, size: Int, vertical: Bool = false) -> UIImage? {
        let key = "\(url.path)#\(size)#\(vertical ? "v" : "n")" as NSString
        if let cached = thumbCache.object(forKey: key) { return cached }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: size,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let original = UIImage(cgImage: cg)
        if vertical && size == 480 {
            // The grid can use the very same pixel buffer on the reverse transition.
            thumbCache.setObject(original, forKey: "\(url.path)#320#n" as NSString)
        }
        let img = vertical ? original.sensorOrientedVertical() : original
        thumbCache.setObject(img, forKey: key)
        return img
    }
}

extension UIImage {
    /// Rotates landscape images 90° clockwise so every filmstrip frame shares the unified vertical 3:2 CMOS orientation.
    func sensorOrientedVertical() -> UIImage {
        guard size.width > size.height * 1.02 else { return self }
        guard let cg = cgImage else { return self }
        let nextOrient: UIImage.Orientation
        switch imageOrientation {
        case .up: nextOrient = .right
        case .right: nextOrient = .down
        case .down: nextOrient = .left
        case .left: nextOrient = .up
        case .upMirrored: nextOrient = .rightMirrored
        case .rightMirrored: nextOrient = .downMirrored
        case .downMirrored: nextOrient = .leftMirrored
        case .leftMirrored: nextOrient = .upMirrored
        @unknown default: nextOrient = .right
        }
        return UIImage(cgImage: cg, scale: scale, orientation: nextOrient)
    }
}

// MARK: - Look Picker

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

// MARK: - Recipe & Multi-Version Shot Model

struct Recipe: Codable {
    var settings: DevelopSettings
    var pro: Bool
    var front: Bool
    var zoom: CGFloat
    var lensID: String?
    var crop: CGFloat?
    var mirrored: Bool
    var exposures: [Double]

    init(_ job: CaptureJob) {
        settings = job.develop
        pro = job.pipeline == .proRAW
        front = job.lens.isFront
        zoom = job.lens.cropZoom
        lensID = job.lens.id
        crop = job.crop
        mirrored = job.mirrored
        exposures = job.rawFrames.map(\.exposure)
    }
    var lens: Lens {
        switch lensID {
        case Lens.ultraWide.id: .ultraWide
        case Lens.tele3x.id: .tele3x
        case Lens.frontFallback.id: .frontFallback
        default: front ? .front : (zoom == 2 ? .back2x : .back1x)
        }
    }
    func store(nextTo url: URL) throws {
        try JSONEncoder().encode(self).write(to: url.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
    }
}

struct ShotVersion: Identifiable, Hashable {
    let url: URL
    let label: String
    let order: Int
    var id: URL { url }
    var recipe: Recipe? {
        guard let data = try? Data(contentsOf: url.deletingPathExtension().appendingPathExtension("json")) else { return nil }
        return try? JSONDecoder().decode(Recipe.self, from: data)
    }
}

struct Shot: Identifiable, Hashable {
    let id: URL
    var versions: [ShotVersion] = []

    var stem: URL { id.deletingPathExtension() }
    var baseStemName: String { Self.baseStem(of: id) }
    var baseStemURL: URL { id.deletingLastPathComponent().appendingPathComponent(baseStemName) }
    var raw: URL { baseStemURL.appendingPathExtension("dng") }
    var hasRaw: Bool { FileManager.default.fileExists(atPath: raw.path) }
    var displayURL: URL { versions.last?.url ?? id }
    var recipe: Recipe? {
        if let v = versions.last?.recipe { return v }
        guard let data = try? Data(contentsOf: baseStemURL.appendingPathExtension("json")) else { return nil }
        return try? JSONDecoder().decode(Recipe.self, from: data)
    }

    static func baseStem(of url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        if let range = name.range(of: #"_v\d+$"#, options: .regularExpression) {
            return String(name[..<range.lowerBound])
        }
        return name
    }

    private static func versionOrder(of url: URL) -> (Int, String) {
        let name = url.deletingPathExtension().lastPathComponent
        if let range = name.range(of: #"_v(\d+)$"#, options: .regularExpression) {
            let numStr = name[range].dropFirst(2)
            let n = Int(numStr) ?? 2
            return (n, "v\(n)")
        }
        return (1, "原片")
    }

    /// Groups all versions (`<base>.heic`, `<base>_v2.heic`, …) under one Shot and sorts strictly
    /// by original capture timestamp (`PL_yyyyMMdd_HHmmss`, newest first).
    static func list() -> [Shot] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: Developer.docs, includingPropertiesForKeys: nil)) ?? []
        let primaries = urls.filter { u in
            let n = u.lastPathComponent
            return u.pathExtension == "heic" && n.hasPrefix("PL_") && !n.hasSuffix("_apple.heic")
        }
        var grouped: [String: [URL]] = [:]
        for u in primaries {
            grouped[baseStem(of: u), default: []].append(u)
        }
        return grouped.keys.sorted(by: >).compactMap { base in
            guard let list = grouped[base], !list.isEmpty else { return nil }
            let vers = list.map { u -> ShotVersion in
                let (ord, lbl) = versionOrder(of: u)
                return ShotVersion(url: u, label: lbl, order: ord)
            }.sorted { $0.order < $1.order }
            let primaryURL = vers.first?.url ?? list[0]
            return Shot(id: primaryURL, versions: vers)
        }
    }

    func image(_ size: Int) -> UIImage? {
        HDRLoader.loadThumbnailSDR(from: displayURL, size: size)
    }

    func job(_ d: DevelopSettings) throws -> CaptureJob {
        let r = recipe
        let front = r?.front ?? baseStemName.contains("_front")
        let lens = r?.lens ?? (front ? Lens.front : .back1x)
        let job = CaptureJob(pipeline: (r?.pro ?? front) ? .proRAW : .raw, lens: lens,
                             develop: d, mirrored: r?.mirrored ?? false, crop: r?.crop)
        let data = try Data(contentsOf: raw, options: .mappedIfSafe)
        if let src = CGImageSourceCreateWithData(data as CFData, nil) {
            job.metadata = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] ?? [:]
        }
        job.rawFrames = [(data, r?.exposures.first ?? 0)]
        if let r {
            for i in r.exposures.indices.dropFirst() {
                let url = baseStemURL.deletingLastPathComponent().appendingPathComponent(baseStemName + "_b\(i).dng")
                job.rawFrames.append((try Data(contentsOf: url, options: .mappedIfSafe), r.exposures[i]))
            }
        }
        return job
    }
}

// MARK: - Photo Library (Grid Mode & Light Table Filmstrip Mode)

struct PhotoLibrary: View {
    @Environment(\.dismiss) var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("galleryStyle") private var galleryStyle: GalleryStyle = .grid
    @State private var gridSource: URL?
    @State private var gridWidth: CGFloat = 0
    @State private var expanded = false
    @State private var closing = false
    @State private var selectedVersion: URL?
    private struct EditRequest: Hashable {
        let shot: Shot
        let url: URL
    }

    private var gridShot: Shot? {
        guard let gridSource else { return nil }
        return shots.first { $0.id == gridSource }
    }

    private func closeGridPhoto() {
        guard !closing else { return }
        closing = true
        withAnimation(.easeInOut(duration: 0.29), completionCriteria: .removed) {
            expanded = false
        } completion: {
            selectedVersion = nil
            gridSource = nil
            closing = false
        }
    }

    private var title: String {
        if let gridShot { return gridShot.baseStemName.prefix(18).replacingOccurrences(of: "PL_", with: "") }
        if zoomedFilmShot != nil { return "胶卷观片" }
        return galleryStyle == .filmstrip ? "胶卷看片台" : "照片与冲洗"
    }

    @State private var shots = [Shot]()
    @State private var selecting = false
    @State private var selectedIDs: Set<URL> = []
    @State private var zoomedFilmShot: Shot? = nil
    @State private var rawEditShot: EditRequest? = nil

    private func switchGallery() {
        PLHaptics.selection()
        galleryStyle = galleryStyle == .grid ? .filmstrip : .grid
    }

    private func toggleSelectionMode() {
        PLHaptics.selection()
        withAnimation(.snappy(duration: 0.2)) {
            selecting.toggle()
            if !selecting { selectedIDs.removeAll() }
        }
    }

    private static let columns = 3
    private static let spacing: CGFloat = 3

    private func gridTile(_ shot: Shot) -> some View {
        let checked = selectedIDs.contains(shot.id)
        return Button {
            guard selecting else { gridSource = shot.id; return }
            PLHaptics.selection()
            if checked { selectedIDs.remove(shot.id) } else { selectedIDs.insert(shot.id) }
        } label: {
            Tile(shot: shot)
                .overlay(alignment: .bottomTrailing) {
                    if selecting {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 23, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(checked ? Color.black : .white, Color.yellow)
                            .background(.black.opacity(0.35), in: Circle())
                            .shadow(color: .black.opacity(0.45), radius: 1)
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityIdentifier("shot-" + shot.id.lastPathComponent)
        .anchorPreference(key: GridAnchor.self, value: .bounds) { gridSource == shot.id ? $0 : nil }
        .id(shot.id)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if shots.isEmpty {
                    Color.black.ignoresSafeArea()
                        .overlay {
                            ContentUnavailableView("暂无照片", systemImage: "photo", description: Text("拍摄后可在这里查看，保留 DNG 可再次冲洗。"))
                        }
                } else if galleryStyle == .filmstrip {
                    FilmstripLightTableContainer(
                        shots: shots,
                        selecting: selecting,
                        selectedIDs: $selectedIDs,
                        zoomedShot: $zoomedFilmShot,
                        onOpenRawEdit: { shot in withAnimation { rawEditShot = EditRequest(shot: shot, url: shot.displayURL) } }
                    )
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 1.06, anchor: .bottom)))
                    .zIndex(1)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: Self.columns), spacing: Self.spacing) {
                                ForEach(shots) { shot in
                                    gridTile(shot)
                                }
                            }
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
                            .gesture(GridBrush(enabled: selecting && gridSource == nil,
                                               width: gridWidth, columns: Self.columns, spacing: Self.spacing,
                                               shots: shots, selected: $selectedIDs))
                        }
                        .background(Color.black)
                        .allowsHitTesting(gridSource == nil)
                        .accessibilityHidden(gridSource != nil)
                        .overlayPreferenceValue(GridAnchor.self) { anchor in
                            if let shot = gridShot {
                                GeometryReader { proxy in
                                    GridReviewPager(shots: shots, source: $gridSource, current: shot, hasRaw: shot.hasRaw,
                                                    target: anchor.map { proxy[$0].offsetBy(
                                                        dx: proxy.frame(in: .global).minX,
                                                        dy: proxy.frame(in: .global).minY)
                                                    } ?? .zero,
                                                    expanded: expanded, selectedVersion: $selectedVersion, close: closeGridPhoto,
                                                    edit: { shot in
                                                        withAnimation {
                                                            rawEditShot = EditRequest(shot: shot, url: selectedVersion ?? shot.displayURL)
                                                        }
                                                    })
                                        .task {
                                            // Wait for the selected page to lay out at the tile before expanding.
                                            try? await Task.sleep(for: .milliseconds(32))
                                            guard !Task.isCancelled, !closing else { return }
                                            withAnimation(.timingCurve(0.22, 0.72, 0.23, 1, duration: reduceMotion ? 0.15 : 0.36)) { expanded = true }
                                        }
                                }
                                .transition(.identity)
                            }
                        }
                        .onChange(of: gridSource) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                    }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
                }
            }
            .ignoresSafeArea(.container, edges: .bottom)
            .background(Color.black.ignoresSafeArea())
            .toolbar(.hidden, for: .bottomBar)
            .animation(.easeInOut(duration: reduceMotion ? 0.18 : 0.34), value: galleryStyle)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ZStack(alignment: .leading) {
                        if expanded {
                            Button(action: closeGridPhoto) { Image(systemName: "chevron.left") }
                                .accessibilityLabel("返回照片与冲洗")
                                .transition(.opacity)
                        } else if zoomedFilmShot != nil {
                            Button {
                                PLHaptics.impact(.light)
                                withAnimation(.smooth(duration: 0.34)) { zoomedFilmShot = nil }
                            } label: {
                                Label("总览", systemImage: "chevron.left")
                            }
                        } else {
                            HStack(spacing: 8) {
                                Button(action: switchGallery) {
                                    Image(systemName: galleryStyle == .filmstrip ? "square.grid.3x3" : "film")
                                }.accessibilityLabel("切换图库样式")
                                if !shots.isEmpty {
                                    Button(selecting ? "取消(\(selectedIDs.count))" : "多选", action: toggleSelectionMode)
                                        .font(.subheadline.weight(.medium))
                                }
                            }
                            .transition(.opacity)
                        }
                    }
                    .buttonStyle(.glass)
                    .disabled(closing)
                    .animation(.easeInOut(duration: 0.25), value: expanded)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    ZStack(alignment: .trailing) {
                        if let gridShot, expanded {
                            ShareLink(item: selectedVersion ?? gridShot.displayURL) {
                                Label("分享当前成片", systemImage: "square.and.arrow.up")
                            }
                            .labelStyle(.iconOnly)
                            .transition(.opacity)
                        } else if selecting, !selectedIDs.isEmpty {
                            ShareLink(items: shots.filter { selectedIDs.contains($0.id) }.map(\.displayURL)) {
                                Image(systemName: "square.and.arrow.up")
                            }.accessibilityLabel("分享选中照片")
                        } else if zoomedFilmShot == nil {
                            Button("完成") { dismiss() }.fontWeight(.semibold).transition(.opacity)
                        }
                    }
                    .buttonStyle(.glass)
                    .disabled(closing)
                    .animation(.easeInOut(duration: 0.25), value: expanded)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .navigationDestination(item: $rawEditShot) { request in
                Review(shot: request.shot, initialURL: request.url) { url in
                    shots = Shot.list()
                    if gridSource == request.shot.id { selectedVersion = url }
                    if zoomedFilmShot?.id == request.shot.id {
                        zoomedFilmShot = shots.first { $0.id == request.shot.id }
                    }
                }
            }
            .onAppear { shots = Shot.list() }
        }
        // A detail swipe belongs to the inner zoom transition, even for a fast flick.
        .interactiveDismissDisabled(gridSource != nil || zoomedFilmShot != nil || rawEditShot != nil)
        .preferredColorScheme(.dark)
        .tint(.yellow)
    }

    /// Overview tile: fast cached SDR thumbnail only (zero HDR overhead in overview).
    struct Tile: View {
        let shot: Shot
        @State var image: UIImage?
        var body: some View {
            Color.white.opacity(0.08).aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image = image ?? HDRLoader.cachedThumbnail(shot.displayURL) {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                }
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
                .overlay(alignment: .topTrailing) {
                    if shot.versions.count > 1 {
                        Text("\(shot.versions.count)版")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.72), in: Capsule())
                            .foregroundStyle(.white)
                            .padding(4)
                    }
                }
                .task(id: shot.displayURL) {
                    let url = shot.displayURL
                    image = await Task.detached(priority: .userInitiated) {
                        HDRLoader.loadThumbnailSDR(from: url, size: 320)
                    }.value
                }
        }
    }
}

// MARK: - Grid Detail Pager (True HDR Preview + Left/Right Swipe Between Photos)

/// The initial direction distinguishes a selection stroke from a normal scroll.
/// Apply the range to the original selection so reversing the drag restores it.
private struct GridBrush: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let width: CGFloat
    let columns: Int
    let spacing: CGFloat
    let shots: [Shot]
    @Binding var selected: Set<URL>

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var initial = Set<URL>()
        var start = 0
        var last: Int?
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y)
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView else { return false }
            return other === scroll.panGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        pan.isEnabled = enabled
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        pan.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard enabled, width > 0, !shots.isEmpty else { return }
        let state = context.coordinator
        let pitch = (width + spacing) / CGFloat(columns)
        func index(_ point: CGPoint) -> Int {
            let column = min(columns - 1, max(0, Int((point.x + spacing / 2) / pitch)))
            let row = max(0, Int((point.y + spacing / 2) / pitch))
            return min(shots.count - 1, row * columns + column)
        }
        let point = context.converter.localLocation
        switch pan.state {
        case .began:
            let d = context.converter.localTranslation ?? .zero
            state.start = index(CGPoint(x: point.x - d.x, y: point.y - d.y))
            state.initial = selected
            state.last = nil
            PLHaptics.selection()
        case .changed: break
        case .cancelled, .failed:
            selected = state.initial
            return
        default: return
        }
        let end = index(point)
        guard state.last != end, shots.indices.contains(state.start) else { return }
        state.last = end
        let range = min(state.start, end)...max(state.start, end)
        let ids = shots[range].map(\.id)
        selected = state.initial.contains(shots[state.start].id)
            ? state.initial.subtracting(ids) : state.initial.union(ids)
    }
}

private struct GridAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// Keep the current page and both neighbours decoded for the lifetime of the pager.
/// Changing direction should never replace a loaded image with its SDR thumbnail.
@MainActor @Observable
private final class GridPhotoStore {
    private(set) var images: [URL: UIImage] = [:]

    func prepare(_ shots: [Shot], around id: URL) async {
        guard let index = shots.firstIndex(where: { $0.id == id }) else { return }
        let urls = [index, index + 1, index - 1].filter { shots.indices.contains($0) }.map { shots[$0].displayURL }
        images = images.filter { urls.contains($0.key) }
        await withTaskGroup(of: (URL, UIImage?).self) { group in
            for url in urls where images[url] == nil {
                group.addTask(priority: url == urls.first ? .userInitiated : .utility) {
                    guard !Task.isCancelled else { return (url, nil) }
                    return (url, HDRLoader.loadHDR(from: url, maxSide: 2400))
                }
            }
            for await (url, image) in group {
                guard !Task.isCancelled else { return }
                images[url] = image
            }
        }
    }
}

struct GridReviewPager: View {
    let shots: [Shot]
    @Binding var source: URL?
    let current: Shot
    let hasRaw: Bool
    let target: CGRect
    let expanded: Bool
    @Binding var selectedVersion: URL?
    let close: () -> Void
    let edit: (Shot) -> Void
    @State private var drag = CGSize.zero
    @State private var store = GridPhotoStore()
    @State private var revealed = false

    private var pages: [PhotoPages.Page] {
        guard let i = shots.firstIndex(where: { $0.id == current.id }) else { return [] }
        return shots[max(0, i - 1)...min(shots.count - 1, i + 1)].map { shot in
            let url = shot.displayURL
            return PhotoPages.Page(id: shot.id, url: url,
                                   image: store.images[url] ?? HDRLoader.cachedThumbnail(url))
        }
    }

    var body: some View {
        let progress = min(1, drag.height / 240)
        let opacity = expanded ? 1 - progress : 0
        ZStack {
            // Only the transparent pager travels. The black scrim stays screen-sized.
            Color.black.ignoresSafeArea().opacity(opacity)
            SingleHDRPhotoPage(shot: current, hasRaw: hasRaw, onEditRaw: { edit(current) },
                               target: target, expanded: expanded,
                               pages: pages, onPage: { id in
                                   if expanded { selectedVersion = nil; source = id }
                               },
                               hdrAmount: revealed && expanded ? 1 - progress : 0,
                               controlsOpacity: max(0, opacity * 4 - 3), selection: $selectedVersion,
                               onPull: { translation, finish in
                                   guard expanded else { return }
                                   if translation == .zero {
                                       withAnimation(.smooth(duration: 0.29)) { drag = .zero }
                                       if finish { close() }
                                   } else { drag = translation }
                               })
            .scaleEffect(expanded ? 1 - 0.2 * progress : 1)
            .offset(expanded ? drag : .zero)
        }
        .task(id: current.displayURL) { await store.prepare(shots, around: current.id) }
        .onChange(of: current.id) { _, _ in revealed = true }
        .onChange(of: expanded && store.images[current.displayURL] != nil, initial: true) { _, ready in
            guard ready, !revealed else { return }
            withAnimation(.easeInOut(duration: 0.42)) { revealed = true }
        }
    }
}

// The paging scroll view only handles horizontal swipes at fit scale.
// Keep the actual zoom views alive as they move between neighbouring slots.
struct PhotoPages: UIViewRepresentable, Animatable {
    struct Page {
        let id: URL
        let url: URL
        let image: UIImage?
    }
    let pages: [Page]
    let current: URL
    let viewport: CGSize
    var hdrAmount: CGFloat
    var tile: CGRect = .zero
    var progress: CGFloat = 1
    let onPage: (URL) -> Void
    let onPull: (CGSize, Bool) -> Void

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(hdrAmount, progress) }
        set { hdrAmount = newValue.first; progress = newValue.second }
    }

    func makeUIView(context: Context) -> Pager { Pager() }
    func updateUIView(_ view: Pager, context: Context) { view.update(self) }

    final class Pager: UIScrollView, UIScrollViewDelegate {
        private var views: [URL: PhotoScrollView] = [:]
        private var ids: [URL] = []
        private var active: URL?
        private var onPage: ((URL) -> Void)?
        private var lastSize = CGSize.zero

        init() {
            super.init(frame: .zero)
            delegate = self
            isPagingEnabled = true
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            panGestureRecognizer.maximumNumberOfTouches = 1
            delaysContentTouches = false
        }

        required init?(coder: NSCoder) { fatalError() }

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            if gesture === panGestureRecognizer {
                let v = panGestureRecognizer.velocity(in: self)
                guard abs(v.x) > abs(v.y), let active,
                      views[active]?.atRest == true else { return false }
            }
            return super.gestureRecognizerShouldBegin(gesture)
        }

        func update(_ model: PhotoPages) {
            onPage = model.onPage
            let transitioning = model.progress < 0.9999 && !model.tile.isEmpty
            if clipsToBounds == transitioning { clipsToBounds = !transitioning }
            if isUserInteractionEnabled == transitioning { isUserInteractionEnabled = !transitioning }
            let next = model.pages.map(\.id)
            if ids != next || active != model.current {
                for id in ids where !next.contains(id) {
                    views.removeValue(forKey: id)?.removeFromSuperview()
                }
                ids = next
                active = model.current
                lastSize = .zero
                setNeedsLayout()
            }
            for page in model.pages {
                guard let image = page.image else { continue }
                let view: PhotoScrollView
                if let existing = views[page.id] {
                    view = existing
                } else {
                    view = PhotoScrollView()
                    views[page.id] = view
                    addSubview(view)
                    // The pager declines vertical or zoomed pans in shouldBegin.
                    // Give it first refusal before the nested scroll view pans.
                    view.panGestureRecognizer.require(toFail: panGestureRecognizer)
                    lastSize = .zero
                    setNeedsLayout()
                }
                let selected = page.id == active
                view.isHidden = transitioning && !selected
                view.setTransition(from: selected ? model.tile : .zero, progress: model.progress)
                if view.isUserInteractionEnabled != selected {
                    view.isUserInteractionEnabled = selected
                    view.accessibilityElementsHidden = !selected
                }
                view.configure(image, url: page.url, viewport: model.viewport,
                               hdrAmount: selected ? model.hdrAmount : 1,
                               onPull: selected ? model.onPull : nil)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = bounds.size
            guard lastSize != size, size.width > 0, size.height > 0, let active,
                  let slot = ids.firstIndex(of: active) else { return }
            lastSize = size
            contentSize = CGSize(width: size.width * CGFloat(ids.count), height: size.height)
            for (i, id) in ids.enumerated() {
                views[id]?.frame = CGRect(x: CGFloat(i) * size.width, y: 0,
                                          width: size.width, height: size.height)
            }
            if !isDragging && !isDecelerating {
                contentOffset = CGPoint(x: CGFloat(slot) * size.width, y: 0)
            }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { settle() }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

        private func settle() {
            guard bounds.width > 0 else { return }
            let index = Int((contentOffset.x / bounds.width).rounded())
            if ids.indices.contains(index), ids[index] != active { onPage?(ids[index]) }
        }
    }
}

private struct SingleHDRPhotoPage: View {
    let shot: Shot
    let hasRaw: Bool
    let onEditRaw: () -> Void
    let target: CGRect
    let expanded: Bool
    let pages: [PhotoPages.Page]
    let onPage: (URL) -> Void
    let hdrAmount: CGFloat
    let controlsOpacity: CGFloat
    @Binding var selection: URL?
    @State private var version: (url: URL, image: UIImage)?
    let onPull: (CGSize, Bool) -> Void

    private var versions: [ShotVersion] {
        shot.versions.isEmpty ? [ShotVersion(url: shot.id, label: "原片", order: 1)] : shot.versions
    }
    private var currentURL: URL {
        if let selection { return selection }
        return shot.displayURL
    }

    private var visiblePages: [PhotoPages.Page] {
        guard currentURL != shot.displayURL else { return pages }
        let image = version?.url == currentURL ? version?.image : HDRLoader.cachedThumbnail(currentURL)
        return pages.map { $0.id == shot.id ? .init(id: shot.id, url: currentURL, image: image) : $0 }
    }

    var body: some View {
        VStack(spacing: 10) {
            if versions.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(versions) { v in
                            let sel = v.url == currentURL
                            Button {
                                PLHaptics.selection()
                                selection = v.url
                            } label: {
                                Text(v.label)
                                    .font(.system(size: 12, weight: sel ? .bold : .medium, design: .rounded))
                                    .foregroundStyle(sel ? .black : .white.opacity(0.85))
                                    .padding(.horizontal, 12).padding(.vertical, 5)
                                    .background(sel ? Color.yellow : Color.white.opacity(0.12), in: Capsule())
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.top, 4)
                .opacity(controlsOpacity)
            }

            Color.clear
                .overlay {
                    GeometryReader { geo in
                        if visiblePages.contains(where: { $0.id == shot.id && $0.image != nil }) {
                            let area = geo.frame(in: .global)
                            PhotoPages(pages: visiblePages, current: shot.id, viewport: geo.size,
                                       hdrAmount: hdrAmount,
                                       tile: target.offsetBy(dx: -area.minX, dy: -area.minY),
                                       progress: expanded ? 1 : 0, onPage: onPage, onPull: onPull)
                                .frame(width: geo.size.width, height: geo.size.height)
                        } else {
                            ProgressView().tint(.yellow).frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }

            Group {
                if hasRaw {
                    Button("RAW 冲洗") { onEditRaw() }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.glassProminent)
                        .tint(.yellow)
                        .foregroundStyle(.black)
                        .padding(.bottom, 10)
                        .accessibilityIdentifier("editRaw")
                } else {
                    Text("没有配套 DNG，仅可查看成片")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.bottom, 10)
                }
            }.padding(.bottom, 24).opacity(controlsOpacity)
        }
        .task(id: currentURL) {
            let url = currentURL
            guard url != shot.displayURL else { return }
            let full = await Task.detached(priority: .userInitiated) {
                HDRLoader.loadHDR(from: url, maxSide: 2400)
            }.value
            guard !Task.isCancelled, let full else { return }
            version = (url, full)
        }
    }
}

// MARK: - Backlit contact sheet

/// All dimensions derive from the exposed area. A crop masks the gate, never stretches it.
private struct FilmLayout {
    let rows: Int
    let gate: CGFloat
    let largeGate: CGFloat
    let inset: CGFloat
    let top: CGFloat
    let gap: CGFloat
    var strip: CGFloat { gate * 1.4 }
    var pitch: CGFloat { gate * 1.56 }
    var advance: CGFloat { largeGate * 1.56 }

    init(_ size: CGSize) {
        let width = max(1, size.width - 48) / 2
        let height = max(1, size.height - 28)
        let idealGate = width / 1.4
        // Prefer four full frames in portrait, with fewer on short displays.
        rows = max(1, min(4, Int(height / (min(idealGate, 105) * 1.56))))
        gate = min(idealGate, height / (CGFloat(rows) * 1.56))
        gap = max(16, min(32, (size.width - 2 * gate * 1.4) / 3))
        inset = max(0, (size.width - 2 * gate * 1.4 - gap) / 2)
        top = max(0, (size.height - CGFloat(rows) * gate * 1.56) / 2)
        largeGate = max(1, min((size.width - 36) / 1.4, (size.height - 134) / 1.56))
    }

    func center(_ index: Int, scroll: CGFloat) -> CGPoint {
        CGPoint(x: inset + strip / 2 + CGFloat(index / rows) * (strip + gap) - scroll,
                y: top + (CGFloat(index % rows) + 0.5) * pitch)
    }
}

/// One diffuser for the whole table. Multiply two feathered ramps once, so
/// scrolling and zooming only move a cached texture, with no opaque rect or shadow.
private enum FilmLight {
    static let color = UIColor(red: 1, green: 0.99, blue: 0.945, alpha: 1)
    static let spread: CGFloat = 1.15

    // Keep the half-light contour fixed. Both ramps use a quarter of their
    // original transition width, sampled at 32 intervals on each edge.
    private static func ramp(midpoint: CGFloat, width: CGFloat) -> CGGradient {
        var colors = [CGColor]()
        var stops = [CGFloat]()
        for edge in [false, true] {
            for i in 0...32 {
                let t = CGFloat(i) / 32
                let opacity = t * t * (3 - 2 * t)
                colors.append(color.withAlphaComponent(edge ? 1 - opacity : opacity).cgColor)
                stops.append((edge ? 1 - midpoint : midpoint) + width * (t - 0.5))
            }
        }
        return CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: stops)!
    }

    static let texture: UIImage = {
        let size = CGSize(width: 1536, height: 1536)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let ctx = renderer.cgContext
            let ramp = FilmLight.ramp(midpoint: (spread - 0.992) / (2 * spread), width: 0.152 / spread)
            ctx.drawLinearGradient(ramp, start: .zero, end: CGPoint(x: size.width, y: 0), options: [])
            ctx.setBlendMode(.destinationIn)
            ctx.drawLinearGradient(ramp, start: .zero, end: CGPoint(x: 0, y: size.height), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
    }()
}

private struct FilmstripLightTableContainer: View {
    let shots: [Shot]
    let selecting: Bool
    @Binding var selectedIDs: Set<URL>
    @Binding var zoomedShot: Shot?
    let onOpenRawEdit: (Shot) -> Void

    var body: some View {
        ZStack {
            Color(uiColor: FilmLight.color)
                .overlay(LinearGradient(colors: [.black.opacity(0.17), .clear, .black.opacity(0.14)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing))
            Rectangle().strokeBorder(.black.opacity(0.38), lineWidth: 8).blur(radius: 12)
            FilmSurface(shots: shots, selecting: selecting, selection: $selectedIDs, active: $zoomedShot)
        }
        .clipped()
        .overlay {
            if let shot = zoomedShot, let index = shots.firstIndex(where: { $0.id == shot.id }) {
                controls(shots[index], index: index).transition(.opacity)
            }
        }
        .background(Color(white: 0.055))
    }

    private func controls(_ active: Shot, index: Int) -> some View {
        VStack {
            Text(String(format: "%02d / %02d", index + 1, shots.count))
                .font(.caption.monospacedDigit()).foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.65), in: Capsule())
            Spacer()
            HStack(spacing: 14) {
                ShareLink(item: active.displayURL) { Label("分享", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.glass).tint(.white)
                if active.hasRaw {
                    Button { onOpenRawEdit(active) } label: {
                        Label("RAW 冲洗", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(.glassProminent).tint(.yellow).foregroundStyle(.black)
                }
            }
        }
        .padding(.top, 14)
        .padding(.bottom, 40)
    }
}

/// Only settled selections cross the SwiftUI boundary. The scroll offset and all
/// intermediate film positions stay in the same UIKit coordinate space.
private struct FilmSurface: UIViewRepresentable {
    let shots: [Shot]
    let selecting: Bool
    @Binding var selection: Set<URL>
    @Binding var active: Shot?

    func makeUIView(context: Context) -> FilmTable { FilmTable() }
    func updateUIView(_ table: FilmTable, context: Context) {
        table.onSelect = { id in
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        }
        table.onFocus = { shot in
            withAnimation(.easeOut(duration: 0.2)) { active = shot }
        }
        table.configure(shots, selecting: selecting, selection: selection, active: active)
    }
}

private final class FilmTable: UIView, UIScrollViewDelegate {
    private let scroll = UIScrollView()
    private let shade = UIView()
    private let lamp = UIImageView(image: FilmLight.texture)
    private var cells = [Int: FilmFrame]()
    private var preparedColumns: Range<Int>?
    private var shots = [Shot]()
    private var selecting = false
    private var selection = Set<URL>()
    var onFocus: ((Shot?) -> Void)?
    var onSelect: ((URL) -> Void)?

    private var target: Int?
    private var anchor = 0
    private var position: CGFloat = 0
    private var zoom: CGFloat = 0
    private var startPosition: CGFloat = 0
    private var returnDirection: CGFloat = 0
    private var startZoom: CGFloat = 1
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(dragFilm))
    private var link: CADisplayLink?
    private var motion: (time: CFTimeInterval, duration: Double, zoom: CGFloat, position: CGFloat)?
    private var layout: FilmLayout { FilmLayout(bounds.size) }

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        shade.backgroundColor = .black
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.decelerationRate = .normal
        scroll.showsHorizontalScrollIndicator = false
        scroll.scrollsToTop = false
        scroll.delegate = self
        addSubview(shade)
        addSubview(lamp)
        addSubview(scroll)
        pan.isEnabled = false
        addGestureRecognizer(pan)
        accessibilityIdentifier = "filmTransport"
        accessibilityTraits = .adjustable
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stop()
            zoom = target == nil ? 0 : 1
            position = CGFloat(target ?? 0)
        }
    }

    func configure(_ items: [Shot], selecting: Bool, selection: Set<URL>, active: Shot?) {
        let changed = self.selecting != selecting || self.selection != selection
        self.shots = items
        self.selecting = selecting
        self.selection = selection
        let next = active.flatMap { shot in items.firstIndex { $0.id == shot.id } }
        if next != target {
            focus(next, notify: false)
        } else if changed {
            UIView.animate(withDuration: 0.20, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.render()
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty else { return }
        let l = layout
        let columns = (shots.count + l.rows - 1) / l.rows
        scroll.frame = bounds
        scroll.contentSize = CGSize(width: max(bounds.width, 2 * l.inset + CGFloat(columns) * (l.strip + l.gap) - l.gap),
                                    height: bounds.height)
        shade.frame = bounds
        render()
    }

    private func columns(_ l: FilmLayout) -> Range<Int> {
        let offset = scroll.contentOffset.x
        let span = l.strip + l.gap
        let left = max(0, Int((offset - l.inset) / span) - 1)
        let right = Int((offset + bounds.width) / span) + 2
        return left..<max(left, right)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // UIScrollView moves existing layers. Only prepare views when the buffer changes.
        guard !bounds.isEmpty, target == nil, zoom == 0, preparedColumns != columns(layout) else { return }
        render()
    }

    private func choose(_ i: Int) {
        guard target == nil, zoom == 0, shots.indices.contains(i) else { return }
        PLHaptics.selection()
        if selecting { onSelect?(shots[i].id) }
        else { focus(i) }
    }

    private func focus(_ next: Int?, notify: Bool = true) {
        let opening = target == nil
        if let next {
            guard shots.indices.contains(next) else { return }
            if opening {
                scroll.setContentOffset(scroll.contentOffset, animated: false)
                scroll.isScrollEnabled = false
                position = CGFloat(next)
            }
            anchor = next
            accessibilityLabel = "第 \(next + 1) 帧，共 \(shots.count) 帧"
        }
        target = next
        isAccessibilityElement = next != nil
        pan.isEnabled = next != nil
        if notify { onFocus?(next.map { shots[$0] }) }
        // Continue from the finger's progress instead of replaying a full close.
        animate(duration: next == nil ? 0.13 + 0.18 * Double(zoom) : (opening ? 0.36 : 0.31))
    }

    override func accessibilityIncrement() { if let target { focus(target + 1) } }
    override func accessibilityDecrement() { if let target { focus(target - 1) } }

    // When crossing a column, move the hidden contact sheet just enough to
    // keep the new return destination in view. Never snap a free scroll.
    private func revealAnchor() {
        let l = layout
        let x = l.center(anchor, scroll: 0).x
        let margin = l.strip / 2 + l.inset
        let offset = max(x + margin - bounds.width, min(scroll.contentOffset.x, x - margin))
        scroll.contentOffset.x = max(0, min(offset, scroll.contentSize.width - bounds.width))
    }

    @objc private func dragFilm(_ gesture: UIPanGestureRecognizer) {
        guard let target else { return }
        let d = gesture.translation(in: self)
        let v = gesture.velocity(in: self)
        let pitch = layout.advance
        switch gesture.state {
        case .began:
            stop()
            returnDirection = abs(v.x) > abs(v.y) ? (v.x < 0 ? -1 : 1) : 0
            startZoom = zoom
            startPosition = position
            if returnDirection != 0 && zoom == 1 { revealAnchor() }
        case .changed:
            if returnDirection != 0 {
                zoom = min(1, max(0, startZoom - returnDirection * d.x / (bounds.width * 0.76)))
            } else {
                let p = startPosition - d.y / pitch
                let bounded = max(0, min(CGFloat(shots.count - 1), p))
                position = bounded + (p - bounded) * 0.13
            }
            render()
        case .ended:
            if returnDirection != 0 {
                let distance = returnDirection * d.x
                if distance > 80 || distance + returnDirection * v.x * 0.12 > 160 { focus(nil) }
                else { animate(duration: 0.24) }
            } else {
                let step = abs(v.y) > 500 ? -v.y : -d.y
                let next = target + (step > 0 ? 1 : -1)
                if (abs(d.y) > pitch * 0.20 || abs(v.y) > 500), shots.indices.contains(next) {
                    PLHaptics.selection()
                    focus(next)
                } else { animate(duration: 0.24) }
            }
        case .cancelled, .failed: animate(duration: 0.24)
        default: break
        }
    }

    private func stop() {
        link?.invalidate()
        link = nil
        motion = nil
    }

    private func animate(duration: Double) {
        stop()
        if zoom == 1 { revealAnchor() }
        motion = (CACurrentMediaTime(), UIAccessibility.isReduceMotionEnabled ? 0.12 : duration, zoom, position)
        let display = CADisplayLink(target: self, selector: #selector(step(_:)))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        display.add(to: .main, forMode: .common)
        link = display
        render()
    }

    @objc private func step(_ display: CADisplayLink) {
        guard let motion else { return }
        let t = min(1, max(0, (display.targetTimestamp - motion.time) / motion.duration))
        let ease = 1 - (1 - t) * (1 - t) * (1 - t)
        let endZoom: CGFloat = target == nil ? 0 : 1
        let z = motion.zoom == 0 || endZoom == 0 ? t * t * (3 - 2 * t) : ease
        zoom = motion.zoom + (endZoom - motion.zoom) * z
        position = motion.position + (CGFloat(anchor) - motion.position) * ease
        if t >= 1 {
            stop()
            zoom = endZoom
            position = CGFloat(anchor)
            scroll.isScrollEnabled = target == nil
        }
        render()
    }

    private func render() {
        guard !bounds.isEmpty, !shots.isEmpty else { return }
        let l = layout
        let offset = scroll.contentOffset.x
        let visibleColumns = columns(l)
        preparedColumns = visibleColumns
        let first = min(shots.count, visibleColumns.lowerBound * l.rows)
        let last = min(shots.count, visibleColumns.upperBound * l.rows)
        var needed = Set(first..<last)
        if target != nil || zoom > 0 {
            let middle = max(0, min(shots.count - 1, Int(position.rounded())))
            needed.formUnion(max(0, middle - 2)...min(shots.count - 1, middle + 2))
        }
        for i in cells.keys where !needed.contains(i) {
            cells[i]?.glow.removeFromSuperview()
            cells.removeValue(forKey: i)?.removeFromSuperview()
        }

        shade.alpha = selecting ? 0.76 : 0.96 * zoom
        lamp.alpha = zoom
        let gate = l.gate + (l.largeGate - l.gate) * zoom
        let source = l.center(anchor, scroll: offset)
        let cx = source.x + (bounds.midX - source.x) * zoom
        // The navigation bar is outside the table. Use the window midpoint for
        // both the transported frame and its diffuser, even during rotation.
        let screenY = window.map { convert(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY), from: $0).y } ?? bounds.midY
        let cy = source.y + (screenY - source.y) * zoom
        // Move one full-size light with the selected frame on entry/exit.
        // During transport cx/cy stay fixed while the strip slides past them.
        let light = CGRect(x: cx - l.largeGate * 0.7 * FilmLight.spread,
                           y: cy - l.advance * 0.5 * FilmLight.spread,
                           width: l.largeGate * 1.4 * FilmLight.spread, height: l.advance * FilmLight.spread)
        lamp.frame = light
        for i in needed {
            let shot = shots[i]
            let cell: FilmFrame
            if let existing = cells[i] { cell = existing }
            else {
                cell = FilmFrame(number: i + 1)
                cell.activate = { [weak self] in self?.choose(i) }
                // Keep overlapping pools below every strip, including neighbouring frames.
                scroll.insertSubview(cell.glow, at: 0)
                scroll.addSubview(cell)
                cells[i] = cell
            }
            let sameStrip = i / l.rows == anchor / l.rows
            let origin = l.center(i, scroll: offset)
            let inReel = sameStrip || zoom >= 0.55
            let y: CGFloat
            let x: CGFloat
            if inReel {
                x = cx
                y = cy + (CGFloat(i) - position) * gate * 1.56
            } else {
                // Until they leave the table, neighbouring strips share the
                // selected strip’s transform, including its inter-column spacing.
                let scale = gate / l.gate
                x = cx + (origin.x - source.x) * scale
                y = cy + (origin.y - source.y) * scale
            }
            let visible = sameStrip ? 1 : (inReel ? (zoom - 0.55) / 0.45 : 1 - zoom / 0.55)
            let selected = selection.contains(shot.id)
            // Retain buffered thumbnails, but don't transform or composite offscreen
            // strips during zoom. Refresh them all before free scrolling resumes.
            let offscreen = abs(x - bounds.midX) > bounds.width / 2 + gate * 0.71
                || abs(y - bounds.midY) > bounds.height / 2 + gate * 0.79
            let detail = zoom > 0 && abs(CGFloat(i) - position) < 1.75
            if zoom > 0 && offscreen && !detail {
                cell.alpha = 0
                cell.endDetail()
                continue
            }
            cell.alpha = visible
            cell.center = CGPoint(x: x + offset, y: y)
            cell.transform = CGAffineTransform(scaleX: gate / FilmFrame.unit, y: gate / FilmFrame.unit)
            if selected {
                cell.glow.bounds.size = CGSize(width: l.strip * FilmLight.spread, height: l.pitch * FilmLight.spread)
                cell.glow.center = cell.center
            }
            cell.show(shot, selected: selected, dim: selecting && !selected,
                      detail: detail, exposure: zoom,
                      light: light.offsetBy(dx: offset, dy: 0), opening: i == anchor && motion?.zoom == 0)
        }
    }
}

/// One physical frame for both layouts. Both exposures use the same decoded
/// image, geometry and layer transaction. Only the aperture mask moves locally.
private final class FilmFrame: UIView {
    static let unit: CGFloat = 280
    private static let acetate: UIImage = {
        let u = unit, size = CGSize(width: u * 1.4, height: u * 1.56)
        return UIGraphicsImageRenderer(size: size).image { renderer in
            let c = renderer.cgContext
            let colors = [UIColor(red: 0.15, green: 0.10, blue: 0.07, alpha: 1).cgColor,
                          UIColor(red: 0.065, green: 0.046, blue: 0.038, alpha: 1).cgColor,
                          UIColor(red: 0.12, green: 0.078, blue: 0.052, alpha: 1).cgColor]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil)!
            c.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: 0), options: [])
            c.setBlendMode(.clear)
            for i in 0..<8 {
                for x: CGFloat in [0.095, 1.305] {
                    let y = (CGFloat(i) + 0.5) * size.height / 8
                    let r = CGRect(x: u * (x - 0.047), y: y - u * 0.036, width: u * 0.094, height: u * 0.072)
                    UIBezierPath(roundedRect: r, cornerRadius: u * 0.013).fill()
                }
            }
        }
    }()

    var activate: (() -> Void)?
    private let sdr = UIImageView()
    private let lit = UIView()
    private let hdr = UIImageView()
    private let cover = UIImageView()
    private var exposure: CGFloat = 0
    // Complete the tone transition before exchanging the decoded full image
    // for a thumbnail. A tonal change and a resolution change never coincide.
    private var coverOpacity: CGFloat { min(1, (1 - exposure) / 0.8) }
    private var revealOnLoad = false
    private let windowMask = CALayer()
    private let badge = UILabel()
    let glow = UIImageView(image: FilmLight.texture)
    private var source: URL?
    private var thumbnail: UIImage?
    private var full: UIImage?
    private var thumbTask: Task<Void, Never>?
    private var hdrTask: Task<Void, Never>?

    init(number: Int) {
        let u = Self.unit
        super.init(frame: CGRect(origin: .zero, size: Self.acetate.size))
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "film-\(number)"
        accessibilityLabel = "第 \(number) 帧"
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        glow.alpha = 0
        // A continuous film base also fills crop margins. Never cut a second,
        // independently antialiased hole around the image.
        let base = UIImageView(image: Self.acetate)
        base.frame = bounds.insetBy(dx: 0, dy: -0.5)
        addSubview(base)
        let aperture = UIView(frame: bounds.insetBy(dx: u * 0.2, dy: u * 0.03))
        aperture.clipsToBounds = true
        addSubview(aperture)
        sdr.frame = aperture.bounds
        sdr.contentMode = .scaleAspectFit
        sdr.preferredImageDynamicRange = .standard
        aperture.addSubview(sdr)
        lit.frame = aperture.bounds
        aperture.addSubview(lit)
        for view in [hdr, cover] {
            view.frame = lit.bounds
            view.contentMode = .scaleAspectFit
            lit.addSubview(view)
        }
        hdr.preferredImageDynamicRange = .high
        cover.preferredImageDynamicRange = .standard
        windowMask.contents = FilmLight.texture.cgImage
        lit.isHidden = true
        for (text, x, y) in [(String(format: "%02dA", number), 0.10, 0.195), ("400", 1.30, 1.365)] {
            let label = UILabel()
            label.text = text
            label.font = .monospacedSystemFont(ofSize: 14, weight: .bold)
            label.textColor = UIColor(red: 1, green: 0.7, blue: 0.29, alpha: 0.90)
            label.sizeToFit()
            label.center = CGPoint(x: u * x, y: u * y)
            addSubview(label)
        }
        badge.font = .systemFont(ofSize: 14, weight: .bold)
        badge.textColor = .white
        badge.backgroundColor = .black.withAlphaComponent(0.65)
        addSubview(badge)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { thumbTask?.cancel(); hdrTask?.cancel() }
    @objc private func tapped() { activate?() }
    override func accessibilityActivate() -> Bool { activate?(); return true }

    func endDetail() {
        guard hdrTask != nil else { return }
        hdrTask?.cancel()
        hdrTask = nil
        lit.isHidden = true
        lit.layer.mask = nil
        cover.layer.removeAllAnimations()
        full = nil
        apply(thumbnail)
    }

    func show(_ shot: Shot, selected: Bool, dim: Bool, detail: Bool, exposure: CGFloat, light: CGRect, opening: Bool) {
        self.exposure = exposure
        let url = shot.displayURL
        if source != url {
            thumbTask?.cancel()
            endDetail()
            source = url
            thumbnail = HDRLoader.cachedThumbnail(url)?.sensorOrientedVertical()
            full = nil
            apply(thumbnail)
            badge.isHidden = shot.versions.count < 2
            badge.text = " \(shot.versions.count)版 "
            badge.sizeToFit()
            badge.frame.origin = CGPoint(x: Self.unit * 1.17 - badge.bounds.width, y: Self.unit * 1.44)
            thumbTask = load(url, high: false)
        }
        if detail && hdrTask == nil {
            revealOnLoad = opening
            lit.isHidden = false
            cover.image = thumbnail
            hdrTask = load(url, high: true)
        } else if !detail {
            endDetail()
        }
        if accessibilityTraits.contains(.selected) != selected {
            accessibilityTraits = selected ? [.button, .selected] : .button
            glow.alpha = selected ? 1 : 0
        }
        sdr.alpha = dim ? 0.23 : 1 - 0.84 * exposure
        guard detail else { return }
        // Keep HDR opaque. Fade the same decoded image in SDR over it, so
        // reducing alpha never forces the HDR layer through a blended group.
        lit.alpha = min(1, exposure / 0.2)
        if full != nil {
            if exposure < 1 && !opening, cover.layer.animation(forKey: "intro") != nil {
                let opacity = cover.layer.presentation()?.opacity ?? 1
                cover.layer.removeAnimation(forKey: "intro")
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = opacity
                fade.duration = 0.14
                cover.layer.add(fade, forKey: "settle")
            }
            cover.alpha = coverOpacity
        } else { cover.alpha = 1 }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Convert the exact same diffuser rect from the scroll view to the
        // aperture. Its physical dimensions never inherit the cell zoom.
        if let scroll = superview {
            let local = lit.convert(light, from: scroll)
            windowMask.frame = local
            // A centered frame needs no offscreen mask pass. Only apply it
            // where the film actually crosses the diffuser boundary.
            let inside = local.insetBy(dx: local.width * 0.08, dy: local.height * 0.08).contains(lit.bounds)
            if inside { lit.layer.mask = nil }
            else if lit.layer.mask == nil { lit.layer.mask = windowMask }
        }
        CATransaction.commit()
    }

    private func apply(_ image: UIImage?) {
        sdr.image = thumbnail ?? image
        cover.image = hdrTask == nil ? nil : image
        guard hdr.image !== full else { return }
        hdr.image = full
        guard full != nil else { return }
        cover.alpha = coverOpacity
        if revealOnLoad {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.42
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            cover.layer.add(fade, forKey: "intro")
        }
    }

    private func load(_ url: URL, high: Bool) -> Task<Void, Never> {
        Task { [weak self] in
            guard !Task.isCancelled else { return }
            let image = await Task.detached(priority: .userInitiated) {
                high ? HDRLoader.loadHDR(from: url, maxSide: 1600)?.sensorOrientedVertical()
                     : HDRLoader.loadThumbnailSDR(from: url, size: 480, vertical: true)
            }.value
            guard !Task.isCancelled, let self, self.source == url, let image else { return }
            if high { self.full = image } else { self.thumbnail = image }
            self.apply(self.full ?? self.thumbnail)
        }
    }
}

// MARK: - Fast Cached RAW Preview Renderer (caches decoded linear DNG at preview resolution)

private actor Renderer {
    static let shared = Renderer()

    private struct CacheKey: Equatable {
        let stem: String
        let lumaNR: Float
        let colorNR: Float
        let adaptive: Bool
        let lensCorrection: Bool
        let defringe: Bool
        let portraitFill: Bool
        let protection: Float
        let legacyEDR: Float?
    }

    private var cachedKey: CacheKey?
    private var cachedLinear: CIImage?
    private var cachedExposure: Double = 0
    private var cachedMeta: [String: Any] = [:]
    private var cachedLens: Lens = .back1x
    private var cachedISO: Float = 0

    /// Fast interactive preview render (~15–25ms on GPU for exposure/contrast/saturation/look/highlights changes).
    func render(_ shot: Shot, _ d: DevelopSettings) throws -> UIImage? {
        try Task.checkCancellation()
        let key = CacheKey(
            stem: shot.baseStemName,
            lumaNR: d.luminanceNR,
            colorNR: d.colorNR,
            adaptive: d.adaptive,
            lensCorrection: d.lensCorrection,
            defringe: d.defringe ?? false,
            portraitFill: d.portraitFill ?? false,
            protection: d.highlights ?? 0, legacyEDR: d.hdrPeak == nil ? d.hdrAmount : nil
        )

        let baseLinear: CIImage
        let exp0: Double
        let meta: [String: Any]
        let lens: Lens

        if cachedKey == key, let hit = cachedLinear {
            baseLinear = hit
            exp0 = cachedExposure
            meta = cachedMeta
            lens = cachedLens
        } else {
            // Decode RAW once with neutral exposure/contrast so all subsequent tone edits run in ~20ms on GPU.
            var neutral = d
            neutral.exposure = 0
            neutral.contrast = 0
            let job = try shot.job(neutral)
            guard let refData = job.rawData,
                  let f = CIRAWFilter(imageData: refData, identifierHint: UTType.dng.identifier) else { return nil }
            Developer.configure(f, job)
            let frames = job.rawFrames.map { RAWFrame(data: $0.data, exposure: $0.exposure) }
            if let merge = Stacker.makeMerge(frames: frames, configure: { Developer.configure($0, job) }) {
                merge.protection = min(1, max(0, d.highlights ?? 0))
                f.linearSpaceFilter = merge
            }
            f.extendedDynamicRangeAmount = d.hdrPeak == nil ? min(2, max(0.3, d.hdrAmount)) : 1.6
            guard var lin = f.outputImage else { return nil }
            lin = Developer.cropTo(lin, zoom: job.lens.cropZoom, aspect: job.crop)
            if job.mirrored { lin = Developer.mirror(lin) }
            // Downscale once to 1280px preview resolution before caching
            let scale = min(1.0, 1280.0 / max(lin.extent.width, lin.extent.height))
            if scale < 1.0 {
                lin = lin.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            if d.defringe == true { lin = Developer.removeFringes(lin) }
            lin = Developer.cleanShadows(lin, iso: job.iso, settings: d)
            if job.lens.isFront, d.portraitFill == true { lin = Developer.fillBacklitPortrait(lin) }

            // Materialize into an in-memory half-float texture so subsequent slider drags are instant
            guard let materialized = Developer.ctx.createCGImage(
                lin, from: lin.extent, format: .RGBAh,
                colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
            ) else { return nil }
            baseLinear = CIImage(cgImage: materialized)
            exp0 = frames.first?.exposure ?? 0
            meta = job.metadata
            lens = job.lens

            cachedKey = key
            cachedLinear = baseLinear
            cachedExposure = exp0
            cachedMeta = meta
            cachedLens = lens
            cachedISO = job.iso
        }

        try Task.checkCancellation()
        var working = baseLinear
        if abs(d.exposure) > 0.001 {
            working = working.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: d.exposure])
        }
        if abs(d.contrast) > 0.001 {
            working = working.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1 + d.contrast * 0.35])
        }
        working = Developer.finish(working, d)

        let sdrBase: CIImage
        let hdrOut: CIImage
        if let peak = d.hdrPeak, let pair = Developer.naturalTone(working, exposure: exp0, peak: peak, highlights: d.highlights ?? 0) {
            sdrBase = pair.sdr
            hdrOut = pair.hdr
        } else {
            hdrOut = Developer.ctx.calculateHDRStats(for: working) ?? working
            sdrBase = Developer.toneMap(hdrOut)
        }
        var sdr = LookOps.apply(d.look, to: sdrBase, grain: d.grain)
        var hdr = (d.look == .natural && d.grain == 0) ? hdrOut : Developer.carryHeadroom(look: sdr, sdr: sdrBase, hdr: hdrOut, peak: d.hdrPeak)
        if d.watermarkEnabled {
            sdr = Developer.applyWatermark(to: sdr, meta: meta, lens: lens, settings: d)
            if d.hdr { hdr = Developer.applyWatermark(to: hdr, meta: meta, lens: lens, settings: d) }
        }

        try Task.checkCancellation()
        if d.hdr, let heifData = Developer.encode(sdr: sdr, hdr: hdr, meta: [:], quality: .compact),
           let hdrImg = HDRLoader.loadHDR(from: heifData) {
            return hdrImg
        }
        guard let cg = Developer.ctx.createCGImage(sdr, from: sdr.extent, format: .RGBA8, colorSpace: Developer.p3) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Review & Fast RAW Editor with Multi-Version Switcher + True HDR Preview

private enum EditTab: String, CaseIterable, Identifiable {
    case tone = "影调"
    case detail = "细节"
    case export = "输出设置"
    var id: String { rawValue }
}

// Reject horizontal movement before recognition so sliders retain their own tracking.
private struct AdjustmentPan: UIGestureRecognizerRepresentable {
    let action: (UIPanGestureRecognizer) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var list: UIScrollView?

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            list = nil
            var view = touch.view
            while let current = view {
                if let scroll = current as? UIScrollView,
                   scroll.contentSize.height + scroll.adjustedContentInset.top +
                   scroll.adjustedContentInset.bottom > scroll.bounds.height {
                    list = scroll
                    break
                }
                if current === gesture.view { break }
                view = current.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view?.window)
            guard abs(v.y) > abs(v.x) else { return false }
            // At the height limit the system list owns scrolling, except
            // when pulling down from its top. The handle always resizes.
            guard let list, list.isScrollEnabled else { return true }
            return v.y > 0 && list.contentOffset.y <= -list.adjustedContentInset.top + 0.5
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView else { return false }
            return other === scroll.panGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }
    func handleUIGestureRecognizerAction(_ gesture: UIPanGestureRecognizer, context: Context) {
        action(gesture)
    }
}

struct Review: View {
    let shot: Shot
    let initialURL: URL
    let onVersionsChanged: (URL) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var d = DevelopSettings()
    @State private var baseline = DevelopSettings()
    @State private var tab: EditTab = .tone
    @Environment(\.dismiss) private var dismiss
    @State private var original: UIImage?
    @State private var rendered: UIImage?
    @State private var before = false
    @State private var saving = false
    @State private var loading = true
    @State private var ready = false
    @State private var entered = false
    @State var collapsed = false
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var measuredHeight: CGFloat = 360
    @State private var toneRowHeight: CGFloat = 44
    @State private var dragStart: CGFloat?
    @State var listHeight: CGFloat?
    private static let compactHeight: CGFloat = 80
    @State private var message = ""
    @State private var savedURL: URL?
    @State private var savedSettings: DevelopSettings?
    @State private var isFront = false
    @State private var missingRecipe = false

    private var motion: Animation { .easeInOut(duration: reduceMotion ? 0.12 : 0.3) }

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            let full = geo.size.height + insets.top + insets.bottom
            // Leave room below the last visible slider for the display corners.
            let preferred = tab == .tone ? toneStop(rows: full >= 875 ? 5 : (full >= 800 ? 4 : 3)) : max(220, full * 0.38)
            let limit = min(measuredHeight, full / 2)
            let defaultHeight = min(limit, preferred)
            let requested = collapsed ? Self.compactHeight : (listHeight ?? defaultHeight)
            let panelHeight = min(limit, max(Self.compactHeight, requested))
            let progress = min(1, max(0, (140 - panelHeight) / (140 - Self.compactHeight)))
            // Equal side and bottom insets keep the floating glass concentric
            // with the display. The full height already includes the safe area.
            let panelInset: CGFloat = 12
            let width = max(0, geo.size.width - 2 * panelInset)
            let panelShape = ConcentricRectangle(uniformTopCorners: 28,
                                                  uniformBottomCorners: .concentric)
            ZStack(alignment: .bottom) {
                Color.black
                RAWPreview(image: (before ? original : rendered) ?? original, url: initialURL,
                           top: insets.top, bottom: min(panelHeight, defaultHeight) + panelInset + 8) {
                    floatingControls
                }
                .frame(width: geo.size.width, height: full)
                .opacity(entered ? 1 : 0)

                VStack(spacing: 8) {
                    if !message.isEmpty {
                        Text(message).font(.caption.weight(.medium))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .glassEffect(.regular, in: .capsule)
                    }
                    panel(progress: progress, height: panelHeight, limit: limit)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: width, height: panelHeight, alignment: .top)
                        .contentShape(panelShape)
                        .clipShape(panelShape)
                        .glassEffect(.regular.tint(.black.opacity(0.16)), in: panelShape)
                        .gesture(AdjustmentPan { pan in moveList(pan, from: panelHeight, preferred: defaultHeight, limit: limit) })
                        .onChange(of: tab) { _, _ in
                            scrollPosition.scrollTo(edge: .top)
                            withAnimation(motion) { listHeight = nil }
                        }
                }
                .padding(.bottom, panelInset)
                .offset(y: entered ? 0 : panelHeight + 80)
                .opacity(entered ? 1 : 0)
            }
            .frame(width: geo.size.width, height: full)
            .ignoresSafeArea(.container, edges: .vertical)
        }
        .background(Color.black.ignoresSafeArea())
        .tint(.yellow)
        .disabled(saving)
        .toolbar(.hidden, for: .navigationBar, .bottomBar)
        .persistentSystemOverlays(.hidden)
        .navigationBarBackButtonHidden()
        .task {
            guard !ready else { return }
            original = HDRLoader.cachedThumbnail(initialURL)
            let version = shot.versions.first { $0.url == initialURL }
            let recipe = version?.recipe ?? shot.recipe
            missingRecipe = recipe == nil
            isFront = recipe?.front ?? shot.baseStemName.contains("_front")
            baseline = recipe?.settings ?? DevelopSettings()
            d = baseline
            ready = true
            await Task.yield()
            withAnimation(motion) { entered = true }
            let image = await Task.detached(priority: .userInitiated) {
                HDRLoader.loadHDR(from: initialURL, maxSide: 2400)
            }.value
            if !Task.isCancelled, let image { original = image }
        }
        .task(id: ready ? d : nil) {
            guard ready else { return }
            loading = true
            message = ""
            let settings = d
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            let image = try? await Renderer.shared.render(shot, settings)
            guard !Task.isCancelled else { return }
            rendered = image
            if image == nil { message = "无法显影，请检查 DNG 与包围曝光副帧" }
            loading = false
        }
    }

    private var floatingControls: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").font(.headline)
            }
            .buttonBorderShape(.circle)
            .accessibilityLabel("返回照片")
            Spacer()
            if let savedURL, savedSettings == d {
                ShareLink(item: savedURL) { Label("分享新成片", systemImage: "square.and.arrow.up") }
            } else {
                Button("保存新版本") { save() }
                    .font(.subheadline.weight(.semibold))
                    .disabled(loading || rendered == nil || before)
                    .accessibilityIdentifier("saveCopy")
            }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .tint(.white)
        .disabled(saving)
        .padding(.horizontal, 16)
        .preferredColorScheme(.dark)
    }

    private func toggleList() {
        scrollPosition.scrollTo(edge: .top)
        withAnimation(motion) {
            collapsed.toggle()
            listHeight = nil
        }
    }

    private func toneStop(rows: Int) -> CGFloat {
        106 + CGFloat(rows) * (toneRowHeight + 6)
    }

    private func moveList(_ pan: UIPanGestureRecognizer, from visible: CGFloat, preferred: CGFloat, limit: CGFloat) {
        let window = pan.view?.window
        switch pan.state {
        case .began, .changed:
            let start = dragStart ?? visible
            let next = start - pan.translation(in: window).y
            var tx = Transaction(animation: nil)
            tx.disablesAnimations = true
            withTransaction(tx) {
                dragStart = start
                collapsed = false
                listHeight = min(limit, max(Self.compactHeight, next))
                if next > limit || start >= limit {
                    scrollPosition.scrollTo(y: max(0, next - limit))
                }
            }
        case .ended, .cancelled, .failed:
            let velocity = pan.state == .ended ? pan.velocity(in: window).y : 0
            let projected = (listHeight ?? visible) - min(260, max(-260, velocity * 0.16))
            let target: CGFloat
            if projected < 145 {
                target = Self.compactHeight
            } else if projected >= limit {
                target = limit
            } else if tab == .tone {
                let stops = (1...7).map { min(limit, toneStop(rows: $0)) } + [limit]
                target = stops.min { abs($0 - projected) < abs($1 - projected) } ?? preferred
            } else {
                target = abs(projected - preferred) < 28 ? preferred : min(limit, max(180, projected))
            }
            withAnimation(.timingCurve(0.2, 0.75, 0.28, 1, duration: reduceMotion ? 0.1 : 0.24)) {
                dragStart = nil
                if target < limit { scrollPosition.scrollTo(edge: .top) }
                collapsed = target == Self.compactHeight
                listHeight = collapsed ? nil : target
            }
        default: break
        }
    }

    private func panel(progress: CGFloat, height: CGFloat, limit: CGFloat) -> some View {
        VStack(spacing: 10) {
            HStack {
                Button(before ? "查看调整" : "查看原片") { before.toggle() }
                    .disabled(original == nil || rendered == nil)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("重置") { d = baseline; before = false }
            }
            .font(.subheadline.weight(.medium)).buttonStyle(.borderless)
            .frame(height: 40)
            .overlay {
                Capsule()
                    .fill(.white.opacity(0.56))
                    .frame(width: 42, height: 5)
                    .frame(width: 112, height: 48)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleList() }
                    .accessibilityElement()
                    .accessibilityLabel(collapsed ? "展开调节面板" : "收起调节面板")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { toggleList() }
                    .accessibilityAdjustableAction { direction in
                        withAnimation(motion) {
                            collapsed = direction == .decrement
                            listHeight = collapsed ? nil : limit
                        }
                    }
            }
            .offset(y: 7 * progress)
            VStack(spacing: 10) {
                Picker("分组", selection: $tab) {
                    ForEach(EditTab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                ScrollView {
                    VStack(spacing: tab == .tone ? 6 : 14) {
                        if missingRecipe {
                            Text("旧版 DNG 没有配方，按全幅默认参数冲洗。").font(.caption)
                        }
                        adjustments
                    }
                    .padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { content in
                        guard content > 0 else { return }
                        withAnimation(motion) { measuredHeight = content + 106 }
                    }
                }
                .accessibilityIdentifier("rawAdjustments")
                .scrollPosition($scrollPosition)
                .scrollDisabled(height < limit || measuredHeight <= limit || dragStart != nil)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: max(1, height - 106))
            }
            .opacity(min(1, (1 - progress) * 2))
            .allowsHitTesting(!collapsed)
            .accessibilityHidden(collapsed)
        }
        .padding(.horizontal, 18).padding(.vertical, 7)
    }

    private func optionalTone(_ value: Binding<Float?>) -> Binding<Float> {
        Binding(get: { value.wrappedValue ?? 0 }, set: { value.wrappedValue = $0 })
    }

    private func toneRow(_ title: String, _ value: Binding<Float>,
                         range: ClosedRange<Float> = -1...1, ev: Bool = true) -> some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(ev ? String(format: "%+.2f EV", value.wrappedValue) :
                     String(format: "%+.0f", value.wrappedValue * 100))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.frame(minWidth: 74, alignment: .leading)
            Button { value.wrappedValue = max(range.lowerBound, value.wrappedValue - 0.01) } label: {
                Image(systemName: "minus").frame(width: 34, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("降低" + title)
            Slider(value: value, in: range, step: 0.01).accessibilityLabel(title)
            Button { value.wrappedValue = min(range.upperBound, value.wrappedValue + 0.01) } label: {
                Image(systemName: "plus").frame(width: 34, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("提高" + title)
        }.buttonStyle(.borderless)
    }

    @ViewBuilder private var adjustments: some View {
        switch tab {
        case .tone:
            toneRow("曝光", $d.exposure, range: -3...3)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { toneRowHeight = $0 }
            toneRow("高光", optionalTone($d.highlightEV))
            toneRow("阴影", optionalTone($d.shadowEV))
            toneRow("白色色阶", optionalTone($d.whiteEV))
            toneRow("黑色色阶", optionalTone($d.blackEV))
            toneRow("对比度", $d.contrast, ev: false)
            toneRow("饱和度", $d.saturation, range: 0...2, ev: false)
            HStack {
                Text("影像风格").font(.subheadline)
                Spacer()
                Picker("影像风格", selection: $d.look) {
                    ForEach(Look.choices) { Text($0.label).tag($0) }
                }
                .labelsHidden()
            }
        case .detail:
            HighlightControls(settings: $d, front: isFront, includeDefringe: false)
            Toggle("自适应降噪与高光保护", isOn: $d.adaptive).font(.subheadline)
            PLSliderRow(title: "明度降噪", value: $d.luminanceNR, range: 0...1, step: 0.01, format: { "\(Int(($0 * 100).rounded()))" })
            PLSliderRow(title: "色彩降噪", value: $d.colorNR, range: 0...1, step: 0.01, format: { "\(Int(($0 * 100).rounded()))" })
            PLSliderRow(title: "锐化", value: $d.sharpness, range: 0...1, step: 0.01, format: { "\(Int(($0 * 100).rounded()))" })
            Toggle("自动去色边", isOn: Binding(get: { d.defringe ?? false }, set: { d.defringe = $0 })).font(.subheadline)
            PLSliderRow(title: "颗粒", value: $d.grain, range: 0...1, step: 0.01, format: { "\(Int(($0 * 100).rounded()))" })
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
            Toggle("输出 HDR（实时 EDR 预览）", isOn: $d.hdr).font(.subheadline)
            if d.hdr { HDRControl(settings: $d) }
            Divider().opacity(0.25)
            Toggle("添加照片水印", isOn: Binding(get: { d.watermarkEnabled }, set: { d.watermark = $0 })).font(.subheadline)
            if d.watermarkEnabled {
                HStack {
                    Text("水印风格").font(.subheadline)
                    Spacer()
                    Picker("水印风格", selection: Binding(get: { d.watermarkStyle ?? .overlay }, set: { d.watermarkStyle = $0 })) {
                        ForEach(WatermarkStyle.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }
                HStack {
                    Text("水印位置").font(.subheadline)
                    Spacer()
                    Picker("水印位置", selection: Binding(get: { d.watermarkPosition ?? .split }, set: { d.watermarkPosition = $0 })) {
                        ForEach(WatermarkPosition.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }
                HStack {
                    Text("水印字体").font(.subheadline)
                    Spacer()
                    Picker("水印字体", selection: Binding(get: { d.watermarkFont ?? .sans }, set: { d.watermarkFont = $0 })) {
                        ForEach(WatermarkFont.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }
                PLSliderRow(
                    title: "字号大小",
                    value: Binding(get: { d.watermarkScale ?? 1.0 }, set: { d.watermarkScale = $0 }),
                    range: 0.7...1.5,
                    step: 0.01,
                    format: { "\(Int(($0 * 100).rounded()))%" }
                )
                Toggle("显示机型", isOn: Binding(get: { d.watermarkShowDevice ?? true }, set: { d.watermarkShowDevice = $0 })).font(.subheadline)
                Toggle("显示 EXIF 参数", isOn: Binding(get: { d.watermarkShowExif ?? true }, set: { d.watermarkShowExif = $0 })).font(.subheadline)
                Toggle("显示拍摄时间", isOn: Binding(get: { d.watermarkShowDate ?? false }, set: { d.watermarkShowDate = $0 })).font(.subheadline)
            }
            Divider().opacity(0.25)
            Toggle("保存新版本时也存入系统相册", isOn: $d.saveToPhotos).font(.subheadline)
        }
    }

    func save() {
        saving = true
        message = "正在导出全分辨率新版本…"
        var settings = d
        #if DEBUG
        if ProcessInfo.processInfo.environment["PL_TEST_LOCAL"] == "1" { settings.saveToPhotos = false }
        #endif
        settings.saveDNG = false
        settings.keepApplePhoto = false
        let base = shot.baseStemName
        Task {
            let (newURL, res) = await Task.detached(priority: .userInitiated) { [shot, settings] in
                guard let job = try? shot.job(settings) else {
                    return (nil as URL?, Developer.Result(thumb: nil, message: "读取 DNG 失败"))
                }
                return await Developer.processVersion(job, baseStem: base)
            }.value
            message = res.message
            saving = false
            if let newURL {
                savedURL = newURL
                savedSettings = d
                onVersionsChanged(newURL)
            }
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
        }
        .accessibilityIdentifier("heifQuality")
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
                    .buttonStyle(.borderless)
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
