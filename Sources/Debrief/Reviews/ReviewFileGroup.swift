import SwiftUI

struct ReviewFileGroup: View {
    @Bindable var store: WorkspaceStore
    let review: ReviewRecord
    @Binding var collapsed: Bool
    let disclosureAction: Int
    let expandAll: Bool
    @Environment(\.openSettings) private var openSettings
    @State private var collapsedProposals: Set<String> = []
    @State private var collapsedUnassigned = false
    // Each proposal retains its folders; nil tracks the capture or unassigned files.
    @State private var expandedFolders: [String?: Set<ChangeTreeNode.ID>] = [:]

    private var unassignedFiles: [ReviewFile] {
        let assigned = Set(review.proposals.flatMap(\.blockIDs))
        return review.files.filter { $0.blocks.contains { !assigned.contains($0.id) } }
    }

    var body: some View {
        let statistics = store.reviewFileStatistics(review)
        let total = store.totalLineStatistics(statistics)
        Group {
            ReviewGroupHeader(title: review.title, fileCount: review.files.count, statistics: total,
                collapsed: $collapsed, identifier: "toggle-review-group-\(review.groupID)") {
                Menu {
                    Button("All changes") { selectProposal(nil) }
                    Divider()
                    Button("Copy update prompt") {
                        let prompt = "$debrief Update the review \"\(review.title)\" (\(review.id), revision \(review.revision)) using only changes authored in this chat. Preserve unrelated work and existing notes for unchanged blocks."
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(prompt, forType: .string)
                    }
                    let current = store.currentRepositoryReviews.first { $0.groupID == review.groupID }
                    if let current, current.id != review.id {
                        Button("Return to current review") { Task { try? await store.showReview(current.id) } }
                    }
                    let older = store.repositoryReviews.filter { $0.groupID == review.groupID && $0.id != review.id }
                    if !older.isEmpty {
                        Menu("Previous versions") {
                            ForEach(older.prefix(10)) { summary in
                                Button("\(summary.createdAt) · \(summary.title)") { Task { try? await store.showReview(summary.id) } }
                            }
                        }
                    }
                    Button("All saved reviews…") { store.settingsTab = "reviews"; openSettings() }
                    Divider()
                    ReviewLifecycleActions(store: store, reviewID: review.id)
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Options for \(review.title)")
            }
            .selectionDisabled().listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 8))
            if !collapsed {
                ForEach(review.proposals) { proposal in
                    ReviewProposalFiles(store: store, review: review, proposal: proposal, files: review.files(in: proposal.id),
                        collapsed: Binding(get: { collapsedProposals.contains(proposal.id) }, set: { value in
                            if value { collapsedProposals.insert(proposal.id) } else { collapsedProposals.remove(proposal.id) }
                        }), expandedFolders: folders(for: proposal.id))
                }
                if review.proposals.isEmpty || !unassignedFiles.isEmpty {
                    ReviewProposalFiles(store: store, review: review, proposal: nil,
                        files: review.proposals.isEmpty ? review.files : unassignedFiles,
                        collapsed: $collapsedUnassigned, expandedFolders: folders(for: nil))
                }
            }
        }
        .onChange(of: disclosureAction) {
            collapsedProposals = expandAll ? [] : Set(review.proposals.map(\.id))
            collapsedUnassigned = !expandAll
            for proposalID in [nil] + review.proposals.map({ Optional($0.id) }) {
                let ids = folderIDs(in: review.files(in: proposalID))
                if expandAll { expandedFolders[proposalID, default: []].formUnion(ids) }
                else { expandedFolders[proposalID, default: []].subtract(ids) }
            }
        }
        .onChange(of: store.filter, initial: true) {
            if !store.filter.isEmpty {
                for proposalID in [nil] + review.proposals.map({ Optional($0.id) }) {
                    expandedFolders[proposalID, default: []].formUnion(folderIDs(in: review.files(in: proposalID)))
                }
            }
        }
        .onChange(of: store.selectedReviewFileID, initial: true) { revealSelection() }
        .onChange(of: store.selectedProposalID) { revealSelection() }
        .onChange(of: store.activeReview?.id) { revealSelection() }
    }

    private func folders(for proposalID: String?) -> Binding<Set<ChangeTreeNode.ID>> {
        Binding(get: { expandedFolders[proposalID] ?? [] }, set: { expandedFolders[proposalID] = $0 })
    }

    private func folderIDs(in files: [ReviewFile]) -> Set<ChangeTreeNode.ID> {
        Set(files.flatMap { file -> [ChangeTreeNode.ID] in
            var path = (file.path as NSString).deletingLastPathComponent
            var parents: [ChangeTreeNode.ID] = []
            while !path.isEmpty {
                parents.append(.directory(FileChange.ID(path: path, comparison: .combined)))
                path = (path as NSString).deletingLastPathComponent
            }
            return parents
        })
    }

    private func selectProposal(_ id: String?) {
        Task {
            do { try await store.showReview(review.id, proposalID: id) }
            catch is CancellationError { }
            catch { store.reviewError = error.localizedDescription }
        }
    }

    private func revealSelection() {
        guard store.activeReview?.id == review.id, let file = store.selectedReviewFile else { return }
        let proposalID = store.selectedProposalID
        if let proposalID { collapsedProposals.remove(proposalID) }
        else { collapsedUnassigned = false }
        var path = (file.path as NSString).deletingLastPathComponent
        while !path.isEmpty {
            expandedFolders[proposalID, default: []].insert(.directory(FileChange.ID(path: path, comparison: .combined)))
            path = (path as NSString).deletingLastPathComponent
        }
    }
}

private struct ReviewProposalFiles: View {
    @Bindable var store: WorkspaceStore
    let review: ReviewRecord
    let proposal: ProposedCommit?
    let files: [ReviewFile]
    @Binding var collapsed: Bool
    @Binding var expandedFolders: Set<ChangeTreeNode.ID>
    @State private var showingMessage = false

    private var visibleFiles: [ReviewFile] {
        files.filter { store.filter.isEmpty || $0.path.localizedStandardContains(store.filter) }
    }
    private var nested: Bool { !review.proposals.isEmpty }
    private var statistics: [String: LineChangeStats] {
        store.reviewFileStatistics(review, proposalID: proposal?.id, unassigned: proposal == nil && nested)
    }

    var body: some View {
        let statistics = self.statistics
        if nested {
            let title = proposal?.title ?? "Unassigned"
            let total = store.totalLineStatistics(statistics)
            ReviewGroupHeader(title: title, fileCount: files.count, statistics: total, collapsed: $collapsed,
                identifier: "toggle-review-proposal-\(review.groupID)-\(proposal.map { "commit-" + $0.id } ?? "unassigned")") {
                if let proposal {
                    Button { showingMessage = true } label: { Image(systemName: "doc.text").frame(width: 22, height: 24) }
                        .buttonStyle(.plain).help("Show full commit message")
                        .accessibilityLabel("Show commit message for \(proposal.title)")
                        .accessibilityIdentifier("show-commit-message-\(review.groupID)-\(proposal.id)")
                        .popover(isPresented: $showingMessage) {
                            VStack(alignment: .leading, spacing: 12) {
                                ScrollView {
                                    Text(proposal.message).font(.system(.body, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                                }.scrollIndicators(.visible)
                                Button("Copy commit message") {
                                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(proposal.message, forType: .string)
                                }.controlSize(.small)
                            }.foregroundStyle(.primary).padding(16).frame(width: 460, height: 300)
                        }
                }
            }
            .selectionDisabled().listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 8))
        }
        if !nested || !collapsed {
            if store.fileTree {
                ChangedFileTree(nodes: ChangeTreeNode.nodes(for: visibleFiles.map {
                    FileChange(file: ChangedFile(path: $0.path, originalPath: $0.oldPath, worktreeStatus: $0.status), comparison: .combined)
                }), statistics: statistics, expandedFolders: $expandedFolders, reviewID: review.id,
                    reviewFileIDs: Dictionary(uniqueKeysWithValues: visibleFiles.map { ($0.path, $0.id) }),
                    proposalID: proposal?.id, repositoryDirectory: review.repository, indentation: nested ? 8 : 0)
            } else {
                ForEach(visibleFiles.map { ScopedFileBrowserRow(item: $0, reviewID: review.id, proposalID: proposal?.id) }) { row in
                    let file = row.item
                    ChangedFileRow(change: FileChange(file: ChangedFile(path: file.path, originalPath: file.oldPath, worktreeStatus: file.status), comparison: .combined), statistics: statistics[file.path], repositoryDirectory: review.repository)
                        .tag(FileBrowserSelection.review(reviewID: review.id, fileID: file.id, proposalID: proposal?.id))
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: nested ? 20 : 12, bottom: 0, trailing: 8))
                        .help(file.path)
                }
            }
        }
    }
}

private struct ReviewGroupHeader<Actions: View>: View {
    let title: String
    let fileCount: Int
    let statistics: LineChangeStats
    @Binding var collapsed: Bool
    let identifier: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button { collapsed.toggle() } label: {
                Text(title)
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(title)
            .accessibilityLabel(title).accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            HStack(spacing: 6) {
                Button { collapsed.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold)).frame(width: 9)
                        Text("\(fileCount) \(fileCount == 1 ? "file" : "files")").monospacedDigit().fixedSize()
                        LineChangeBadge(stats: statistics)
                        Spacer(minLength: 0)
                    }.frame(height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title).accessibilityValue(collapsed ? "Collapsed" : "Expanded")
                .accessibilityIdentifier(identifier)
                actions()
            }
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}
