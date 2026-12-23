import SwiftUI

struct CommitHistorySidebar: View {
    let store: WorkspaceStore
    let repository: Repository
    @Bindable var history: CommitHistory
    let compare: (GitCommit) -> Void

    private var source: CommitHistory.Source { .init(repository) }

    var body: some View {
        let current = history.source == source
        let commit = current ? history.selected : nil
        VSplitView {
            VStack(spacing: 0) {
                List(selection: Binding(get: { current ? history.selectedID : nil }, set: { id in
                    if let id, history.source == source, history.commits.contains(where: { $0.id == id }) {
                        history.selectedID = id
                    }
                })) {
                    if current {
                        ForEach(history.commits) { commit in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(commit.subject.isEmpty ? "(No subject)" : commit.subject)
                                    .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                Text(commit.author + " · " + commit.date.formatted(.relative(presentation: .named)))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                            .tag(commit.id)
                            .help(commit.shortID + " · " + commit.date.formatted(date: .abbreviated, time: .shortened))
                            .contextMenu {
                                Button("Compare with This Commit") { compare(commit) }
                                if commit.id == repository.head, !repository.isDetached {
                                    Divider()
                                    Button("Undo Last Commit…") { store.pendingCommitUndo = UndoCommitRequest(repository: repository, commit: commit) }
                                        .disabled(store.fileActionsDisabled || commit.parents.count != 1)
                                }
                            }
                        }
                        if history.hasMore {
                            Button("Load Older Commits") { Task { await history.loadPage(in: repository) } }
                                .disabled(history.loading)
                                .selectionDisabled()
                        }
                    }
                }
                .accessibilityLabel("Commits")
                .listStyle(.inset).scrollContentBackground(.hidden)
                .overlay {
                    if !current || (history.loading && history.commits.isEmpty) {
                        ProgressView().controlSize(.small)
                    } else if history.commits.isEmpty && history.error == nil {
                        Text("No commits").foregroundStyle(.secondary)
                    }
                }
                if current, let error = history.error {
                    Text(error).font(.caption).foregroundStyle(.secondary).padding(10)
                }
            }
            .frame(minHeight: 150, maxHeight: .infinity)

            VStack(spacing: 0) {
                HStack {
                    Text("Files")
                    Spacer()
                    if let commit { Text(commit.shortID).monospaced() }
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 16).frame(height: 30)
                Divider()
                List(selection: Binding(get: { current ? history.selectedPath : nil }, set: { path in
                    if let path, history.source == source, history.files.contains(where: { $0.path == path }) {
                        history.selectedPath = path
                    }
                })) {
                    if commit != nil {
                        ForEach(history.files) { file in
                            HStack {
                                Text(file.path).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 6)
                                if let stats = history.changes?.statistics[file.path] {
                                    LineChangeBadge(stats: stats, showsZero: true)
                                }
                                Text(file.badge).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            .tag(file.path)
                            .help(file.originalPath.map { "\($0) → \(file.path)" } ?? file.path)
                        }
                    }
                }
                .accessibilityLabel("Commit files")
                .listStyle(.inset).scrollContentBackground(.hidden)
                .overlay {
                    if let error = history.filesError, commit != nil {
                        Text(error).font(.callout).foregroundStyle(.secondary).padding(10)
                    } else if commit != nil && !history.filesLoaded {
                        ProgressView().controlSize(.small)
                    } else if commit != nil && history.files.isEmpty {
                        Text("No changed files").foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minHeight: 110, idealHeight: 220)
        }
        .task(id: source) { await history.open(repository) }
        .task(id: FileListSource(repository: source, commitID: commit?.id)) {
            if let commit { await history.loadFiles(for: commit, in: repository) }
        }
    }

    private struct FileListSource: Equatable {
        let repository: CommitHistory.Source
        let commitID: String?
    }
}

struct CommitDiffPane: View {
    @Bindable var store: WorkspaceStore
    let history: CommitHistory
    @Environment(\.reviewPalette) private var palette
    @State private var result: Preview?
    @State private var renderError: String?

    private struct Key: Equatable {
        let repositoryID: String
        let commitID: String
        let path: String
    }

    private struct Preview {
        let key: Key
        var document: DiffDocument?
        var error: String?
    }

    var body: some View {
        let repository = store.repository
        let current = !store.browsingProjects && repository.map(CommitHistory.Source.init) == history.source
        let commit = current ? history.selected : nil
        let file = current ? history.selectedFile : nil
        let key = repository.flatMap { repository in
            commit.flatMap { commit in file.map { Key(repositoryID: repository.id, commitID: commit.id, path: $0.path) } }
        }
        let preview = result?.key == key ? result : nil
        let document = preview?.document
        let showingImage = document?.showsImagePreview(svgPreview: store.svgPreview) == true
        VStack(spacing: 0) {
            if let commit {
                HStack(spacing: 10) {
                    Text(commit.subject.isEmpty ? "(No subject)" : commit.subject)
                        .font(.headline).lineLimit(1)
                    Spacer(minLength: 4)
                    if let count = history.changes?.total {
                        LineChangeBadge(stats: count, showsZero: true).help("Total line changes in this commit")
                    }
                    Text(commit.shortID).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    if let repository, commit.id == repository.head, !repository.isDetached, commit.parents.count == 1 {
                        if store.checkingUndo {
                            ProgressView().controlSize(.small).accessibilityLabel("Checking remotes")
                        } else {
                            Button("Undo Last Commit…") {
                                store.pendingCommitUndo = UndoCommitRequest(repository: repository, commit: commit)
                            }
                            .controlSize(.small)
                            .disabled(store.fileActionsDisabled)
                        }
                    }
                }
                .padding(.horizontal, 14).frame(height: 42)
                Divider()
            }
            if let file {
                HStack(spacing: 10) {
                    DiffFileTitle(path: file.path, changeKind: document?.changeKind ?? .modified)
                    if let stats = history.changes?.statistics[file.path] {
                        LineChangeBadge(stats: stats, showsZero: true)
                    }
                    Spacer(minLength: 8)
                    if document?.supportsSVGPreview == true { SVGPreviewToggle(isOn: $store.svgPreview) }
                    if !showingImage {
                        DiffLayoutPicker(unified: $store.unified)
                            .disabled(document?.changeKind != .modified)
                        Toggle(isOn: $store.wrap) { Image(systemName: "arrow.turn.down.left") }
                            .toggleStyle(IconToggleStyle()).help("Wrap long lines").accessibilityLabel("Wrap lines")
                    }
                }
                .padding(.horizontal, 14).frame(height: 40)
                Divider()
            }
            Group {
                if let document, showingImage {
                    ImageFilePreview(document: document, unified: $store.unified)
                } else if let error = preview?.error ?? (preview == nil ? nil : renderError) ?? document?.notice {
                    ContentUnavailableView {
                        Label("Preview unavailable", systemImage: "doc")
                    } description: { Text(error) }
                } else if let document {
                    DiffWebView(document: document, unified: store.unified, wrap: store.wrap,
                                collapseUnchanged: store.collapseUnchanged, theme: store.theme,
                                preserveContent: true, navigationRequest: 0, navigationDirection: 1) { renderError = $0 }
                } else if key != nil {
                    ProgressView().controlSize(.small)
                } else {
                    ContentUnavailableView(commit == nil ? "Select a commit" : "Select a file", systemImage: "doc.text.magnifyingglass")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(reviewHex: palette.background))
        }
        .task(id: key) {
            renderError = nil
            guard let key, let repository, let commit, let file else { result = nil; return }
            do {
                let document = try await GitService.document(file, in: repository, comparison: .baseline,
                                                             baseline: commit.firstParent, targetCommit: commit.id)
                try Task.checkCancellation()
                result = Preview(key: key, document: document)
            } catch is CancellationError { }
            catch { if !Task.isCancelled { result = Preview(key: key, error: error.localizedDescription) } }
        }
    }
}
