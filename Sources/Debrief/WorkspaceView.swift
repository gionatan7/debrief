// Native project, repository, and changed-file navigation.
import SwiftUI

struct WorkspaceView: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var history = CommitHistory()

    var body: some View {
        let palette = store.theme.palette(dark: colorScheme == .dark)
        NavigationSplitView(columnVisibility: $columnVisibility) {
            WorkspaceSidebar(store: store, history: history)
                .navigationSplitViewColumnWidth(min: 300, ideal: 420, max: 700)
                .background(Color(reviewHex: palette.sidebar), ignoresSafeAreaEdges: .top)
                .modifier(WorkspaceToolbarBackground(color: Color(reviewHex: palette.panel)))
        } detail: {
            VStack(spacing: 0) {
                if !store.reviewMode && !store.browsingCommits && store.comparison.usesBase {
                    BaseComparisonControls(store: store)
                    Divider()
                }
                Group {
                    if store.gitUnavailable != nil {
                        ContentUnavailableView {
                            Label("Git is unavailable", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(GitUnavailableError.instructions)
                        } actions: {
                            Button("Try Again") { Task { await store.reloadRepositories() } }
                        }
                    } else if store.reviewMode { ReviewDetail(store: store) }
                    else if store.browsingCommits { CommitDiffPane(store: store, history: history) }
                    else { DiffPane(store: store) }
                }
                .disabled(store.pendingRepositoryID != nil)
            }
            .background(Color(reviewHex: palette.panel), ignoresSafeAreaEdges: .top)
            .modifier(WorkspaceToolbarBackground(color: Color(reviewHex: palette.panel)))
            .toolbar { workspaceToolbar() }
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle(store.repositoryTitle)
        .environment(\.reviewPalette, palette)
        .environment(store)
        .preferredColorScheme(store.theme.colorScheme)
        .foregroundStyle(Color(reviewHex: palette.foreground))
        .tint(Color(reviewHex: palette.accent))
        .task { await store.startup() }
        .sheet(isPresented: $store.showingPullRequest) { PullRequestViewer() }
        .confirmationDialog("Undo Last Commit?",
                            isPresented: Binding(get: { store.pendingCommitUndo != nil }, set: { if !$0 { store.pendingCommitUndo = nil } }),
                            presenting: store.pendingCommitUndo) { request in
            Button("Undo Commit", role: .destructive) {
                Task { await store.undoLastCommit(request.commit, in: request.repository) }
            }
        } message: { request in
            Text("\(request.commit.subject) (\(request.commit.shortID))\n\nDebrief checks the configured remotes first. The branch moves back one commit. The index and working files stay intact.")
        }
        .onChange(of: store.browsingProjects) { if store.browsingProjects { columnVisibility = .all } }
        .alert("Operation failed", isPresented: Binding(get: { store.fileActionError != nil }, set: { if !$0 { store.fileActionError = nil } })) {
            Button("OK") { store.fileActionError = nil }
        } message: { Text(store.fileActionError ?? "") }
        .alert("Couldn’t open Debrief link", isPresented: Binding(get: { store.deepLinkError != nil }, set: { if !$0 { store.deepLinkError = nil } })) {
            Button("OK") { store.deepLinkError = nil }
        } message: { Text(store.deepLinkError ?? "") }
    }

    @ToolbarContentBuilder
    private func workspaceToolbar() -> some ToolbarContent {
        if columnVisibility == .detailOnly {
            ToolbarItem(placement: .navigation) {
                RepositoryToolbarMenu(store: store) {
                    columnVisibility = .all
                    store.showProjects()
                }
            }
            if let repository = store.repository, !store.browsingProjects {
                ToolbarItem(placement: .navigation) {
                    CurrentBranchMenu(store: store, repository: repository)
                }
            }
        }
        if #available(macOS 26, *) {
            ToolbarSpacer(.flexible)
        } else {
            ToolbarItem { Spacer(minLength: 0) }
        }
        ToolbarItem {
            HStack(spacing: 8) {
                // Changes-only controls extend into the flexible space before the mode switch.
                if !store.reviewMode && !store.browsingCommits {
                    ComparisonScopeControl(store: store)
                }
                ToolbarSegments(selection: Binding(get: {
                    store.reviewMode ? .reviews : store.browsingCommits ? .commits : .changes
                }, set: { mode in
                    if mode == .commits {
                        store.reviewMode = false
                        store.browsingCommits = true
                    } else {
                        Task { await store.setReviewMode(mode == .reviews) }
                    }
                }), options: BrowseMode.allCases, name: "Browse", size: .regular, title: \.rawValue)
                .frame(width: 225)
                RepositorySyncButton(store: store)
                Menu {
                    Button("Open Pull Request…", systemImage: "arrow.triangle.pull") { store.showingPullRequest = true }
                    Button("Refresh Changes", systemImage: "arrow.clockwise") {
                        Task { await store.refresh(discoverRepositories: true) }
                    }
                } label: {
                    Label("More workspace actions", systemImage: "ellipsis").labelStyle(.iconOnly)
                        .font(.system(size: ToolbarControlSize.regular.fontSize, weight: .medium))
                        .frame(width: ToolbarControlSize.regular.height, height: ToolbarControlSize.regular.height)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .help("More workspace actions")
                .accessibilityIdentifier("workspace-actions")
            }
            .accessibilityElement(children: .contain)
        }
    }
}

private struct ComparisonScopeControl: View {
    let store: WorkspaceStore
    @State private var showingChoices = false

    var body: some View {
        Button { showingChoices.toggle() } label: {
            ToolbarSelectorLabel(title: store.comparison.rawValue, width: 128)
        }
        .buttonStyle(.plain)
        .help("Comparison scope · \(store.comparison.rawValue)")
        .accessibilityLabel("Compare")
        .accessibilityValue(store.comparison.rawValue)
        .accessibilityIdentifier("comparison-scope")
        .disabled(store.repository == nil)
        .popover(isPresented: $showingChoices, arrowEdge: .bottom) {
            Picker("Compare", selection: Binding(get: { store.comparison }, set: { value in
                showingChoices = false
                Task { await store.selectComparison(value) }
            })) {
                ForEach(Comparison.allCases) { comparison in
                    Text(comparison.rawValue).tag(comparison)
                }
            }
            .pickerStyle(.radioGroup).labelsHidden().padding(12)
        }
    }
}

private struct WorkspaceToolbarBackground: ViewModifier {
    let color: Color

    func body(content: Content) -> some View {
        // Full-screen toolbars reveal the window surface; paint it as well as each column's area.
        if #available(macOS 15, *) {
            content.containerBackground(color, for: .window)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content.background(color, ignoresSafeAreaEdges: .top)
                .toolbarBackground(.hidden, for: .windowToolbar)
        }
    }
}

private struct RepositoryToolbarMenu: View {
    let store: WorkspaceStore
    let showRepositories: () -> Void

    private var title: String {
        guard !store.browsingProjects else { return "Repositories" }
        if let repository = store.repository, let worktree = store.selectedCatalogWorktree,
           repository.directory != worktree.directory { return repository.name }
        return store.repositoryTitle
    }

    var body: some View {
        Menu {
            if !store.browsingProjects, store.repositories.count > 1 {
                Section("This worktree") {
                    ForEach(store.repositories) { repository in
                        Button {
                            Task { await store.selectRepository(repository.id) }
                        } label: {
                            if repository.id == store.selectedRepositoryID {
                                Label(repository.name, systemImage: "checkmark")
                            } else {
                                Text(repository.name)
                            }
                        }
                    }
                }
            }
            ForEach(store.organizedRepositoryCatalog(all: true)) { entry in
                Button(entry.displayName) {
                    Task { do { try await store.selectCatalogRepository(entry.id) } catch { store.projectError = error.localizedDescription } }
                }
            }
            Divider()
            Button("All repositories", action: showRepositories)
        } label: {
            ToolbarSelectorLabel(title: title, icon: Image(systemName: "shippingbox"))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .frame(width: 165, alignment: .leading)
        .help("Switch repository · \(title)")
        .accessibilityLabel("Switch repository")
        .accessibilityValue(title)
        .accessibilityIdentifier("toolbar-repository")
        .disabled(store.pendingRepositoryID != nil)
    }
}

private enum BrowseMode: String, CaseIterable { case changes = "Changes", commits = "Commits", reviews = "Reviews" }

private struct WorkspaceSidebar: View {
    @Bindable var store: WorkspaceStore
    let history: CommitHistory
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if store.browsingProjects {
                    Text("Repositories")
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { store.addRepository() } label: {
                        Label("Add Repository", systemImage: "plus").labelStyle(.iconOnly)
                    }
                    .buttonStyle(ToolbarCommandStyle(size: .regular))
                    .help("Add repository (⌘O)")
                    .accessibilityIdentifier("add-repository")
                } else {
                    RepositoryBackButton(title: store.repositoryTitle, palette: palette) { store.showProjects() }
                }
                if !store.browsingProjects, let entry = store.selectedCatalogRepository {
                    if entry.worktrees.count > 1 {
                        let labels = DirectoryNames.labels(for: entry.worktrees.map(\.directory))
                        let directory = store.selectedCatalogWorktree?.directory ?? entry.directory
                        let title = labels[directory] ?? directory
                        Menu {
                            Picker("Worktree", selection: Binding(get: { store.selectedCatalogWorktree?.id ?? entry.directory }, set: { value in
                                Task { do { try await store.selectWorktree(value) } catch { store.projectError = error.localizedDescription } }
                            })) {
                                ForEach(store.recentWorktrees(in: entry)) { tree in
                                    Text("\(labels[tree.directory] ?? tree.directory) · \(tree.branch.isEmpty ? "detached" : tree.branch)").tag(tree.id)
                                }
                            }
                            .pickerStyle(.inline).labelsHidden()
                        } label: {
                            ToolbarSelectorLabel(title: title, icon: Image(systemName: "folder"))
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).frame(maxWidth: 135)
                        .layoutPriority(1)
                        .help(directory)
                        .accessibilityLabel("Switch worktree").accessibilityValue(title).accessibilityIdentifier("switch-worktree")
                        .disabled(store.isLoadingRepositories)
                    }
                }
                if !store.browsingProjects, let repository = store.repository {
                    CurrentBranchMenu(store: store, repository: repository)
                }
            }
            .padding(.horizontal, 12).frame(height: 46)
            Divider()
            ZStack {
                // Keep both lists mounted so navigation preserves their scroll and disclosure state.
                VStack(spacing: 0) {
                    if store.repositories.count > 1 {
                        ContainedRepositoryPicker(store: store)
                        Divider()
                    }
                    ZStack {
                        ChangedFilesView(store: store)
                            .opacity(store.browsingCommits ? 0 : 1)
                            .allowsHitTesting(!store.browsingCommits)
                            .accessibilityHidden(store.browsingCommits)
                        if store.browsingCommits, let repository = store.repository, !store.browsingProjects {
                            CommitHistorySidebar(store: store, repository: repository, history: history) { commit in
                                Task {
                                    guard store.selectedRepositoryID == repository.id, store.pendingRepositoryID == nil else { return }
                                    await store.selectComparison(.baseline, baseline: commit.id, includeUncommitted: false)
                                }
                            }
                        }
                    }
                    .disabled(store.pendingRepositoryID != nil || store.isLoadingRepositories)
                }
                .opacity(store.browsingProjects ? 0 : 1)
                .disabled(store.browsingProjects)
                .allowsHitTesting(!store.browsingProjects)
                .accessibilityHidden(store.browsingProjects)
                RepositoryBrowser(store: store)
                    .opacity(store.browsingProjects ? 1 : 0)
                    .disabled(!store.browsingProjects)
                    .allowsHitTesting(store.browsingProjects)
                    .accessibilityHidden(!store.browsingProjects)
            }
        }
        .background(Color(reviewHex: palette.sidebar))
    }
}

private struct RepositoryBackButton: View {
    let title: String
    let palette: ReviewPalette
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1).truncationMode(.tail)
            }
            .padding(.horizontal, 8)
            .frame(minWidth: 80, maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .background(Color(reviewHex: palette.foreground).opacity(isHovered ? 0.1 : 0),
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Back to Repositories — \(title)")
        .accessibilityLabel("Back to Repositories")
        .accessibilityValue(title)
        .accessibilityIdentifier("back-to-repositories")
    }
}

private struct ContainedRepositoryPicker: View {
    let store: WorkspaceStore

    var body: some View {
        List(selection: Binding(get: { store.pendingRepositoryID ?? store.selectedRepositoryID }, set: { value in
            if let value { Task { await store.selectRepository(value) } }
        })) {
            ForEach(store.repositories) { repository in
                HStack(spacing: 7) {
                    Image(systemName: repository.error == nil ? "shippingbox" : "exclamationmark.triangle").foregroundStyle(.secondary)
                    Text(repository.name).lineLimit(1).truncationMode(.tail).layoutPriority(1)
                    Spacer(minLength: 0)
                    Text(repository.branch).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    if !repository.changes.isEmpty {
                        Text(repository.changes.count, format: .number)
                            .font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                    }
                }
                .font(.system(size: 13)).frame(height: 26).tag(repository.id)
                .help(repository.error ?? repository.directory)
                .accessibilityIdentifier("contained-repository-\(repository.id)")
                .contextMenu {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: repository.directory)]) }
                    Button("Copy path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(repository.directory, forType: .string) }
                }
            }
        }
        .listStyle(.sidebar).scrollContentBackground(.hidden).scrollIndicators(.visible)
        .frame(height: CGFloat(min(store.repositories.count, 5)) * 34 + 12)
        .disabled(store.isLoadingRepositories)
        .accessibilityLabel("Repositories in this checkout")
    }
}

