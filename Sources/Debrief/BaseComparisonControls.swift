import SwiftUI

struct BaseComparisonControls: View {
    @Bindable var store: WorkspaceStore
    @State private var showingPicker = false

    private var baseLabel: String {
        let value = store.baselineReference
        for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] where value.hasPrefix(prefix) { return String(value.dropFirst(prefix.count)) }
        return value.count >= 40 && value.allSatisfy(\.isHexDigit) ? String(value.prefix(10)) : value
    }

    var body: some View {
        HStack(spacing: 12) {
            Button { showingPicker.toggle() } label: {
                HStack(spacing: 8) {
                    Label("Base: " + baseLabel, systemImage: store.comparison == .branch ? "arrow.triangle.branch" : "point.topleft.down.to.point.bottomright.curvepath")
                        .lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: 280)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help(store.comparison == .branch ? "Compare from the common ancestor with \(store.baselineReference)" : "Compare from \(store.baselineReference)")
            .accessibilityLabel("Comparison base")
            .accessibilityValue(baseLabel)
            .accessibilityIdentifier("comparison-base")
            .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
                ComparisonBasePicker(store: store) { showingPicker = false }
            }
            Spacer(minLength: 0)
            Toggle("Include uncommitted changes", isOn: Binding(get: { store.includeUncommitted }, set: { value in
                Task { await store.selectComparison(store.comparison, includeUncommitted: value) }
            }))
            .toggleStyle(.checkbox).font(.callout)
        }
        .padding(.horizontal, 14).frame(height: 36)
    }
}

private struct ComparisonBasePicker: View {
    @Bindable var store: WorkspaceStore
    let dismiss: () -> Void
    @State private var query = ""
    @State private var references: [ComparisonReference] = []
    @State private var error: String?
    @State private var loading = true

    private var matches: [ComparisonReference] {
        references.filter { query.isEmpty || ($0.title + " " + $0.detail + " " + $0.reference).localizedStandardContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Branch, tag, or commit hash", text: $query).textFieldStyle(.roundedBorder)
                    .onSubmit { choose(query, kind: nil) }
                Button("Use") { choose(query, kind: nil) }.disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if loading { ProgressView().controlSize(.small) }
            else if let error { Text(error).foregroundStyle(.secondary) }
            List(matches) { item in
                Button { choose(item.reference, kind: item.kind) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).lineLimit(1)
                            Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text(item.kind).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.listStyle(.plain)
        }
        .padding(12).frame(width: 430, height: 400)
        .task(id: store.selectedRepositoryID) {
            guard let repository = store.repository else { loading = false; return }
            do { references = try await GitService.comparisonReferences(in: repository) }
            catch { self.error = error.localizedDescription }
            loading = false
        }
    }

    private func choose(_ value: String, kind: String?) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let commit = kind == "Commit" || kind == "Tag" || (value.count >= 7 && value.allSatisfy(\.isHexDigit))
        let scope: Comparison = commit ? .baseline : store.comparison
        dismiss()
        Task { await store.selectComparison(scope, baseline: value) }
    }
}
