import SwiftUI
import ImageIO

struct ReviewScreenshots: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        if let review = store.activeReview {
            let images = review.evidence.filter { store.selectedProposalID == nil || $0.proposalID == store.selectedProposalID }
            let selected = images.first { $0.id == store.selectedReviewEvidenceID } ?? images.first
            if images.isEmpty {
                ContentUnavailableView("No screenshots", systemImage: "photo", description: Text("Screenshots attached to this review appear here."))
            } else {
                HSplitView {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(images) { item in
                                EvidenceThumbnail(library: store.reviewLibrary, reviewID: review.id, evidence: item,
                                                  state: store.reviewValidation?.evidenceStatus[item.id]) { store.selectedReviewEvidenceID = item.id }
                                    .padding(8)
                                    .background(item.id == selected?.id ? Color(reviewHex: palette.accent).opacity(0.15) : .clear)
                            }
                        }.padding(8)
                    }.scrollIndicators(.visible).frame(minWidth: 200, idealWidth: 220, maxWidth: 300)
                    if let selected {
                        EvidenceZoomViewer(library: store.reviewLibrary, reviewID: review.id, evidence: selected,
                                           state: store.reviewValidation?.evidenceStatus[selected.id])
                            .id(selected.id + (selected.purgedAt ?? ""))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }
}

struct EvidenceThumbnail: View {
    let library: ReviewLibrary
    let reviewID: String
    let evidence: ReviewEvidence
    let state: String?
    let onSelect: () -> Void
    @State private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: onSelect) {
                Group {
                    if evidence.purgedAt != nil { Text("Image purged").foregroundStyle(.secondary) }
                    else if let image { Image(nsImage: image).resizable().scaledToFit() }
                    else { Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity) }
                }.frame(width: 170, height: 92)
            }.buttonStyle(.plain).disabled(evidence.purgedAt != nil).accessibilityLabel("View screenshot: \(evidence.caption)")
            Text(evidence.caption).lineLimit(2).help(evidence.caption)
            if evidence.purgedAt != nil { Text("Purged · caption retained").foregroundStyle(.secondary) }
            else if state == "stale_or_missing" { Text("Outdated or missing").foregroundStyle(.orange) }
        }.font(.system(size: 10)).frame(width: 170, alignment: .leading)
            .task(id: evidence.digest + (evidence.purgedAt ?? "")) {
                guard evidence.purgedAt == nil else { image = nil; return }
                do {
                    let source = try await library.evidenceURL(reviewID, evidenceID: evidence.id)
                    let data = await Task.detached(priority: .utility) { () -> Data? in
                        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
                              let thumbnail = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                                                               kCGImageSourceThumbnailMaxPixelSize: 680,
                                                                                                               kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
                        let result = NSMutableData()
                        guard let destination = CGImageDestinationCreateWithData(result, "public.png" as CFString, 1, nil) else { return nil }
                        CGImageDestinationAddImage(destination, thumbnail, nil)
                        return CGImageDestinationFinalize(destination) ? result as Data : nil
                    }.value
                    if !Task.isCancelled, let data { image = NSImage(data: data) }
                } catch { if !Task.isCancelled { image = nil } }
            }
            .onDisappear { image = nil }
    }
}

struct EvidenceZoomViewer: View {
    let library: ReviewLibrary
    let reviewID: String
    let evidence: ReviewEvidence
    let state: String?
    @Environment(\.displayScale) private var displayScale
    @State private var image: NSImage?
    @State private var loadError: String?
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
                Button("Fit") { zoom = nil }.help("Fit screenshot to the viewer")
                Button("100%") { zoom = 1 }.help("Show actual pixels")
                Spacer()
                Text("\(evidence.scope == "combined" ? "Combined workspace" : "Proposal") · \(evidence.phase)").foregroundStyle(.secondary)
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
                    } else if evidence.purgedAt != nil {
                        ContentUnavailableView("Image purged", systemImage: "photo", description: Text("Its caption is retained below."))
                    } else if let loadError {
                        ContentUnavailableView("Image unavailable", systemImage: "photo", description: Text(loadError))
                    } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                }.onAppear { viewport = geometry.size }.onChange(of: geometry.size) { viewport = geometry.size }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(evidence.caption).textSelection(.enabled)
                    if state == "stale_or_missing" { Text("Outdated or missing").foregroundStyle(.orange) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }.frame(height: 90).font(.system(size: 12)).scrollIndicators(.visible)
        }
        .task(id: evidence.id + (evidence.purgedAt ?? "")) {
            image = nil; loadError = nil; zoom = nil
            guard evidence.purgedAt == nil else { return }
            do {
                let source = try await library.evidenceURL(reviewID, evidenceID: evidence.id)
                let data = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: source, options: .mappedIfSafe) }.value
                guard !Task.isCancelled else { return }
                image = NSImage(data: data)
                if image == nil { loadError = "The imported image could not be decoded." }
            } catch { if !Task.isCancelled { loadError = error.localizedDescription } }
        }
        .onDisappear { image = nil }
    }
}
