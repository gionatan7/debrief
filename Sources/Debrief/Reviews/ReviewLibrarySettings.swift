import SwiftUI

struct ReviewLibrarySettings: View {
    @Bindable var store: WorkspaceStore
    @State private var filter = ""
    @State private var repository = ""
    @State private var state = "all"
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let visible = store.reviewSummaries.filter {
            (repository.isEmpty || $0.repository == repository) && (state == "all" || $0.disposition.rawValue == state)
                && (filter.isEmpty || $0.title.localizedStandardContains(filter) || $0.repository.localizedStandardContains(filter))
        }
        VStack(spacing: 0) {
            HStack {
                TextField("Search reviews", text: $filter).textFieldStyle(.roundedBorder)
                Picker("Repository", selection: $repository) {
                    Text("All repositories").tag("")
                    ForEach(Array(Set(store.reviewSummaries.map(\.repository))).sorted(), id: \.self) { path in
                        Text((path as NSString).lastPathComponent).tag(path)
                    }
                }.labelsHidden().frame(width: 200)
                Button { Task { await store.reloadReviews() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh reviews").accessibilityLabel("Refresh reviews")
            }.padding(16)
            Picker("Review state", selection: $state) {
                Text("All").tag("all")
                ForEach(ReviewDisposition.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
            }.pickerStyle(.segmented).padding(.horizontal, 16).padding(.bottom, 12)
            Divider()
            List {
                ForEach(visible) { review in
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(review.title).fontWeight(.medium).lineLimit(2)
                            Text("\(review.repositoryName) · \(review.createdAt.prefix(10))\(review.disposition == .active ? "" : " · " + review.disposition.title)").font(.caption).foregroundStyle(.secondary)
                        }.help(review.repository)
                        Spacer()
                        Button("Open") {
                            Task {
                                do {
                                    try await store.showReview(review.id)
                                    openWindow(id: "main")
                                    dismiss()
                                } catch is CancellationError { }
                                catch { store.reviewError = error.localizedDescription }
                            }
                        }
                        ReviewStorageMenu(store: store, reviewID: review.id)
                    }.padding(.vertical, 6).contextMenu { ReviewLifecycleActions(store: store, reviewID: review.id) }
                }
            }
            .overlay { if visible.isEmpty { ContentUnavailableView(store.reviewSummaries.isEmpty ? "No saved reviews" : "No matching reviews", systemImage: "text.bubble") } }
            Divider()
            HStack {
                Text("\(store.reviewSummaries.count) saved reviews").foregroundStyle(.secondary)
                Spacer()
            }.font(.caption).padding(16)
        }.task { await store.reloadReviews() }
    }
}
