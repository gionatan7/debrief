import SwiftUI

struct ReviewNavigator: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette
    @State private var showingValidation = false

    var body: some View {
        VStack(spacing: 0) {
            Picker("Review", selection: Binding(get: { store.activeReview?.id }, set: { id in
                if let id { Task { do { try await store.showReview(id) } catch is CancellationError { } catch { store.reviewError = error.localizedDescription } } }
            })) {
                Text("Choose a review").tag(nil as String?)
                ForEach(store.reviewSummaries) { review in Text(review.title).tag(Optional(review.id)) }
            }
            .labelsHidden().padding(.horizontal, 10).frame(height: 46).accessibilityLabel("Review")
            Divider()
            if let review = store.activeReview {
                List(selection: Binding(get: { store.selectedProposalID }, set: { id in
                    Task { do { try await store.showReview(review.id, proposalID: id) } catch is CancellationError { } catch { store.reviewError = error.localizedDescription } }
                })) {
                    Text("All captured changes").tag(nil as String?)
                    Section("Proposed commits") {
                        ForEach(Array(review.proposals.enumerated()), id: \.element.id) { index, proposal in
                            HStack(alignment: .top, spacing: 8) {
                                Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                Text(proposal.title).lineLimit(3)
                            }
                            .font(.system(size: 12)).padding(.vertical, 4).tag(Optional(proposal.id))
                        }
                    }
                }
                .frame(minHeight: 100, idealHeight: 180, maxHeight: 260)
                .scrollContentBackground(.hidden)
                Divider()
                List(selection: Binding(get: { store.selectedReviewFileID }, set: { id in
                    store.selectedReviewFileID = id
                    Task { do { try await store.loadReviewDocument() } catch is CancellationError { } catch { store.reviewError = error.localizedDescription } }
                })) {
                    Section("Files") {
                        ForEach(store.reviewFiles) { file in
                            Label(file.path, systemImage: "doc.text")
                                .font(.system(size: 12)).lineLimit(2).truncationMode(.middle).tag(Optional(file.id))
                        }
                    }
                }
                .scrollContentBackground(.hidden).scrollIndicators(.visible)
                Divider()
                HStack {
                    Text("\(review.explanations.count) / \(review.files.reduce(0) { $0 + $1.blocks.count }) explained")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    ReviewStorageMenu(store: store, reviewID: review.id)
                    Button("Validate") { Task { await store.validateReview(); showingValidation = true } }.controlSize(.small)
                        .popover(isPresented: $showingValidation) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 10) {
                                    if let validation = store.reviewValidation {
                                        Text(validation.complete ? "Complete" : "Needs attention").fontWeight(.semibold)
                                        ForEach(validation.issues, id: \.self) { Text($0).foregroundStyle(.orange) }
                                    }
                                    if let error = store.reviewError { Text(error).foregroundStyle(.orange) }
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(16).textSelection(.enabled)
                            }.frame(width: 420, height: 240)
                        }
                }.padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 12)
            } else {
                ContentUnavailableView("No review selected", systemImage: "text.bubble", description: Text("Create a review with the Debrief CLI."))
            }
        }
        .background(Color(reviewHex: palette.sidebar))
        .task { await store.reloadReviews() }
    }
}

struct ReviewDetail: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette
    @State private var explanation: ReviewNotePresentation?
    @State private var hoverDismissTask: Task<Void, Never>?

    private struct ReviewNotePresentation: Identifiable {
        let id: String
        let anchor: CGRect
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(store.reviewTab == "screenshots" ? "Screenshots" : store.reviewDocument?.path ?? store.activeReview?.title ?? "Review")
                    .font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Picker("Review tab", selection: $store.reviewTab) {
                    Text("Diff").tag("diff")
                    Text("Screenshots").tag("screenshots")
                }.labelsHidden().pickerStyle(.segmented).frame(width: 185)
                if store.reviewTab == "diff" {
                    CopyPromptMenu(store: store)
                    Picker("Diff layout", selection: $store.unified) {
                        Text("Split").tag(false); Text("Unified").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 132)
                    Toggle(isOn: $store.collapseUnchanged) { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                        .toggleStyle(IconToggleStyle()).help("Collapse Unchanged Regions").accessibilityLabel("Collapse Unchanged Regions")
                    Toggle(isOn: $store.wrap) { Image(systemName: "arrow.turn.down.left") }
                        .toggleStyle(IconToggleStyle()).help("Wrap lines").accessibilityLabel("Wrap lines")
                }
            }
            .padding(.horizontal, 14).frame(height: 46).background(Color(reviewHex: palette.panel))
            Divider()
            if let proposal = store.activeReview?.proposals.first(where: { $0.id == store.selectedProposalID }) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(proposal.purpose).font(.callout).textSelection(.enabled)
                    if proposal.message != proposal.title {
                        DisclosureGroup("Commit message") {
                            Text(proposal.message).font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        }.font(.caption)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12).background(Color(reviewHex: palette.panel))
                Divider()
            }
            if let error = store.reviewError {
                Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            if store.reviewTab == "screenshots" {
                ReviewScreenshots(store: store)
            } else {
                VSplitView {
                    diff.frame(minHeight: 200)
                    ReviewCommentPanel(store: store)
                        .frame(minHeight: store.reviewCommentsExpanded ? 140 : 36,
                               idealHeight: store.reviewCommentsExpanded ? 220 : 36,
                               maxHeight: store.reviewCommentsExpanded ? 420 : 36)
                }
            }
        }.background(Color(reviewHex: palette.background))
            .onChange(of: store.selectedReviewFileID) { dismissHover() }
            .onChange(of: store.selectedProposalID) { dismissHover() }
            .onChange(of: store.reviewTab) { dismissHover() }
            .onDisappear { dismissHover() }
    }

    private var diff: some View {
        ZStack {
            DiffWebView(document: store.reviewDocument, unified: store.unified, wrap: store.wrap,
                        collapseUnchanged: store.collapseUnchanged, theme: store.theme, preserveContent: false,
                        navigationRequest: store.navigationRequest, navigationDirection: store.navigationDirection,
                        hints: store.reviewHints, focusLine: store.reviewFocusLine, focusRequest: store.reviewFocusRequest,
                        onSelectBlock: { id, anchor in
                store.selectReviewBlock(id, reveal: false)
                showHover(id, anchor: anchor)
            }, onHoverBlock: { showHover($0, anchor: $1) }, onEndHover: scheduleHoverDismiss,
                        onVisibleBlock: { store.selectReviewBlock($0, reveal: false) }) { store.reviewError = $0 }
            if let notice = store.reviewDocument?.notice {
                ContentUnavailableView("File-level change", systemImage: "doc", description: Text(notice))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(reviewHex: palette.background))
            } else if store.reviewDocument == nil {
                ContentUnavailableView("Select a captured file", systemImage: "doc.text.magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(reviewHex: palette.background))
            }
        }
        .popover(item: $explanation, attachmentAnchor: .rect(.rect(explanation?.anchor ?? .zero)), arrowEdge: .leading) { selection in
            if let block = store.reviewBlocks.first(where: { $0.id == selection.id }) {
                ReviewExplanationPopup(store: store, block: block)
                    .onHover { inside in
                        if inside { hoverDismissTask?.cancel() }
                        else { scheduleHoverDismiss() }
                    }
            }
        }
    }

    private func showHover(_ id: String, anchor: CGRect) {
        guard store.reviewBlocks.contains(where: { $0.id == id }) else { return }
        hoverDismissTask?.cancel()
        explanation = ReviewNotePresentation(id: id, anchor: anchor)
    }

    private func scheduleHoverDismiss() {
        guard explanation != nil else { return }
        hoverDismissTask?.cancel()
        hoverDismissTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            explanation = nil
        }
    }

    private func dismissHover() { hoverDismissTask?.cancel(); explanation = nil }
}

private struct ReviewCommentPanel: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        let block = store.currentReviewBlock
        let comments = store.reviewComments
        let index = comments.firstIndex { $0.block.id == block?.id }
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { store.reviewCommentsExpanded.toggle() } label: {
                    Label("Explanation", systemImage: store.reviewCommentsExpanded ? "chevron.down" : "chevron.right")
                }.buttonStyle(.plain).accessibilityLabel(store.reviewCommentsExpanded ? "Collapse explanation panel" : "Expand explanation panel")
                if let block {
                    Text(block.fileLevel ? "File change" : "Line \(store.reviewHints.first { $0.id == block.id }?.line ?? block.newStart)")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let index { Text("\(index + 1) / \(comments.count)").monospacedDigit().foregroundStyle(.secondary) }
                Button { navigate(-1) } label: { Image(systemName: "chevron.left") }
                    .disabled(index == nil || index == 0).help("Previous comment").accessibilityLabel("Previous comment")
                Button { navigate(1) } label: { Image(systemName: "chevron.right") }
                    .disabled(index == nil || index == comments.count - 1).help("Next comment").accessibilityLabel("Next comment")
                if let block { CopyBlockPromptButton(store: store, blockID: block.id) }
            }.font(.system(size: 12)).padding(.horizontal, 12).frame(height: 36)
            if store.reviewCommentsExpanded {
                Divider()
                if let block { ReviewExplanationContent(store: store, block: block).id(block.id) }
                else { Text("Select a captured file to see its explanation.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
        }.background(Color(reviewHex: palette.panel))
    }

    private func navigate(_ direction: Int) {
        Task {
            do { try await store.navigateReviewComment(direction) }
            catch is CancellationError { }
            catch { store.reviewError = error.localizedDescription }
        }
    }
}

private struct ReviewExplanationPopup: View {
    @Bindable var store: WorkspaceStore
    let block: ReviewBlock
    @Environment(\.dismiss) private var dismiss
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(block.fileLevel ? "File change" : "Line \(store.reviewHints.first { $0.id == block.id }?.line ?? block.newStart)").fontWeight(.medium)
                if let note = store.activeReview?.explanations.first(where: { $0.blockID == block.id }) { Text(note.kind.capitalized).foregroundStyle(.secondary) }
                Spacer()
                CopyBlockPromptButton(store: store, blockID: block.id)
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Close explanation").accessibilityLabel("Close explanation")
            }.padding(12)
            Divider()
            ReviewExplanationContent(store: store, block: block)
        }.font(.system(size: 12)).frame(width: 440, height: 340)
            .foregroundStyle(Color(reviewHex: palette.foreground)).background(Color(reviewHex: palette.panel))
    }
}

private struct ReviewExplanationContent: View {
    @Bindable var store: WorkspaceStore
    let block: ReviewBlock

    var body: some View {
        let note = store.activeReview?.explanations.first { $0.blockID == block.id }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let note {
                    Text("What").fontWeight(.semibold)
                    Text(note.what).fixedSize(horizontal: false, vertical: true)
                    Text("Why").fontWeight(.semibold).padding(.top, 6)
                    Text(note.why).fixedSize(horizontal: false, vertical: true)
                } else { Text("This block needs a What/Why explanation.").foregroundStyle(.secondary) }
                if let review = store.activeReview {
                    let images = review.evidence.filter { ($0.blockIDs ?? []).contains(block.id) }
                    if !images.isEmpty {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(images) { item in
                                    EvidenceThumbnail(library: store.reviewLibrary, reviewID: review.id, evidence: item, state: store.reviewValidation?.evidenceStatus[item.id]) {
                                        store.selectedReviewEvidenceID = item.id
                                        store.reviewTab = "screenshots"
                                    }
                                }
                            }
                        }.frame(height: 155)
                    }
                }
            }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).padding(16).textSelection(.enabled)
        }.scrollIndicators(.visible)
    }
}
