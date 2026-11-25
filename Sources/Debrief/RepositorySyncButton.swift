import SwiftUI

struct RepositorySyncButton: View {
    let store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette

    private var state: RepositorySyncState? {
        store.repositorySyncState.flatMap { $0.repositoryID == store.selectedRepositoryID ? $0 : nil }
    }

    var body: some View {
        let border = Color(reviewHex: palette.border)
        let outline = RoundedRectangle(cornerRadius: 7)
        HStack(spacing: 0) {
            Button { perform(state?.primaryAction ?? .fetch) } label: {
                HStack(spacing: 6) {
                    if store.syncingRepositoryID != nil { ProgressView().controlSize(.small) }
                    else { Image(systemName: (state?.primaryAction ?? .fetch).symbol) }
                    Text(store.syncingRepositoryID != nil ? store.syncAction?.progress ?? "Syncing…" : state.map { $0.title(for: $0.primaryAction) } ?? (store.repositorySyncStatusError == nil ? "Fetch" : "Git unavailable"))
                        .lineLimit(1)
                }
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 10).frame(height: 30)
                .contentShape(Rectangle())
            }
            .disabled(state == nil || state?.unavailableReason(for: state?.primaryAction ?? .fetch) != nil)
            .help(state.flatMap { $0.unavailableReason(for: $0.primaryAction) } ?? store.repositorySyncStatusError ?? "Sync the selected repository")
            .accessibilityIdentifier("repository-sync")
            Rectangle().fill(border).frame(width: 1, height: 30)
                .accessibilityHidden(true)
            Menu {
                ForEach(RepositorySyncAction.allCases, id: \.self) { action in
                    Button(state?.title(for: action) ?? action.title, systemImage: action.symbol) { perform(action) }
                        .disabled(state == nil || state?.unavailableReason(for: action) != nil)
                }
                if let state, let reason = state.unavailableReason(for: state.primaryAction) {
                    Divider()
                    Text(reason)
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(reviewHex: palette.foreground))
                    .frame(width: 28, height: 30)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(Color(reviewHex: palette.foreground))
            .help("Fetch, pull, or push")
            .accessibilityLabel("Fetch, pull, or push")
        }
        .buttonStyle(.borderless).controlSize(.regular)
        .background(Color(reviewHex: palette.panel), in: outline)
        .overlay { outline.strokeBorder(border, lineWidth: 1).allowsHitTesting(false) }
        .disabled(store.repository == nil || store.pendingRepositoryID != nil || store.isLoadingRepositories || store.syncingRepositoryID != nil || store.fileActionInProgress)
        .task(id: store.repository) { await store.loadRepositorySyncState() }
        .alert("Git operation failed", isPresented: Binding(get: { store.repositorySyncError != nil }, set: { if !$0 { store.repositorySyncError = nil } })) {
            Button("OK") { store.repositorySyncError = nil }
        } message: { Text(store.repositorySyncError ?? "") }
    }

    private func perform(_ action: RepositorySyncAction) {
        Task {
            do { try await store.synchronizeRepository(action) }
            catch { store.repositorySyncError = error.localizedDescription }
        }
    }
}
