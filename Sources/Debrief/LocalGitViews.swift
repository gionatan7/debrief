import SwiftUI

struct CurrentBranchMenu: View {
    let store: WorkspaceStore
    let repository: Repository
    @State private var showingBranches = false

    var body: some View {
        let title = repository.isDetached ? "Detached HEAD" : repository.branch
        Button { showingBranches.toggle() } label: {
            HStack(spacing: 5) {
                Label(title, systemImage: "arrow.triangle.branch").lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
        }
        .buttonStyle(.bordered)
        .frame(maxWidth: 130)
        .help("Switch the checked-out branch in \(repository.name) · \(title)")
        .accessibilityLabel("Current branch")
        .accessibilityValue(title)
        .accessibilityIdentifier("current-branch")
        .disabled(store.fileActionsDisabled || store.pendingRepositoryID != nil || store.isLoadingRepositories)
        .popover(isPresented: $showingBranches, arrowEdge: .bottom) {
            LocalBranchPicker(repository: repository) { branch in
                showingBranches = false
                Task { await store.selectLocalBranch(branch, in: repository) }
            }
        }
        .onChange(of: GitCheckout(repository)) { showingBranches = false }
    }
}

private struct LocalBranchPicker: View {
    let repository: Repository
    let select: (LocalBranch) -> Void
    @State private var result: Result<[LocalBranch], Error>?
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch result {
            case .none:
                ProgressView().controlSize(.small)
            case .failure(let error):
                Text(error.localizedDescription).font(.callout).foregroundStyle(.secondary)
            case .success(let branches) where branches.isEmpty:
                Text("No local branches").foregroundStyle(.secondary)
            case .success(let branches):
                let matches = branches.filter { filter.isEmpty || $0.name.localizedStandardContains(filter) }
                TextField("Filter branches", text: $filter).textFieldStyle(.roundedBorder)
                if matches.isEmpty {
                    Text("No matching branches").foregroundStyle(.secondary).padding(.vertical, 5)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(matches) { branch in
                                let current = !repository.isDetached && branch.name == repository.branch
                                let otherWorktree = branch.worktree != nil && branch.worktree != repository.directory
                                Button { select(branch) } label: {
                                    HStack {
                                        Image(systemName: current ? "checkmark" : "arrow.triangle.branch").frame(width: 14)
                                        Text(branch.name).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 4)
                                        if otherWorktree {
                                            Text("Open Worktree").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(5).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(current)
                                .accessibilityAddTraits(current ? .isSelected : [])
                                .help(branch.worktree ?? branch.name)
                            }
                        }
                    }
                    .frame(height: min(CGFloat(matches.count) * 29, 300))
                }
            }
        }
        .padding(10)
        .frame(width: 315)
        .task {
            do {
                let branches = try await GitService.localBranches(in: repository)
                try Task.checkCancellation()
                result = .success(branches)
            } catch {
                guard !Task.isCancelled else { return }
                result = .failure(error)
            }
        }
    }
}

struct CommitStagedButton: View {
    let store: WorkspaceStore
    let repository: Repository
    @State private var selection: CommitSelection?
    @State private var loading = false

    var body: some View {
        let count = repository.changes.count { !$0.isUntracked && $0.indexStatus != "." && !$0.isConflicted }
        let title = "Commit Staged (\(count))…"
        Button {
            loading = true
            Task {
                defer { loading = false }
                do {
                    let snapshot = try await GitService.commitSelection(in: repository)
                    guard store.repository.map(GitCheckout.init) == snapshot.checkout, store.pendingRepositoryID == nil else { return }
                    selection = snapshot
                } catch { store.fileActionError = error.localizedDescription }
            }
        } label: {
            ZStack {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .opacity(loading ? 0 : 1)
                if loading { ProgressView().controlSize(.small) }
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .layoutPriority(1)
        .disabled(loading || count == 0 || repository.isDetached || store.fileActionsDisabled)
        .help(repository.isDetached ? "Switch to a branch to commit" : "Review the staged files and write a commit message")
        .accessibilityLabel(loading ? "Preparing commit" : title)
        .accessibilityIdentifier("commit-staged")
        .sheet(item: $selection) { snapshot in
            CommitComposer(store: store, selection: snapshot)
        }
    }
}

private struct CommitComposer: View {
    let store: WorkspaceStore
    let selection: CommitSelection
    @Environment(\.dismiss) private var dismiss
    @State private var committing = false
    @State private var error: String?
    @FocusState private var summaryFocused: Bool

    private var draft: Binding<CommitDraft> {
        Binding(get: { store.commitDrafts[selection.checkout.draftKey] ?? CommitDraft() },
                set: { store.commitDrafts[selection.checkout.draftKey] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Commit to \(selection.checkout.branch)").font(.headline)
            TextField("Summary", text: draft.summary)
                .focused($summaryFocused)
                .disabled(committing)
            TextField("Description (optional)", text: draft.body, axis: .vertical)
                .lineLimit(3...8)
                .disabled(committing)
            Text("\(selection.files.count) staged \(selection.files.count == 1 ? "file" : "files")")
                .font(.subheadline.weight(.semibold))
            List(selection.files) { file in
                HStack {
                    Text(file.originalPath.map { "\($0) → \(file.path)" } ?? file.path)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(file.worktreeStatus).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel("Files included in the commit")
            .listStyle(.bordered)
            .frame(height: 180)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                if committing { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(committing)
                Button("Commit to \(selection.checkout.branch)") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(committing || store.fileActionsDisabled || draft.wrappedValue.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(committing)
        .onAppear { summaryFocused = true }
    }

    private func commit() {
        guard let repository = store.repository, GitCheckout(repository) == selection.checkout else {
            error = "The checkout changed. Reopen the commit for the current branch."
            return
        }
        let message = draft.wrappedValue
        committing = true
        error = nil
        Task {
            defer { committing = false }
            do {
                try await store.performLocalGitChange(repository) {
                    try await GitService.commit(selection, message: message, in: repository)
                }
                store.commitDrafts.removeValue(forKey: selection.checkout.draftKey)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
