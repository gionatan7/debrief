import SwiftUI
import ImageIO

struct ReviewScreenshots: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        let images = store.visibleReviewEvidence
        let index = images.firstIndex { $0.id == store.selectedReviewEvidenceID } ?? 0
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Screenshots").font(.headline)
                if !images.isEmpty { Text("\(index + 1) / \(images.count)").monospacedDigit().foregroundStyle(.secondary) }
                Spacer()
                Button { move(-1) } label: { Image(systemName: "chevron.left") }
                    .disabled(images.isEmpty || index == 0).keyboardShortcut(.leftArrow, modifiers: [])
                    .accessibilityLabel("Previous screenshot")
                Button { move(1) } label: { Image(systemName: "chevron.right") }
                    .disabled(images.isEmpty || index + 1 >= images.count).keyboardShortcut(.rightArrow, modifiers: [])
                    .accessibilityLabel("Next screenshot")
                Button("Back to Diff") { store.reviewTab = "diff" }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            if let review = store.activeReview, !images.isEmpty {
                EvidenceZoomViewer(library: store.reviewLibrary, reviewID: review.id, evidence: images[index],
                                   state: store.reviewValidation?.evidenceStatus[images[index].id])
                    .id(images[index].id + (images[index].purgedAt ?? ""))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(images) { item in
                                EvidenceThumbnail(library: store.reviewLibrary, reviewID: review.id, evidence: item,
                                                  state: store.reviewValidation?.evidenceStatus[item.id]) { store.selectedReviewEvidenceID = item.id }
                                    .padding(8)
                                    .background(item.id == images[index].id ? Color(reviewHex: palette.accent).opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                    .id(item.id)
                            }
                        }.padding(8)
                    }.scrollIndicators(.visible)
                        .onChange(of: store.selectedReviewEvidenceID, initial: true) { proxy.scrollTo(images[index].id, anchor: .center) }
                }.frame(height: 162)
            } else {
                ContentUnavailableView("No screenshots", systemImage: "photo", description: Text("Screenshots attached to this review appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(Color(reviewHex: palette.foreground))
        .background(Color(reviewHex: palette.background))
        .tint(Color(reviewHex: palette.accent))
    }

    private func move(_ direction: Int) {
        let images = store.visibleReviewEvidence
        let index = images.firstIndex { $0.id == store.selectedReviewEvidenceID } ?? 0
        let next = index + direction
        if images.indices.contains(next) { store.selectedReviewEvidenceID = images[next].id }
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
    @State private var data: Data?
    @State private var loadError: String?

    var body: some View {
        VStack(spacing: 0) {
            if let data {
                ZoomableImage(data: data, identity: evidence.digest,
                              label: "\(evidence.scope == "combined" ? "Combined workspace" : "Proposal") · \(evidence.phase)")
            } else if evidence.purgedAt != nil {
                ContentUnavailableView("Image purged", systemImage: "photo", description: Text("Its caption is retained below."))
            } else if let loadError {
                ContentUnavailableView("Image unavailable", systemImage: "photo", description: Text(loadError))
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(evidence.caption).textSelection(.enabled)
                    if state == "stale_or_missing" { Text("Outdated or missing").foregroundStyle(.orange) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }.frame(height: 90).font(.system(size: 12)).scrollIndicators(.visible)
        }
        .task(id: evidence.id + (evidence.purgedAt ?? "")) {
            data = nil; loadError = nil
            guard evidence.purgedAt == nil else { return }
            do {
                let source = try await library.evidenceURL(reviewID, evidenceID: evidence.id)
                let loaded = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: source, options: .mappedIfSafe) }.value
                guard !Task.isCancelled else { return }
                data = loaded
            } catch { if !Task.isCancelled { loadError = error.localizedDescription } }
        }
        .onDisappear { data = nil }
    }
}
