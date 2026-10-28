// Native project, repository, and changed-file navigation.
import SwiftUI

struct WorkspaceView: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = store.theme.palette(dark: colorScheme == .dark)
        NavigationSplitView {
            RepositorySidebar(store: store)
                .navigationSplitViewColumnWidth(min: 210, ideal: 245, max: 360)
                .background(Color(reviewHex: palette.sidebar), ignoresSafeAreaEdges: .top)
        } content: {
            Group {
                if store.reviewMode { ReviewNavigator(store: store) }
                else { ChangedFilesView(store: store) }
            }
                .navigationSplitViewColumnWidth(min: 260, ideal: 340, max: 540)
                .background(Color(reviewHex: palette.panel), ignoresSafeAreaEdges: .top)
        } detail: {
            Group {
                if store.reviewMode { ReviewDetail(store: store) }
                else { DiffPane(store: store) }
            }
                .background(Color(reviewHex: palette.panel), ignoresSafeAreaEdges: .top)
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle(store.project?.name ?? "Debrief")
        .environment(\.reviewPalette, palette)
        .preferredColorScheme(store.theme.colorScheme)
        .foregroundStyle(Color(reviewHex: palette.foreground))
        .tint(Color(reviewHex: palette.accent))
        // Column backgrounds avoid AppKit's tracking-separator backdrop overlapping the sidebar.
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker("Browse", selection: $store.reviewMode) {
                    Text("Changes").tag(false)
                    Text("Reviews").tag(true)
                }
                .pickerStyle(.segmented).frame(width: 155)
                Picker("Compare", selection: Binding(get: { store.comparison }, set: { value in Task { await store.selectComparison(value) } })) {
                    ForEach(Comparison.allCases) { comparison in
                        Text(comparison.rawValue).tag(comparison)
                    }
                }
                .frame(width: 140)
                .disabled(store.repository == nil)
                Picker("Theme", selection: $store.theme) {
                    ForEach(ReviewTheme.allCases) { theme in Text(theme.title).tag(theme) }
                }
                .labelsHidden().frame(width: 106).help("Theme").accessibilityLabel("Theme")
                Button { Task { await store.refresh() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh changes (⌘R)")
            }
        }
        .task { await store.startup() }
    }
}

private struct RepositorySidebar: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Project", selection: Binding(get: { store.selectedProjectID }, set: { value in Task { await store.selectProject(value) } })) {
                    if store.projects.isEmpty { Text("Choose a project").tag(nil as String?) }
                    ForEach(store.projects) { project in
                        Text(project.name).tag(Optional(project.id))
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Project")
                Button { store.openFolder() } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(.borderless)
                    .help("Open a folder (⌘O)")
                    .accessibilityLabel("Open Folder")
            }
            // The picker's bezel lines up with the row selection; text and icons share a 17 pt edge.
            .padding(.horizontal, 10).frame(height: 46)
            Divider()
            List(selection: Binding(get: { store.selectedRepositoryID }, set: { value in Task { await store.selectRepository(value) } })) {
                Section {
                    ForEach(store.repositories) { repository in
                        RepositoryRow(repository: repository)
                            .tag(repository.id)
                            .help(repository.error ?? repository.directory)
                            .contextMenu {
                                Button("Reveal in Finder") {
                                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: repository.directory)
                                }
                                Button("Copy Path") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(repository.directory, forType: .string)
                                }
                            }
                    }
                } header: {
                    Text("Repositories").padding(.leading, 3)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.visible)
            .overlay {
                if store.isLoadingRepositories || store.isLoadingProjects {
                    ProgressView().controlSize(.small)
                } else if store.repositories.isEmpty, store.projectError == nil {
                    Text(store.project == nil ? "Open a project folder" : "No Git repositories found")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if let error = store.projectError {
                Text(error).font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).padding(.horizontal, 17).padding(.vertical, 12)
            }
            Divider()
            HStack {
                Text("\(store.repositories.count) repositories")
                Spacer()
                Text("\(store.repositories.reduce(0) { $0 + $1.changes.count }) changes")
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 17).padding(.vertical, 12)
        }
        .background(Color(reviewHex: palette.sidebar))
    }
}

private struct RepositoryRow: View {
    let repository: Repository

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: repository.error == nil ? "shippingbox" : "exclamationmark.triangle")
                .foregroundStyle(repository.error == nil ? Color.secondary : Color.orange)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 5) {
                Text(repository.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                if !repository.branch.isEmpty {
                    // Label reserves a wider icon slot, which would indent the glyph past the name.
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                        Text(repository.branch)
                    }
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if !repository.changes.isEmpty {
                Text(repository.changes.count, format: .number)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
        }
        .padding(.vertical, 5)
    }
}

