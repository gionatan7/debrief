// Compact source-control sections with independent staged and unstaged selections.
import SwiftUI

enum FileBrowserSelection: Hashable {
    case change(FileChange.ID)
    case review(reviewID: String, fileID: String, proposalID: String? = nil)
}

/// A captured file can appear in several commits; native List identity must include that scope too.
struct ScopedFileBrowserRow<Item: Identifiable>: Identifiable {
    struct ID: Hashable {
        let reviewID: String?
        let proposalID: String?
        let itemID: Item.ID
    }
    let item: Item
    let reviewID: String?
    let proposalID: String?
    var id: ID { ID(reviewID: reviewID, proposalID: proposalID, itemID: item.id) }
}

struct ChangedFilesView: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette
    @State private var trees: [Comparison: [ChangeTreeNode]] = [:]
    @State private var visibleTreeRows: [Comparison: [ChangeTreeNode.Row]] = [:]
    @State private var disclosure = FileBrowserDisclosureState()
    @State private var folderIDs: Set<ChangeTreeNode.ID> = []
    @State private var treeRepositoryID: String?
    @State private var reviewDisclosureAction = 0
    @State private var expandReviewItems = false
    @State private var collapsedReviewGroups: Set<String> = []

    private var sections: [ChangeSection] {
        guard store.reviewMode else { return store.visibleSections }
        let changes = store.reviewFiles.filter { store.filter.isEmpty || $0.path.localizedStandardContains(store.filter) }.map {
            FileChange(file: ChangedFile(path: $0.path, originalPath: $0.oldPath, worktreeStatus: $0.status), comparison: .combined)
        }
        return changes.isEmpty ? [] : [ChangeSection(comparison: .combined, changes: changes)]
    }

    private var selection: FileChange.ID? {
        store.reviewMode ? store.selectedReviewFile.map { FileChange.ID(path: $0.path, comparison: .combined) } : store.selectedChangeID
    }

    private var fileCount: Int {
        store.reviewMode ? store.reviewGroups.reduce(0) { total, review in
            total + review.files
                .filter { store.filter.isEmpty || $0.path.localizedStandardContains(store.filter) }.count
        } : store.visibleFiles.count
    }

    private var allCollapsed: Bool {
        store.reviewMode ? store.reviewGroups.allSatisfy { collapsedReviewGroups.contains($0.groupID) }
            : disclosure.expandedFolders.isDisjoint(with: folderIDs)
    }

    private var stagedPaths: Set<String> {
        Set(store.changeSections.first { $0.comparison == .staged }?.changes.map { $0.file.path } ?? [])
    }

    var body: some View {
        let statistics = store.fileBrowserStatistics
        VStack(spacing: 0) {
            // Icons and text continue the rows' columns: 26 pt icon edge, then 16 pt icon + 7 pt gap.
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).frame(width: 16)
                TextField("Filter files", text: $store.filter).textFieldStyle(.plain)
                if !store.filter.isEmpty {
                    Button { store.filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(ToolbarCommandStyle())
                        .accessibilityLabel("Clear file filter")
                }
                Toggle(isOn: $store.fileTree) { Image(systemName: "list.bullet.indent") }
                    .toggleStyle(IconToggleStyle())
                    .help(store.fileTree ? "Show files as list" : "Show files as tree")
                    .accessibilityLabel("Display files as tree")
                    .accessibilityIdentifier("toggle-file-tree")
                Toggle(isOn: $store.buildMode) { Image(systemName: "hammer") }
                    .toggleStyle(IconToggleStyle())
                    .help("Build mode: estimate code lines without supported-language comments, blank lines or TypeScript types. Totals exclude tests.")
                    .accessibilityLabel("Build mode")
                    .accessibilityIdentifier("toggle-build-mode")
                BrowserDisclosureButton(isCollapsed: allCollapsed,
                    isEnabled: store.reviewMode ? !store.reviewGroups.isEmpty : store.fileTree && !folderIDs.isEmpty,
                    identifier: "toggle-all-file-folders",
                    disabledHelp: store.fileTree ? "No folders to expand or collapse" : "Staged and Changes collapse independently") {
                    if store.reviewMode {
                        expandReviewItems = allCollapsed
                        let groups = Set(store.reviewGroups.map(\.groupID))
                        if expandReviewItems { collapsedReviewGroups.subtract(groups) }
                        else { collapsedReviewGroups.formUnion(groups) }
                        reviewDisclosureAction += 1
                    } else if allCollapsed { disclosure.expandedFolders.formUnion(folderIDs) }
                    else { disclosure.expandedFolders.subtract(folderIDs) }
                }
            }
            .padding(.leading, 26).padding(.trailing, 10).frame(height: 46)
            Divider()
            List(selection: Binding<FileBrowserSelection?>(get: {
                if store.reviewMode, let review = store.activeReview, let file = store.selectedReviewFile { return .review(reviewID: review.id, fileID: file.id, proposalID: store.selectedProposalID) }
                return visibleSelection.map(FileBrowserSelection.change)
            }, set: { value in
                // AppKit can clear the old row while replacing a repository's rows.
                // The store owns empty-state selection; don't replay that transient deselection.
                if let value {
                    switch value {
                    case let .review(reviewID, fileID, proposalID):
                        guard store.activeReview?.id != reviewID || store.selectedReviewFileID != fileID || store.selectedProposalID != proposalID else { return }
                        Task { do { try await store.showReview(reviewID, proposalID: proposalID, fileID: fileID) } catch is CancellationError { } catch { store.reviewError = error.localizedDescription } }
                    case let .change(value) where store.changeSections.contains(where: { $0.changes.contains { $0.id == value } }):
                        Task { await store.selectChange(value) }
                    default: break
                    }
                }
            })) {
                if store.reviewMode {
                    ForEach(store.reviewGroups, id: \.groupID) { review in
                        ReviewFileGroup(store: store, review: review,
                            collapsed: Binding(get: { collapsedReviewGroups.contains(review.groupID) }, set: { value in
                                if value { collapsedReviewGroups.insert(review.groupID) } else { collapsedReviewGroups.remove(review.groupID) }
                            }), disclosureAction: reviewDisclosureAction, expandAll: expandReviewItems)
                    }
                } else {
                ForEach(sections) { section in
                    let total = store.reviewMode ? store.reviewFiles.count : store.changeSections.first { $0.comparison == section.comparison }?.changes.count ?? section.changes.count
                    // A plain row, not a Section header: list and tree modes styled and indented headers differently.
                    Button {
                        if disclosure.collapsedSections.contains(section.comparison) { disclosure.collapsedSections.remove(section.comparison) }
                        else { disclosure.collapsedSections.insert(section.comparison) }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: disclosure.collapsedSections.contains(section.comparison) ? "chevron.right" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold)).frame(width: 9)
                            Text("\(section.title) (\(total))").monospacedDigit()
                            Spacer()
                            if store.reviewMode {
                                LineChangeBadge(stats: store.reviewStatistics(proposalID: store.selectedProposalID))
                            } else if let counts = statistics[section.comparison] {
                                LineChangeBadge(stats: store.totalLineStatistics(counts)).help(store.excludesTestsFromTotals
                                    ? "Total line changes excluding test files, including files hidden by the filter"
                                    : "Total line changes in this comparison, including files hidden by the filter")
                            }
                        }
                        .frame(height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityValue(disclosure.collapsedSections.contains(section.comparison) ? "Collapsed" : "Expanded")
                    .accessibilityIdentifier("toggle-file-section-\(section.comparison.controlName)")
                    .contextMenu {
                        if let directory = store.repository?.directory,
                           section.comparison == .staged || section.comparison == .unstaged {
                            let paths = Set(section.changes.filter { !$0.file.isConflicted }.map { $0.file.path })
                            StageFilesButton(paths: paths, staged: section.comparison == .unstaged,
                                             directory: directory, label: store.filter.isEmpty ? "All Files" : "Matching Files")
                        }
                    }
                    .selectionDisabled()
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                    if store.fileTree {
                        ChangedFileTree(nodes: !disclosure.collapsedSections.contains(section.comparison) && treeRepositoryID == store.selectedRepositoryID ? trees[section.comparison] ?? [] : [],
                                        statistics: statistics[section.comparison] ?? [:], expandedFolders: $disclosure.expandedFolders,
                                        repositoryDirectory: store.repository?.directory,
                                        precomputedRows: !disclosure.collapsedSections.contains(section.comparison) && treeRepositoryID == store.selectedRepositoryID ? visibleTreeRows[section.comparison] : [])
                    } else {
                        ForEach(disclosure.collapsedSections.contains(section.comparison) ? [] : section.changes) { change in
                            ChangedFileRow(change: change, statistics: statistics[change.comparison]?[change.file.path], repositoryDirectory: store.repository?.directory)
                                .tag(FileBrowserSelection.change(change.id))
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                                .help(change.file.originalPath.map { "\($0) → \(change.file.path)" } ?? change.file.path)
                        }
                    }
                }
                }
            }
            .id(store.selectedRepositoryID)
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.visible)
            .environment(\.defaultMinListRowHeight, 24)
            .overlay {
                if store.reviewMode {
                    if store.isLoadingReview && store.activeReview == nil { ProgressView().controlSize(.small) }
                    else if store.reviewGroups.isEmpty { Text("No reviews").foregroundStyle(.secondary) }
                    else if store.reviewGroups.allSatisfy({ $0.files.isEmpty }) { Text("No captured changes").foregroundStyle(.secondary) }
                    else if fileCount == 0 { Text("No matching files").foregroundStyle(.secondary) }
                } else if store.isLoadingFiles { ProgressView().controlSize(.small) }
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
                Group {
                    Text("\(fileCount) files")
                    if let progress = store.buildCountProgress {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.small)
                            Text("\(progress.completed)/\(progress.total)").monospacedDigit()
                        }
                        .help("Calculating Build line counts")
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Calculating Build line counts")
                        .accessibilityValue("\(progress.completed) of \(progress.total) files")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !store.reviewMode, let repository = store.repository, repository.changes.contains(where: \.isConflicted) {
                    Label("Conflicts", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                if !store.reviewMode, !store.comparison.usesBase, let repository = store.repository {
                    CommitStagedButton(store: store, repository: repository)
                }
            }
            .padding(.leading, 26).padding(.trailing, 10).padding(.vertical, 12)
            if store.reviewMode { Divider(); ReviewNavigationFooter(store: store) }
        }
        .background(Color(reviewHex: palette.sidebar))
        .environment(store)
        .onChange(of: sections, initial: true) { if store.fileTree { rebuildTrees(revealCurrentSelection: trees.isEmpty) } }
        .onChange(of: store.fileTree) { if store.fileTree { rebuildTrees(revealCurrentSelection: true) } }
        .onChange(of: selection) { if store.fileTree { revealSelection() } }
        .onChange(of: store.selectedRepositoryID) {
            if store.fileTree { rebuildTrees(revealCurrentSelection: true) }
            else { disclosure.resetFolders(); trees = [:]; visibleTreeRows = [:]; folderIDs = []; treeRepositoryID = nil }
        }
        .onChange(of: disclosure.expandedFolders) {
            if store.fileTree { updateVisibleTreeRows() }
        }
        .onChange(of: store.changeSections, initial: true) {
            disclosure.observeStagedFiles(stagedPaths, repositoryID: store.selectedRepositoryID, reveal: store.fileTree)
        }
    }

    private var visibleSelection: FileChange.ID? {
        guard let selection,
              !disclosure.collapsedSections.contains(selection.comparison),
              store.filter.isEmpty || selection.path.localizedStandardContains(store.filter) else { return nil }
        if store.fileTree {
            guard treeRepositoryID == store.selectedRepositoryID else { return nil }
            var path = (selection.path as NSString).deletingLastPathComponent
            while !path.isEmpty {
                guard disclosure.expandedFolders.contains(.directory(FileChange.ID(path: path, comparison: selection.comparison))) else { return nil }
                path = (path as NSString).deletingLastPathComponent
            }
        }
        return selection
    }

    private func rebuildTrees(revealCurrentSelection: Bool = false) {
        let changedRepository = treeRepositoryID != store.selectedRepositoryID
        if changedRepository {
            disclosure.resetFolders()
            treeRepositoryID = store.selectedRepositoryID
        }
        trees = Dictionary(uniqueKeysWithValues: sections.map { ($0.comparison, ChangeTreeNode.nodes(for: $0.changes)) })
        var directories: Set<ChangeTreeNode.ID> = []
        var pending = trees.values.flatMap { $0 }
        while let node = pending.popLast() {
            if node.change == nil {
                directories.insert(node.id)
                pending.append(contentsOf: node.children)
            }
        }
        folderIDs = directories
        // Keep each mode's folder state when switching between live changes and captures.
        disclosure.observeStagedFiles(stagedPaths, repositoryID: store.selectedRepositoryID, reveal: true)
        if !store.filter.isEmpty { disclosure.expandedFolders.formUnion(directories) }
        else if revealCurrentSelection || changedRepository { revealSelection() }
        updateVisibleTreeRows()
    }

    private func updateVisibleTreeRows() {
        visibleTreeRows = trees.mapValues { ChangeTreeNode.visibleRows(in: $0, expanded: disclosure.expandedFolders) }
    }

    private func revealSelection() {
        guard let selection else { return }
        var path = (selection.path as NSString).deletingLastPathComponent
        while !path.isEmpty {
            disclosure.expandedFolders.insert(.directory(FileChange.ID(path: path, comparison: selection.comparison)))
            path = (path as NSString).deletingLastPathComponent
        }
    }
}

struct ChangedFileTree: View {
    let nodes: [ChangeTreeNode]
    let statistics: [String: LineChangeStats]
    @Binding var expandedFolders: Set<ChangeTreeNode.ID>
    var reviewID: String? = nil
    var reviewFileIDs: [String: String] = [:]
    var proposalID: String? = nil
    var repositoryDirectory: String? = nil
    var indentation: CGFloat = 0
    var precomputedRows: [ChangeTreeNode.Row]? = nil

    var body: some View {
        let rows = precomputedRows ?? ChangeTreeNode.visibleRows(in: nodes, expanded: expandedFolders)
        ForEach(rows.map {
            ScopedFileBrowserRow(item: $0, reviewID: reviewID, proposalID: proposalID)
        }) { scoped in
            let row = scoped.item
            if let change = row.change {
                ChangedFileRow(change: change, statistics: statistics[change.file.path], showPath: false, repositoryDirectory: repositoryDirectory)
                    .tag(reviewID.flatMap { review in reviewFileIDs[change.file.path].map { FileBrowserSelection.review(reviewID: review, fileID: $0, proposalID: proposalID) } } ?? .change(change.id))
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 26 + indentation + CGFloat(row.depth) * 16, bottom: 0, trailing: 8))
                    .help(change.file.originalPath.map { "\($0) → \(change.file.path)" } ?? change.file.path)
            } else {
                Button {
                    if expandedFolders.contains(row.id) { expandedFolders.remove(row.id) }
                    else { expandedFolders.insert(row.id) }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: expandedFolders.contains(row.id) ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).frame(width: 9)
                        Image(systemName: "folder").frame(width: 16)
                        Text(row.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 12)).frame(height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).selectionDisabled()
                .help(row.path).accessibilityLabel(row.name)
                .accessibilityValue(expandedFolders.contains(row.id) ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("folder-\(row.comparison.rawValue)-\(row.path)")
                .contextMenu {
                    if reviewID == nil, let directory = repositoryDirectory,
                       row.comparison == .staged || row.comparison == .unstaged {
                        let descendants = nodes.flatMap { $0.filePaths(in: row.path) }
                        StageFilesButton(paths: Set(descendants), staged: row.comparison == .unstaged,
                                         directory: directory, label: "Files in Folder")
                        Divider()
                    }
                    FileRowContextMenu(path: row.path, repositoryDirectory: repositoryDirectory)
                }
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 10 + indentation + CGFloat(row.depth) * 16, bottom: 0, trailing: 8))
            }
        }
    }
}

struct ChangedFileRow: View {
    let change: FileChange
    let statistics: LineChangeStats?
    var showPath = true
    var repositoryDirectory: String? = nil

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
            if let statistics, !statistics.isBinary {
                HStack(spacing: 5) {
                    if let estimate = statistics.buildEstimate {
                        BuildDeltaBadge(estimate: estimate, isMuted: TestFilePath.matches(change.file.path))
                    } else {
                        Text("\(statistics.delta > 0 ? "+" : "")\(statistics.delta)")
                            .foregroundStyle(.secondary)
                            .help("\(statistics.additions) lines added, \(statistics.deletions) lines removed")
                    }
                }.font(.system(size: 11, design: .monospaced)).fixedSize()
            }
            Text(change.status)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(statusColor).frame(width: 12)
            if let directory = repositoryDirectory, !change.file.isConflicted,
               change.comparison == .staged || change.comparison == .unstaged {
                StageFilesButton(paths: [change.file.path], staged: change.comparison == .unstaged,
                                 directory: directory, label: "File")
                    .labelStyle(.iconOnly)
                    .buttonStyle(ToolbarCommandStyle())
            }
        }
        .frame(height: 24)
        .contentShape(Rectangle())
        .contextMenu { FileRowContextMenu(path: change.file.path, repositoryDirectory: repositoryDirectory, comparison: change.comparison, allowsDiscard: !change.file.isSubmodule, originalPath: change.file.indexStatus == "R" || change.file.worktreeStatus == "R" ? change.file.originalPath : nil) }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("change-\(change.comparison.rawValue)-\(change.file.path)")
    }
}

private extension ChangeTreeNode {
    func filePaths(in folder: String) -> [String] {
        guard path == folder || path.hasPrefix(folder + "/") || folder.hasPrefix(path + "/") else { return [] }
        if let change { return change.file.isConflicted ? [] : [change.file.path] }
        return children.flatMap { $0.filePaths(in: folder) }
    }
}

private struct StageFilesButton: View {
    @Environment(WorkspaceStore.self) private var store
    let paths: Set<String>
    let staged: Bool
    let directory: String
    let label: String

    var body: some View {
        let title = (staged ? "Stage " : "Unstage ") + label
        Button {
            Task { await store.setStaged(paths, staged: staged, directory: directory) }
        } label: {
            Label(title, systemImage: staged ? "plus.circle" : "minus.circle")
        }
        .disabled(paths.isEmpty || store.fileActionsDisabled || store.pendingRepositoryID != nil)
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct FileRowContextMenu: View {
    @Environment(WorkspaceStore.self) private var store
    let path: String
    let repositoryDirectory: String?
    var comparison: Comparison?
    var allowsDiscard = false
    var originalPath: String?
    private var url: URL? { repositoryDirectory.map { URL(fileURLWithPath: $0).appendingPathComponent(path).standardizedFileURL } }

    var body: some View {
        Button("Show in Finder") {
            guard var target = url else { return }
            // Deleted files can still reveal the nearest existing containing folder.
            while !FileManager.default.fileExists(atPath: target.path), target.path != "/" {
                target.deleteLastPathComponent()
            }
            NSWorkspace.shared.activateFileViewerSelecting([target])
        }.disabled(url == nil)
        Divider()
        Button("Copy filename") { copy((path as NSString).lastPathComponent) }
        Button("Copy relative path") { copy(path) }
        Button("Copy full path") { if let url { copy(url.path) } }.disabled(url == nil)
        if let comparison {
            Button("Copy Debrief link") {
                if let repositoryDirectory, let link = DebriefLink.url(worktree: repositoryDirectory, file: path, comparison: comparison, baseline: store.baselineReference, includeUncommitted: store.includeUncommitted) {
                    copy(link.absoluteString)
                }
            }.disabled(repositoryDirectory == nil)
        }
        if let directory = repositoryDirectory, let comparison,
           comparison == .staged || comparison == .unstaged {
            Divider()
            StageFilesButton(paths: [path], staged: comparison == .unstaged, directory: directory, label: "File")
        }
        Divider()
        if allowsDiscard {
            Button("Discard changes", role: .destructive) {
                if let repositoryDirectory { Task { await store.discardFile(path: path, originalPath: originalPath, repositoryDirectory: repositoryDirectory) } }
            }
            .disabled(store.fileActionsDisabled || repositoryDirectory.flatMap { try? FileDiscardService.fileURL(path: path, repositoryDirectory: $0, allowMissing: true) } == nil)
            .help("Move the current version to Trash and restore the committed version, including staging. Undo restores both.")
        }
        Button(store.undoDiscardTitle) { Task { await store.undoFileDiscard() } }
            .disabled(!store.canUndoDiscard)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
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
