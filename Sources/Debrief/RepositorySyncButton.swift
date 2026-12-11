import SwiftUI

struct RepositorySyncButton: View {
    let store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette
    @State private var blockedReason: String?

    private struct SyncTrigger: Equatable {
        let id: String
        let branch: String
        let head: String?
        let upstream: String?
        let ahead: Int
        let behind: Int
        let isDetached: Bool
        let hasChanges: Bool
        let hasConflicts: Bool
    }

    private var syncTrigger: SyncTrigger? {
        store.repository.map {
            SyncTrigger(id: $0.id, branch: $0.branch, head: $0.head, upstream: $0.upstream,
                        ahead: $0.ahead, behind: $0.behind, isDetached: $0.isDetached,
                        hasChanges: !$0.changes.isEmpty, hasConflicts: $0.changes.contains(where: \.isConflicted))
        }
    }

    private var state: RepositorySyncState? {
        store.repositorySyncState.flatMap { $0.repositoryID == store.selectedRepositoryID ? $0 : nil }
    }

    var body: some View {
        let border = Color(reviewHex: palette.border)
        let height = ToolbarControlSize.regular.height
        HStack(spacing: 0) {
            Button {
                if state?.hasConflicts == true {
                    blockedReason = "Resolve and stage the conflicting files, then finish the Git operation. You can also abort it in Git."
                } else {
                    perform(state?.primaryAction ?? .fetch)
                }
            } label: {
                HStack(spacing: 6) {
                    Group {
                        if store.syncingRepositoryID != nil { ProgressView().controlSize(.small) }
                        else { Image(systemName: state?.hasConflicts == true ? "exclamationmark.triangle" : (state?.primaryAction ?? .fetch).symbol) }
                    }
                    .frame(width: 16)
                    .accessibilityHidden(true)
                    Text(primaryTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .monospacedDigit()
                }
                .padding(.horizontal, 10)
                .frame(width: 162, alignment: .leading)
            }
            .buttonStyle(ToolbarCommandStyle(size: .regular))
            .disabled(state == nil)
            .help(state.flatMap { $0.unavailableReason(for: $0.primaryAction) } ?? store.repositorySyncStatusError ?? primaryTitle)
            .accessibilityIdentifier("repository-sync")
            Rectangle().fill(border).frame(width: 1, height: height)
                .accessibilityHidden(true)
            Menu {
                ForEach(RepositorySyncAction.allCases, id: \.self) { action in
                    Button(state?.title(for: action) ?? action.title, systemImage: action.symbol) { perform(action) }
                        .disabled(state == nil)
                }
            } label: {
                ToolbarChevron()
                    .foregroundStyle(Color(reviewHex: palette.foreground))
                    .frame(width: 28, height: height)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(Color(reviewHex: palette.foreground))
            .help("Fetch, pull, or push")
            .accessibilityLabel("Fetch, pull, or push")
        }
        .fixedSize(horizontal: true, vertical: false)
        .modifier(ToolbarControlSurface())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Repository sync")
        .disabled(store.repository == nil || store.pendingRepositoryID != nil || store.isLoadingRepositories || store.syncingRepositoryID != nil || store.fileActionInProgress)
        .task(id: syncTrigger) { await store.loadRepositorySyncState() }
        .alert(blockedReason == nil ? "Git operation failed" : "Cannot sync this branch", isPresented: Binding(
            get: { blockedReason != nil || store.repositorySyncError != nil },
            set: { if !$0 { blockedReason = nil; store.repositorySyncError = nil } }
        )) {
            Button("OK") { blockedReason = nil; store.repositorySyncError = nil }
        } message: { Text(blockedReason ?? store.repositorySyncError ?? "") }
    }

    private var primaryTitle: String {
        if store.syncingRepositoryID != nil { return store.syncAction?.progress ?? "Syncing…" }
        if let state {
            if state.hasConflicts { return "Resolve conflicts" }
            return state.title(for: state.primaryAction)
        }
        return store.repositorySyncStatusError == nil ? "Fetch" : "Git unavailable"
    }

    private func perform(_ action: RepositorySyncAction) {
        if let reason = state?.unavailableReason(for: action) {
            blockedReason = reason
            return
        }
        Task {
            do { try await store.synchronizeRepository(action) }
            catch { store.repositorySyncError = error.localizedDescription }
        }
    }
}
