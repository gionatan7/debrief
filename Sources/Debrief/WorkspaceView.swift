// Native project, repository, and changed-file navigation.
import SwiftUI

struct WorkspaceView: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic

    var body: some View {
        let palette = store.theme.palette(dark: colorScheme == .dark)
        NavigationSplitView(columnVisibility: $columnVisibility) {
            RepositorySidebar(store: store)
                .navigationSplitViewColumnWidth(min: 210, ideal: 245, max: 360)
                .background(Color(reviewHex: palette.sidebar), ignoresSafeAreaEdges: .top)
                .modifier(WorkspaceToolbarBackground(color: Color(reviewHex: palette.panel)))
        } content: {
            ChangedFilesView(store: store)
                .disabled(store.pendingRepositoryID != nil)
                .navigationSplitViewColumnWidth(min: 260, ideal: 340, max: 540)
                .background(Color(reviewHex: palette.panel), ignoresSafeAreaEdges: .top)
                .modifier(WorkspaceToolbarBackground(color: Color(reviewHex: palette.panel)))
        } detail: {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    BrowseModeControl(reviews: Binding(get: { store.reviewMode }, set: { value in Task { await store.setReviewMode(value) } }),
                                      palette: palette)
                        .frame(width: 155)
                    Spacer(minLength: 8)
                    Picker("Compare", selection: Binding(get: { store.comparison }, set: { value in Task { await store.selectComparison(value) } })) {
                        ForEach(Comparison.allCases) { comparison in
                            Text(comparison.rawValue).tag(comparison)
                        }
                    }
                    .labelsHidden().frame(width: 140)
                    .accessibilityLabel("Compare")
                    .disabled(store.repository == nil)
                    Button { Task { await store.refresh() } } label: {
                        Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless).help("Refresh changes (⌘R)")
                    .accessibilityLabel("Refresh")
                }
                .padding(.horizontal, 14).frame(height: 46)
                Divider()
                Group {
                    if store.reviewMode { ReviewDetail(store: store) }
                    else { DiffPane(store: store) }
                }
                .disabled(store.pendingRepositoryID != nil)
            }
            .background(Color(reviewHex: palette.panel), ignoresSafeAreaEdges: .top)
            .modifier(WorkspaceToolbarBackground(color: Color(reviewHex: palette.panel)))
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle(store.project?.name ?? "Debrief")
        .modifier(ProjectTitleVisibility())
        .environment(\.reviewPalette, palette)
        .preferredColorScheme(store.theme.colorScheme)
        .foregroundStyle(Color(reviewHex: palette.foreground))
        .tint(Color(reviewHex: palette.accent))
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Menu {
                    Picker("Project", selection: Binding(get: { store.selectedProjectID }, set: { value in
                        Task { await store.selectProject(value, preserveReviewMode: true) }
                    })) {
                        ForEach(store.organizedProjects(all: true)) { project in Text(project.name).tag(Optional(project.id)) }
                    }.pickerStyle(.inline)
                    Divider()
                    Button("All projects") { columnVisibility = .all; store.showProjects() }
                } label: {
                    Text(store.project?.name ?? "Projects").font(.headline).lineLimit(1)
                }
                .menuStyle(.borderlessButton).frame(maxWidth: 250)
                .accessibilityLabel("Switch project")
            }
        }
        .task { await store.startup() }
        .onChange(of: store.browsingProjects) { if store.browsingProjects { columnVisibility = .all } }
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

private struct ProjectTitleVisibility: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) { content.toolbar(removing: .title) }
        else { content }
    }
}

// Explicit segment surfaces keep theme colors when the toolbar applies its monochrome control appearance.
private struct BrowseModeControl: View {
    @Binding var reviews: Bool
    let palette: ReviewPalette

    var body: some View {
        let accent = Color(reviewHex: palette.accent)
        let rgb = NSColor(accent).usingColorSpace(.sRGB)!
        let linear = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { component in
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        let luminance = linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
        let selectedText: Color = luminance > 0.179 ? .black : .white
        HStack(spacing: 1) {
            ForEach([false, true], id: \.self) { mode in
                Button { reviews = mode } label: {
                    Text(mode ? "Reviews" : "Changes")
                        .font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity).frame(height: 26)
                        .foregroundStyle(reviews == mode ? selectedText : Color(reviewHex: palette.foreground))
                        .background(reviews == mode ? accent : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(reviews == mode ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Color(reviewHex: palette.panel), in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Color(reviewHex: palette.border), lineWidth: 1) }
        .accessibilityElement(children: .contain).accessibilityLabel("Browse")
    }
}

private struct RepositorySidebar: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(store.browsingProjects ? "Projects" : store.project?.name ?? "Projects")
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { store.openFolder() } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(.borderless)
                    .help("Open a folder (⌘O)")
                    .accessibilityLabel("Open Folder")
            }
            // The picker's bezel lines up with the row selection; text and icons share a 17 pt edge.
            .padding(.horizontal, 10).frame(height: 46)
            Divider()
            if store.browsingProjects {
                ProjectBrowser(store: store)
            } else {
            Button { store.showProjects() } label: {
                Label("Projects", systemImage: "arrow.up")
                    .font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 17).frame(height: 38).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Up to Projects")
            Divider()
            List(selection: Binding(get: { store.pendingRepositoryID ?? store.selectedRepositoryID }, set: { value in
                if let value { Task { await store.selectRepository(value) } }
            })) {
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

