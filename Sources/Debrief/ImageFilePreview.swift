import SwiftUI
import ImageIO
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

struct ImageFilePreview: View {
    let document: DiffDocument
    @State private var side = "after"

    var body: some View {
        let images = document.images
        let selected = side == "before" ? images?.original : images?.modified
        VStack(spacing: 0) {
            HStack {
                ToolbarSegments(selection: $side, options: ["before", "after"], name: "Image version") {
                    $0 == "before" ? document.originalLabel : document.modifiedLabel
                }
                .frame(maxWidth: 300)
                Spacer()
                if let selected { Text("\(selected.width) × \(selected.height)\(selected.frames > 1 ? " · First frame" : "")").foregroundStyle(.secondary) }
            }.font(.system(size: 12)).padding(12)
            Divider()
            if let selected {
                ZoomableImage(data: selected.data, identity: selected.digest).id(selected.digest)
            } else {
                ContentUnavailableView("No image on this side", systemImage: "photo")
            }
        }
        .onChange(of: document.path, initial: true) { side = images?.modified != nil ? "after" : "before" }
        .onChange(of: document.images?.modified?.digest) {
            if images?.modified == nil, images?.original != nil { side = "before" }
            else if images?.original == nil, images?.modified != nil { side = "after" }
        }
    }
}

/// Shared native zoom surface for selected repository images and review evidence.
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
                Button { zoom = max(0.01, (zoom ?? fit) / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }
                    .help("Zoom out").accessibilityLabel("Zoom out")
                Text("\(Int(scale * 100))%").monospacedDigit().frame(width: 55)
                Button { zoom = min(16, (zoom ?? fit) * 1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                    .help("Zoom in").accessibilityLabel("Zoom in")
                Button("Fit") { zoom = nil }
                Button("100%") { zoom = 1 }.help("Show actual pixels")
                Spacer()
                if let label { Text(label).foregroundStyle(.secondary) }
            }.buttonStyle(ToolbarCommandStyle()).font(.system(size: 12)).padding(12).disabled(image == nil)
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
