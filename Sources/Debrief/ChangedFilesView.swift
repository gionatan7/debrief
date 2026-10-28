// Compact source-control sections with independent staged and unstaged selections.
import SwiftUI

struct ChangedFilesView: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette
    @State private var trees: [Comparison: [ChangeTreeNode]] = [:]
    @State private var expandedFolders: Set<ChangeTreeNode.ID> = []

    var body: some View {
        VStack(spacing: 0) {
            // Icons and text continue the rows' columns: 26 pt icon edge, then 16 pt icon + 7 pt gap.
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).frame(width: 16)
                TextField("Filter files", text: $store.filter).textFieldStyle(.plain)
                if !store.filter.isEmpty {
                    Button { store.filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Clear file filter")
                }
                Toggle(isOn: $store.fileTree) { Image(systemName: "list.bullet.indent") }
                    .toggleStyle(IconToggleStyle())
                    .help(store.fileTree ? "Show files as list" : "Show files as tree")
                    .accessibilityLabel("Display files as tree")
                    .accessibilityIdentifier("toggle-file-tree")
            }
            .padding(.leading, 26).padding(.trailing, 10).frame(height: 46)
            Divider()
            if store.comparison == .baseline {
                HStack(spacing: 7) {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").foregroundStyle(.secondary).frame(width: 16)
                    TextField("Commit or branch", text: $store.baselineInput)
                        .textFieldStyle(.plain)
                        .onSubmit { Task { await store.selectComparison(.baseline, baseline: store.baselineInput) } }
                    Button("Compare") { Task { await store.selectComparison(.baseline, baseline: store.baselineInput) } }.controlSize(.small)
                }
                .padding(.leading, 26).padding(.trailing, 10).padding(.vertical, 12)
                Divider()
            }
            List(selection: Binding(get: { store.selectedChangeID }, set: { value in Task { await store.selectChange(value) } })) {
                ForEach(store.visibleSections) { section in
                    // A plain row, not a Section header: list and tree modes styled and indented headers differently.
                    HStack {
                        Text(section.title)
                        Spacer()
                        Text(section.changes.count, format: .number).monospacedDigit()
                    }
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(height: 28)
                    .accessibilityAddTraits(.isHeader)
                    .selectionDisabled()
                    .listRowSeparator(.hidden)
                    // Outline (tree) lists indent rows without a disclosure arrow by 9 pt more.
                    .listRowInsets(EdgeInsets(top: 0, leading: store.fileTree ? 1 : 10, bottom: 0, trailing: 8))
                    if store.fileTree {
                        ChangedFileTree(nodes: trees[section.comparison] ?? [], expandedFolders: $expandedFolders,
                                        revealMatches: !store.filter.isEmpty)
                    } else {
                        ForEach(section.changes) { change in
                            ChangedFileRow(change: change)
                                .tag(change.id)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                                .help(change.file.originalPath.map { "\($0) → \(change.file.path)" } ?? change.file.path)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.visible)
            .environment(\.defaultMinListRowHeight, 24)
            .overlay {
                if store.isLoadingFiles { ProgressView().controlSize(.small) }
                else if let error = store.fileError {
                    Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).padding(20)
                } else if store.files.isEmpty {
                    // A project without repositories is already explained in the sidebar.
                    if store.repository != nil {
                        ContentUnavailableView("No changes", systemImage: "checkmark.circle")
                    } else if !store.repositories.isEmpty {
                        ContentUnavailableView("Select a repository", systemImage: "shippingbox")
                    }
                } else if store.visibleFiles.isEmpty {
                    Text("No matching files").foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Text("\(store.visibleFiles.count) files")
                Spacer()
                if let repository = store.repository, repository.changes.contains(where: \.isConflicted) {
                    Label("Conflicts", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            .font(.caption).foregroundStyle(.secondary).padding(.leading, 26).padding(.trailing, 10).padding(.vertical, 12)
        }
        .background(Color(reviewHex: palette.sidebar))
        .onChange(of: store.visibleSections, initial: true) { if store.fileTree { rebuildTrees() } }
        .onChange(of: store.fileTree) { if store.fileTree { rebuildTrees() } }
        .onChange(of: store.selectedChangeID) { if store.fileTree { revealSelection() } }
        .onChange(of: store.selectedRepositoryID) { expandedFolders.removeAll() }
    }

    private func rebuildTrees() {
        trees = Dictionary(uniqueKeysWithValues: store.visibleSections.map { ($0.comparison, ChangeTreeNode.nodes(for: $0.changes)) })
        revealSelection()
    }

    private func revealSelection() {
        guard let selection = store.selectedChangeID else { return }
        var path = (selection.path as NSString).deletingLastPathComponent
        while !path.isEmpty {
            expandedFolders.insert(.directory(FileChange.ID(path: path, comparison: selection.comparison)))
            path = (path as NSString).deletingLastPathComponent
        }
    }
}

private struct ChangedFileTree: View {
    let nodes: [ChangeTreeNode]
    @Binding var expandedFolders: Set<ChangeTreeNode.ID>
    let revealMatches: Bool

    var body: some View {
        ForEach(nodes) { node in
            if let change = node.change {
                ChangedFileRow(change: change, showPath: false)
                    .tag(change.id)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                    .help(change.file.originalPath.map { "\($0) → \(change.file.path)" } ?? change.file.path)
            } else {
                DisclosureGroup(isExpanded: Binding(
                    get: { revealMatches || expandedFolders.contains(node.id) },
                    set: { if $0 { expandedFolders.insert(node.id) } else { expandedFolders.remove(node.id) } }
                )) {
                    ChangedFileTree(nodes: node.children, expandedFolders: $expandedFolders, revealMatches: revealMatches)
                } label: {
                    Label(node.name, systemImage: "folder")
                        .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                        .frame(height: 24).help(node.path)
                        .selectionDisabled()
                }
                .listRowSeparator(.hidden)
            }
        }
    }
}

private struct ChangedFileRow: View {
    let change: FileChange
    var showPath = true

    private var statusColor: Color {
        switch change.status {
        case "D": .red
        case "A", "U": .green
        case "!": .orange
        default: .yellow
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            FileTypeIcon(name: change.file.name)
                .frame(width: 16)
                .accessibilityHidden(true)
            HStack(spacing: 6) {
                Text(change.file.name)
                    .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    .layoutPriority(1)
                if showPath && !change.file.parent.isEmpty {
                    Text(change.file.parent)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
                Spacer(minLength: 0)
            }
            Text(change.status)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(statusColor).frame(width: 12)
        }
        .frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("change-\(change.comparison.rawValue)-\(change.file.path)")
    }
}

private struct FileTypeIcon: View {
    let name: String

    var body: some View {
        switch (name as NSString).pathExtension {
        case "java":
            Text("J").font(.system(size: 15, weight: .bold, design: .rounded)).foregroundStyle(.red)
        case "ts", "tsx":
            Text("TS").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.cyan)
        case "js", "jsx", "mjs", "cjs":
            Text("JS").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.yellow)
        case "json":
            Text("{}").font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(.yellow)
        case "xml", "html", "svg":
            Text("<>").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(.orange)
        case "md":
            Text("MD").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.cyan)
        case "swift":
            Image(systemName: "swift").foregroundStyle(.orange)
        case "css":
            Text("#").font(.system(size: 14, weight: .semibold)).foregroundStyle(.blue)
        default:
            Image(systemName: "doc.text").font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
}
