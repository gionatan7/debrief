import SwiftUI
import AppKit
import ImageIO
import WebKit
import DebriefControl

struct ImageContent: Equatable, Encodable, Sendable {
    static let maximumBytes = 20 * 1024 * 1024
    let data: Data
    let digest: String
    let width: Int
    let height: Int
    let frames: Int

    static func supports(_ path: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "ico", "icns"].contains((path as NSString).pathExtension.lowercased())
    }

    init?(data: Data) {
        guard !data.isEmpty, data.count <= Self.maximumBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 16384, height <= 16384, width * height <= 16_777_216 else { return nil }
        self.data = data; self.width = width; self.height = height
        digest = ControlPaths.digest(data)
        frames = CGImageSourceGetCount(source)
    }
}

struct ImageComparison: Equatable, Encodable, Sendable {
    var original: ImageContent?
    var modified: ImageContent?
    var bytes: Int { (original?.data.count ?? 0) + (modified?.data.count ?? 0) }
}

extension DiffDocument {
    var supportsSVGPreview: Bool {
        notice == nil && (path as NSString).pathExtension.lowercased() == "svg"
            && (!original.isEmpty || !modified.isEmpty)
    }

    func showsImagePreview(svgPreview: Bool) -> Bool {
        images != nil || (svgPreview && supportsSVGPreview)
    }
}

struct SVGPreviewToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) { Image(systemName: "photo") }
            .toggleStyle(IconToggleStyle())
            .help(isOn ? "Show SVG source diff" : "Preview SVG image")
            .accessibilityLabel("Preview SVG image")
            .accessibilityIdentifier("preview-svg")
    }
}

struct ImageFilePreview: View {
    let document: DiffDocument
    @Binding var unified: Bool

    var body: some View {
        RepositoryImagePreview(document: document, unified: $unified)
            .id([document.path, document.images?.original?.digest ?? document.original,
                 document.images?.modified?.digest ?? document.modified])
    }
}

@MainActor
enum SVGPreviewRenderer {
    static func frames(before: String, after: String) async -> (before: CGImage?, after: CGImage?) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        let same = before == after
        let arguments = ["before": Data(before.utf8).base64EncodedString(),
                         "after": same ? "" : Data(after.utf8).base64EncodedString()]
        // Render SVGs as images in a blank page so their scripts and external references stay inactive.
        let result = try? await view.callAsyncJavaScript("""
            const policy = document.createElement('meta');
            policy.httpEquiv = 'Content-Security-Policy';
            policy.content = "default-src 'none'; img-src data:";
            document.head.append(policy);

            async function render(data) {
                if (!data) return "";
                try {
                    const image = new Image();
                    image.src = 'data:image/svg+xml;base64,' + data;
                    await image.decode();
                    const width = image.naturalWidth;
                    const height = image.naturalHeight;
                    if (!width || !height || width > 16384 || height > 16384 || width * height > 16777216) return "";
                    const canvas = document.createElement('canvas');
                    canvas.width = width;
                    canvas.height = height;
                    canvas.getContext('2d').drawImage(image, 0, 0);
                    return canvas.toDataURL('image/png').split(',')[1] ?? "";
                } catch {
                    return "";
                }
            }

            return [await render(before), await render(after)];
            """, arguments: arguments, in: nil, contentWorld: .defaultClient)
        guard !Task.isCancelled, let encoded = result as? [String], encoded.count == 2 else { return (nil, nil) }
        return await Task.detached(priority: .userInitiated) {
            func decode(_ value: String) -> CGImage? {
                guard !value.isEmpty, let data = Data(base64Encoded: value),
                      let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }
            let original = decode(encoded[0])
            return (original, same ? original : decode(encoded[1]))
        }.value
    }
}

private extension ImageContent {
    nonisolated func firstFrame() -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}

private enum ImageZoom: Int, CaseIterable {
    case one, oneAndHalf, two, twoAndHalf, four, fit, custom

    var title: String {
        switch self {
        case .one: "1×"
        case .oneAndHalf: "1.5×"
        case .two: "2×"
        case .twoAndHalf: "2.5×"
        case .four: "4×"
        case .fit: "Fit"
        case .custom: "Custom"
        }
    }

    func scale(fit: CGFloat, custom: CGFloat?) -> CGFloat {
        switch self {
        case .one: 1
        case .oneAndHalf: 1.5
        case .two: 2
        case .twoAndHalf: 2.5
        case .four: 4
        case .fit: fit
        case .custom: custom ?? fit
        }
    }
}

private enum ImageSide: String, CaseIterable {
    case before = "Before", after = "After"
}

private struct ImagePose {
    var zoom: ImageZoom = .fit
    var custom: CGFloat?
    // Measured in image points at 1×.
    var pan = CGSize.zero
}

struct ImageViewport {
    let size: CGSize
    let imageSize: CGSize
    let scale: CGFloat

    static func fit(size: CGSize, imageSize: CGSize) -> CGFloat {
        min(16, max(0.01, min(size.width / imageSize.width, size.height / imageSize.height)))
    }

    func clampedPan(_ pan: CGSize) -> CGSize {
        let limitX = max(0, (imageSize.width - size.width / scale) / 2)
        let limitY = max(0, (imageSize.height - size.height / scale) / 2)
        return CGSize(width: min(limitX, max(-limitX, pan.width)), height: min(limitY, max(-limitY, pan.height)))
    }

    func imageRect(pan: CGSize) -> CGRect {
        let pan = clampedPan(pan)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(x: (size.width - width) / 2 + pan.width * scale,
                      y: (size.height - height) / 2 + pan.height * scale,
                      width: width, height: height)
    }

    func panRetaining(_ point: CGPoint, pan: CGSize, at newScale: CGFloat) -> CGSize {
        let pan = clampedPan(pan)
        let adjustment = 1 / newScale - 1 / scale
        let next = Self(size: size, imageSize: imageSize, scale: newScale)
        return next.clampedPan(CGSize(width: pan.width + (point.x - size.width / 2) * adjustment,
                                      height: pan.height + (point.y - size.height / 2) * adjustment))
    }
}

private struct RepositoryImagePreview: View {
    let document: DiffDocument
    @Binding var unified: Bool

    private var before: ImageContent? { document.images?.original }
    private var after: ImageContent? { document.images?.modified }

    private enum Layout: String, CaseIterable { case columns = "Columns", rows = "Rows" }

    @AppStorage("imagePreviewLayout") private var layout: Layout = .columns
    @Environment(\.displayScale) private var displayScale
    @Environment(\.reviewPalette) private var palette
    @State private var frames: (before: CGImage?, after: CGImage?)?
    @State private var fraction = 0.5
    @State private var focus: ImageSide = .after
    @State private var linkOverride: Bool?
    @State private var poses = [ImageSide: ImagePose]()
    @State private var fits = [ImageSide: CGFloat]()

    private let captionHeight: CGFloat = 26
    private var paired: Bool { frames?.before != nil && frames?.after != nil }
    private var selectedSide: ImageSide { frames?.after == nil ? .before : paired ? focus : .after }
    private var linked: Bool {
        guard let original = frames?.before, let modified = frames?.after else { return false }
        return linkOverride ?? (original.width == modified.width && original.height == modified.height)
    }

    private func pose(_ side: ImageSide) -> ImagePose { poses[side] ?? ImagePose() }

    private func updatePose(_ side: ImageSide, _ modify: (inout ImagePose) -> Void) {
        var state = pose(side)
        modify(&state)
        poses[side] = state
        if linked { poses[side == .before ? .after : .before] = state }
    }

    var body: some View {
        Group {
            if let frames {
                if frames.before != nil || frames.after != nil {
                    VStack(spacing: 0) {
                        toolbar
                        Divider()
                        viewer(original: frames.before, modified: frames.after)
                    }
                } else {
                    ContentUnavailableView("Image preview unavailable", systemImage: "photo")
                }
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Loading image previews")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            let decoded: (before: CGImage?, after: CGImage?)
            if document.supportsSVGPreview {
                decoded = await SVGPreviewRenderer.frames(before: document.original, after: document.modified)
            } else {
                decoded = await Task.detached(priority: .userInitiated) { [before, after] in
                    let original = before?.firstFrame()
                    let modified = before?.digest == after?.digest ? original : after?.firstFrame()
                    return (original, modified)
                }.value
            }
            if !Task.isCancelled { frames = decoded }
        }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                layoutControls
                Spacer(minLength: 0)
                zoomControls
                if paired && unified { revealControls }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    layoutControls
                    if paired && unified { revealControls }
                }
                zoomControls
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    @ViewBuilder private var layoutControls: some View {
        if paired {
            HStack(spacing: 8) {
                DiffLayoutPicker(unified: $unified)
                if !unified {
                    ToolbarSegments(selection: $layout, options: Layout.allCases, name: "Split orientation", title: \.rawValue)
                        .frame(width: 121)
                }
                Toggle(isOn: Binding(get: { linked }, set: { value in
                    if value {
                        let source = pose(focus)
                        poses[.before] = source
                        poses[.after] = source
                    }
                    linkOverride = value
                })) {
                    Label("Link zoom and pan", systemImage: "link").labelStyle(.iconOnly)
                }
                .toggleStyle(.switch).controlSize(.small)
                .accessibilityLabel("Link zoom and pan")
                .help("Keep Before and After at the same zoom and pan position")
            }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            if paired && !linked {
                ToolbarSegments(selection: $focus, options: ImageSide.allCases, name: "Zoom target", title: \.rawValue)
                    .frame(width: 112)
            }
            zoomControl
        }
    }

    private var zoomControl: some View {
        let side = selectedSide
        let state = pose(side)
        let zoom = state.zoom
        let fit = fits[side] ?? 1
        let formattedScale = Double(zoom.scale(fit: fit, custom: state.custom)).formatted(.number.precision(.fractionLength(0...2)))
        let zoomPosition = Binding(get: { Double(pose(side).zoom.rawValue) }, set: { value in
            guard let selection = ImageZoom(rawValue: Int(value.rounded())) else { return }
            updatePose(side) { state in
                if selection == .custom, state.custom == nil { state.custom = state.zoom.scale(fit: fit, custom: nil) }
                if selection == .fit { state.pan = .zero }
                state.zoom = selection
            }
        })
        return HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(spacing: 1) {
                Slider(value: zoomPosition, in: 0...Double(ImageZoom.custom.rawValue), step: 1) { Text("Image zoom") }
                    .labelsHidden().controlSize(.small)
                    .padding(.horizontal, 10)
                    .accessibilityValue(zoom == .custom ? "Custom, \(formattedScale) times" : zoom.title)
                    .help(zoom == .custom ? "Custom zoom · \(formattedScale)×" : "Image zoom")
                HStack(spacing: 0) {
                    ForEach(ImageZoom.allCases, id: \.self) { stop in
                        Text(stop.title).font(.system(size: 10, weight: stop == zoom ? .semibold : .regular))
                            .foregroundStyle(stop == zoom ? Color(reviewHex: palette.accent) : .secondary)
                            .lineLimit(1).minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                }.accessibilityHidden(true)
            }
            .frame(width: 252)
        }
    }

    private var revealControls: some View {
        HStack(spacing: 4) {
            Button("A") { fraction = 1; focus = .before }
                .buttonStyle(ToolbarCommandStyle(selected: fraction == 1))
                .accessibilityLabel("Show only A, Before")
                .accessibilityAddTraits(fraction == 1 ? .isSelected : [])
                .help("Show only A · Before")
            Button("B") { fraction = 0; focus = .after }
                .buttonStyle(ToolbarCommandStyle(selected: fraction == 0))
                .accessibilityLabel("Show only B, After")
                .accessibilityAddTraits(fraction == 0 ? .isSelected : [])
                .help("Show only B · After")
            Slider(value: $fraction, in: 0...1) { Text("Image reveal") }
                .labelsHidden().controlSize(.small).frame(width: 88)
                .accessibilityValue("\(Int((fraction * 100).rounded()))% Before")
                .help("Move the divider between Before and After")
        }
    }

    private func viewer(original: CGImage?, modified: CGImage?) -> some View {
        GeometryReader { geometry in
            let split = paired && !unified
            let columns = split && layout == .columns
            let rows = split && layout == .rows
            let paneWidth = max(1, columns ? (geometry.size.width - 1) / 2 : geometry.size.width)
            let paneHeight = max(1, rows ? (geometry.size.height - 1) / 2 : geometry.size.height)
            let viewport = CGSize(width: paneWidth, height: max(1, paneHeight - captionHeight))
            let extent = CGSize(width: CGFloat(max(original?.width ?? 0, modified?.width ?? 0)) / displayScale,
                                height: CGFloat(max(original?.height ?? 0, modified?.height ?? 0)) / displayScale)
            let originalSize = linked ? extent : original.map(imageSize) ?? extent
            let modifiedSize = linked ? extent : modified.map(imageSize) ?? extent
            let beforeFit = ImageViewport.fit(size: viewport, imageSize: originalSize)
            let afterFit = ImageViewport.fit(size: viewport, imageSize: modifiedSize)
            let beforePose = pose(.before)
            let afterPose = pose(.after)
            let beforeProjection = ImageViewport(size: viewport, imageSize: originalSize,
                                                 scale: beforePose.zoom.scale(fit: beforeFit, custom: beforePose.custom))
            let afterProjection = ImageViewport(size: viewport, imageSize: modifiedSize,
                                                scale: afterPose.zoom.scale(fit: afterFit, custom: afterPose.custom))
            Group {
                if split {
                    let stack = columns ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                    stack {
                        pane(original, side: .before, projection: beforeProjection)
                        Rectangle().fill(Color(reviewHex: palette.border))
                            .frame(width: columns ? 1 : paneWidth, height: columns ? paneHeight : 1)
                        pane(modified, side: .after, projection: afterProjection)
                    }
                } else if let original, let modified {
                    VStack(spacing: 0) {
                        HStack(spacing: 1) {
                            caption(.before, image: original, marker: "A")
                            caption(.after, image: modified, marker: "B")
                        }
                        surface(original, beforeProjection: beforeProjection, modified, afterProjection: afterProjection)
                    }
                } else {
                    if let original { pane(original, side: .before, projection: beforeProjection) }
                    else { pane(modified, side: .after, projection: afterProjection) }
                }
            }
            .onChange(of: [ImageSide.before: beforeFit, .after: afterFit], initial: true) { _, value in fits = value }
        }
    }

    private func imageSize(_ image: CGImage) -> CGSize {
        CGSize(width: CGFloat(image.width) / displayScale, height: CGFloat(image.height) / displayScale)
    }

    private func pane(_ image: CGImage?, side: ImageSide, projection: ImageViewport) -> some View {
        VStack(spacing: 0) {
            caption(side, image: image)
            surface(side == .before ? image : nil, beforeProjection: projection,
                    side == .after ? image : nil, afterProjection: projection, side: side)
        }
        .frame(width: projection.size.width)
    }

    private func caption(_ side: ImageSide, image: CGImage?, marker: String? = nil) -> some View {
        let title = marker.map { "\($0) · \(side.rawValue)" } ?? side.rawValue
        let source = side == .before ? document.originalLabel : document.modifiedLabel
        let frameCount = (side == .before ? before : after)?.frames ?? 1
        let foreground = Color(reviewHex: palette.foreground)
        return HStack(spacing: 8) {
            Text(title).fontWeight(.semibold)
            if let image {
                Text(verbatim: "\(image.width) × \(image.height) px")
                    .monospacedDigit().foregroundStyle(foreground.opacity(0.82))
                    .fixedSize(horizontal: true, vertical: false)
            }
            if frameCount > 1 {
                Text("First frame").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11)).lineLimit(1).foregroundStyle(foreground)
        .accessibilityElement(children: .combine)
        .accessibilityHint(source)
        .padding(.horizontal, 12).frame(height: captionHeight)
        .background(Color(reviewHex: palette.panel))
        .help(source)
    }

    private func surface(_ original: CGImage?, beforeProjection: ImageViewport,
                         _ modified: CGImage?, afterProjection: ImageViewport, side: ImageSide? = nil) -> some View {
        let size = beforeProjection.size
        let beforeRect = beforeProjection.imageRect(pan: pose(.before).pan)
        let afterRect = afterProjection.imageRect(pan: pose(.after).pan)
        let beforeScale = beforeProjection.scale / displayScale
        let afterScale = afterProjection.scale / displayScale
        let divider = side == nil ? size.width * CGFloat(fraction) : nil
        let handleInset = min(14, size.width / 2)
        let handle = divider.map { min(max($0, handleInset), size.width - handleInset) }
        return ZStack(alignment: .topLeading) {
            Canvas { graphics, size in
                func draw(_ frame: CGImage?, origin: CGPoint, scale: CGFloat, in region: CGRect) {
                    guard let frame else { return }
                    var clipped = graphics
                    clipped.clip(to: Path(region))
                    let frameSize = CGSize(width: CGFloat(frame.width) * scale, height: CGFloat(frame.height) * scale)
                    clipped.draw(Image(decorative: frame, scale: 1), in: CGRect(origin: origin, size: frameSize))
                }
                let split = divider ?? (side == .after ? 0 : size.width)
                // Independent clips preserve transparency in each revision.
                draw(original, origin: beforeRect.origin, scale: beforeScale,
                     in: CGRect(x: 0, y: 0, width: split, height: size.height))
                draw(modified, origin: afterRect.origin, scale: afterScale,
                     in: CGRect(x: split, y: 0, width: size.width - split, height: size.height))
            }
            if let divider, let handle {
                Rectangle().fill(.white).frame(width: 2, height: size.height)
                    .shadow(color: .black.opacity(0.65), radius: 2)
                    .position(x: divider, y: size.height / 2)
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 28, height: 24).background(.regularMaterial, in: Capsule())
                    .position(x: handle, y: size.height / 2)
            }
            ImageCanvasInput(handle: handle, sideAt: { point in
                side ?? (point.x < (divider ?? size.width) ? .before : .after)
            }, onFocus: { focus = $0 }, onPan: { target, delta in
                let projection = target == .before ? beforeProjection : afterProjection
                updatePose(target) { state in
                    let previous = projection.clampedPan(state.pan)
                    state.pan = projection.clampedPan(CGSize(width: previous.width + delta.width / projection.scale,
                                                             height: previous.height + delta.height / projection.scale))
                }
            }, onReveal: { location in
                fraction = min(1, max(0, Double(location / size.width)))
            }, onZoom: { target, multiplier, point in
                focus = target
                let projection = target == .before ? beforeProjection : afterProjection
                let fit = ImageViewport.fit(size: size, imageSize: projection.imageSize)
                updatePose(target) { state in
                    let current = ImageViewport(size: size, imageSize: projection.imageSize,
                                                 scale: state.zoom.scale(fit: fit, custom: state.custom))
                    let scale = min(16, max(0.01, current.scale * multiplier))
                    state.pan = current.panRetaining(point, pan: state.pan, at: scale)
                    state.custom = scale
                    state.zoom = .custom
                }
            }).accessibilityHidden(true)
        }
        .frame(width: size.width, height: size.height).clipped()
    }
}

/// Gesture handling is scoped to the image canvas. The toolbar sliders remain native SwiftUI controls.
private struct ImageCanvasInput: NSViewRepresentable {
    let handle: CGFloat?
    let sideAt: (CGPoint) -> ImageSide
    let onFocus: (ImageSide) -> Void
    let onPan: (ImageSide, CGSize) -> Void
    let onReveal: (CGFloat) -> Void
    let onZoom: (ImageSide, CGFloat, CGPoint) -> Void

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.controls = self
    }

    final class InputView: NSView {
        var controls: ImageCanvasInput?
        private var previousPoint: CGPoint?
        private var panningSide: ImageSide?
        override var isFlipped: Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            guard let controls else { return }
            let point = convert(event.locationInWindow, from: nil)
            previousPoint = point
            if let handle = controls.handle, abs(handle - point.x) <= 14 {
                panningSide = nil
            } else {
                let side = controls.sideAt(point)
                panningSide = side
                controls.onFocus(side)
                NSCursor.closedHand.set()
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let controls, let previousPoint else { return }
            let point = convert(event.locationInWindow, from: nil)
            if let side = panningSide {
                controls.onPan(side, CGSize(width: point.x - previousPoint.x, height: point.y - previousPoint.y))
            } else {
                controls.onReveal(point.x)
            }
            self.previousPoint = point
        }

        override func mouseUp(with event: NSEvent) {
            previousPoint = nil
            panningSide = nil
            NSCursor.openHand.set()
        }

        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
                  event.scrollingDeltaY != 0 else { return }
            let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 0.008 : 0.15
            let change = min(0.65, max(-0.65, event.scrollingDeltaY * sensitivity))
            zoom(exp(change), event: event)
        }

        override func magnify(with event: NSEvent) {
            zoom(max(0.1, 1 + event.magnification), event: event)
        }

        private func zoom(_ multiplier: CGFloat, event: NSEvent) {
            guard let controls else { return }
            let point = convert(event.locationInWindow, from: nil)
            controls.onZoom(controls.sideAt(point), multiplier, point)
        }
    }
}

private struct ImageZoomControls: View {
    @Binding var zoom: CGFloat?
    let fit: CGFloat
    let scale: CGFloat

    var body: some View {
        HStack(spacing: 5) {
            Button { zoom = max(0.01, (zoom ?? fit) / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Zoom out").accessibilityLabel("Zoom out")
            Text("\(Int(scale * 100))%").monospacedDigit().frame(minWidth: 35)
                .accessibilityLabel("Zoom \(Int(scale * 100)) percent")
            Button { zoom = min(16, (zoom ?? fit) * 1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Zoom in").accessibilityLabel("Zoom in")
            Button("Fit") { zoom = nil }
            Button("100%") { zoom = 1 }.help("Show actual pixels")
        }.buttonStyle(ToolbarCommandStyle()).font(.system(size: 12)).fixedSize()
    }
}

/// Native zoom surface for single repository images and review evidence.
struct ZoomableImage: View {
    let data: Data
    let identity: String
    var label: String? = nil
    @Environment(\.displayScale) private var displayScale
    @State private var image: NSImage?
    @State private var zoom: CGFloat?
    @State private var viewport = CGSize.zero
    @GestureState private var gestureScale: CGFloat = 1

    var body: some View {
        let size = image.map { CGSize(width: $0.size.width / displayScale, height: $0.size.height / displayScale) } ?? CGSize(width: 1, height: 1)
        let fit = viewport.width > 0 && viewport.height > 0 ? min(viewport.width / size.width, viewport.height / size.height) : 1
        let scale = min(16, max(0.01, (zoom ?? fit) * gestureScale))
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ImageZoomControls(zoom: $zoom, fit: fit, scale: scale)
                Spacer()
                if let label { Text(label).foregroundStyle(.secondary) }
            }.font(.system(size: 12)).padding(12).disabled(image == nil)
            Divider()
            GeometryReader { geometry in
                Group {
                    if let image {
                        ScrollView([.horizontal, .vertical]) {
                            Image(nsImage: image).resizable().interpolation(.high)
                                .frame(width: size.width * scale, height: size.height * scale)
                                .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                        }.scrollIndicators(.visible)
                            .gesture(MagnifyGesture().updating($gestureScale) { value, current, _ in current = value.magnification }
                                .onEnded { value in zoom = min(16, max(0.01, (zoom ?? fit) * value.magnification)) })
                            .onTapGesture(count: 2) { zoom = zoom == nil ? 1 : nil }
                    } else { ContentUnavailableView("Image unavailable", systemImage: "photo") }
                }.onAppear { viewport = geometry.size }.onChange(of: geometry.size) { viewport = geometry.size }
            }
        }
        .task(id: identity) { image = NSImage(data: data); zoom = nil }
        .onDisappear { image = nil }
    }
}
