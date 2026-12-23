import SwiftUI

struct ReviewNavigationFooter: View {
    @Bindable var store: WorkspaceStore
    @State private var showingValidation = false

    var body: some View {
        if let review = store.activeReview {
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
        }
    }
}

struct ReviewDetail: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette
    @State private var explanation: ReviewNotePresentation?
    @State private var hoverDismissTask: Task<Void, Never>?

    private var supportsMarkdown: Bool { MarkdownImageSource.supportsDocument(store.selectedReviewFile?.path) }
    private var showingMarkdown: Bool {
        supportsMarkdown && store.markdownPreview && store.reviewDocument != nil && store.reviewDocument?.notice == nil
    }
    private var showingImage: Bool { store.reviewDocument?.showsImagePreview(svgPreview: store.svgPreview) == true }

    private struct ReviewNotePresentation: Identifiable {
        let id: String
        let anchor: CGRect
    }

    var body: some View {
        content
            .disabled(store.activeReview == nil)
            .accessibilityHidden(store.activeReview == nil)
            .overlay {
                if store.activeReview == nil {
                    ZStack {
                        Color(reviewHex: palette.background)
                        if store.isLoadingReview || store.isLoadingRepositories {
                            ProgressView().controlSize(.small)
                        } else if let error = store.reviewError {
                            ContentUnavailableView("Couldn’t open review", systemImage: "exclamationmark.triangle", description: Text(error))
                        } else {
                            ContentUnavailableView("No reviews", systemImage: "text.bubble",
                                                   description: Text("Ask your AI assistant to create a review using the `debrief` skill."))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(reviewHex: palette.background))
            .sheet(isPresented: Binding(get: { store.reviewTab == "screenshots" }, set: { if !$0 { store.reviewTab = "diff" } })) {
                ReviewScreenshots(store: store)
                    .frame(minWidth: 760, idealWidth: 1040, minHeight: 520, idealHeight: 740)
                    .environment(\.reviewPalette, palette)
                    .preferredColorScheme(store.theme.colorScheme)
            }
            .onChange(of: store.selectedReviewFileID) { dismissHover() }
            .onChange(of: store.selectedProposalID) { dismissHover() }
            .onChange(of: showingMarkdown || showingImage) { if showingMarkdown || showingImage { dismissHover() } }
            .onChange(of: store.reviewTab) { dismissHover() }
            .onDisappear { dismissHover() }
    }

    private var content: some View {
        VStack(spacing: 0) {
            HStack {
                DiffFileTitle(path: store.reviewDocument?.path ?? store.activeReview?.title ?? store.currentRepositoryReview?.title ?? "Review",
                              changeKind: store.reviewDocument?.changeKind ?? .modified)
                LineChangeBadge(stats: store.selectedReviewFileStatistics, filePath: store.selectedReviewFile?.path)
                Spacer()
                Button { store.reviewTab = "screenshots" } label: {
                    Label("Screenshots (\(store.visibleReviewEvidence.count))", systemImage: "photo.on.rectangle")
                }.buttonStyle(ToolbarCommandStyle()).help("Open screenshot gallery").accessibilityLabel("Open screenshot gallery")
                CopyPromptMenu(store: store)
                if supportsMarkdown {
                    MarkdownPreviewToggle(isOn: $store.markdownPreview)
                        .disabled(store.reviewDocument == nil || store.reviewDocument?.notice != nil)
                }
                if store.reviewDocument?.supportsSVGPreview == true { SVGPreviewToggle(isOn: $store.svgPreview) }
                if !showingImage {
                    DiffLayoutPicker(unified: $store.unified)
                        .disabled(showingMarkdown || store.reviewDocument.map { $0.changeKind != .modified } == true)
                    Toggle(isOn: $store.collapseUnchanged) { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                        .toggleStyle(IconToggleStyle()).help("Collapse Unchanged Regions").accessibilityLabel("Collapse Unchanged Regions")
                        .disabled(store.reviewDocument.map { $0.changeKind != .modified } == true)
                    Toggle(isOn: $store.wrap) { Image(systemName: "arrow.turn.down.left") }
                        .toggleStyle(IconToggleStyle()).help("Wrap lines").accessibilityLabel("Wrap lines")
                        .disabled(showingMarkdown)
                }
            }
            .padding(.horizontal, 14).frame(height: 46).background(Color(reviewHex: palette.panel))
            Divider()
            if let proposal = store.activeReview?.proposals.first(where: { $0.id == store.selectedProposalID }) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(proposal.purpose).font(.callout).textSelection(.enabled)
                    if proposal.message != proposal.title {
                        DisclosureGroup("Commit message") {
                            // Unbounded, the expanded message pushed the whole window's layout out of view.
                            ScrollView {
                                Text(proposal.message).font(.system(.caption, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            }
                            .frame(maxHeight: 160).scrollIndicators(.visible)
                        }.font(.caption)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12).background(Color(reviewHex: palette.panel))
                Divider()
            }
            if let error = store.reviewError {
                Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            VSplitView {
                diff.frame(minHeight: 200)
                ReviewCommentPanel(store: store, onOpenScreenshot: openScreenshot)
                    .frame(minHeight: store.reviewCommentsExpanded ? 140 : 36,
                           idealHeight: store.reviewCommentsExpanded ? 220 : 36,
                           maxHeight: store.reviewCommentsExpanded ? 420 : 36)
            }
        }
    }

    private var diff: some View {
        ZStack {
            DiffWebView(document: store.reviewDocument, unified: store.unified, wrap: store.wrap,
                        collapseUnchanged: store.collapseUnchanged, theme: store.theme,
                        preserveContent: store.isLoadingReview || store.isLoadingRepositories,
                        navigationRequest: store.navigationRequest, navigationDirection: store.navigationDirection,
                        hints: store.reviewHints, focusLine: store.reviewFocusLine, focusRequest: store.reviewFocusRequest,
                        onSelectBlock: { id, anchor in
                store.selectReviewBlock(id, reveal: false)
                showHover(id, anchor: anchor)
            }, onHoverBlock: { showHover($0, anchor: $1) }, onEndHover: scheduleHoverDismiss,
                        onVisibleBlock: { store.selectReviewBlock($0, reveal: false) }) { store.reviewError = $0 }
                .accessibilityHidden(showingMarkdown || showingImage)
                .allowsHitTesting(!showingMarkdown && !showingImage)
            if showingMarkdown, let document = store.reviewDocument {
                MarkdownPreview(document: document, collapseUnchanged: store.collapseUnchanged)
            } else if showingImage, let document = store.reviewDocument {
                ImageFilePreview(document: document, unified: $store.unified).background(Color(reviewHex: palette.background))
            } else if let notice = store.reviewDocument?.notice {
                ContentUnavailableView("File-level change", systemImage: "doc", description: Text(notice))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(reviewHex: palette.background))
            } else if store.reviewDocument == nil {
                ContentUnavailableView("Select a captured file", systemImage: "doc.text.magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(reviewHex: palette.background))
            }
        }
        .popover(item: $explanation, attachmentAnchor: .rect(.rect(explanation?.anchor ?? .zero)), arrowEdge: .leading) { selection in
            if let block = store.reviewBlocks.first(where: { $0.id == selection.id }) {
                ReviewExplanationPopup(store: store, block: block, onOpenScreenshot: openScreenshot)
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

    private func openScreenshot(_ id: String) {
        dismissHover()
        store.selectedReviewEvidenceID = id
        let reviewID = store.activeReview?.id
        Task { @MainActor in
            await Task.yield()
            guard store.activeReview?.id == reviewID else { return }
            store.reviewTab = "screenshots"
        }
    }
}

private struct ReviewCommentPanel: View {
    @Bindable var store: WorkspaceStore
    let onOpenScreenshot: (String) -> Void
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
                    .buttonStyle(ToolbarCommandStyle())
                    .disabled(index == nil || index == 0).help("Previous comment").accessibilityLabel("Previous comment")
                Button { navigate(1) } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(ToolbarCommandStyle())
                    .disabled(index == nil || index == comments.count - 1).help("Next comment").accessibilityLabel("Next comment")
                if let block { CopyBlockPromptButton(store: store, blockID: block.id) }
            }.font(.system(size: 12)).padding(.horizontal, 12).frame(height: 36)
            if store.reviewCommentsExpanded {
                Divider()
                if let block { ReviewExplanationContent(store: store, block: block, onOpenScreenshot: onOpenScreenshot).id(block.id) }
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
    let onOpenScreenshot: (String) -> Void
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
            ReviewExplanationContent(store: store, block: block, onOpenScreenshot: onOpenScreenshot)
        }.font(.system(size: 12)).frame(width: 660, height: 380)
            .foregroundStyle(Color(reviewHex: palette.foreground)).background(Color(reviewHex: palette.panel))
    }
}

private struct ReviewExplanationContent: View {
    @Bindable var store: WorkspaceStore
    let block: ReviewBlock
    let onOpenScreenshot: (String) -> Void

    var body: some View {
        let note = store.activeReview?.explanations.first { $0.blockID == block.id }
        ScrollView {
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 12) {
                if let note {
                    GridRow(alignment: .top) {
                        Text("What").fontWeight(.semibold).foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
                        Text(note.what).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                    GridRow(alignment: .top) {
                        Text("Why").fontWeight(.semibold).foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
                        Text(note.why).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("No explanation for this block.").foregroundStyle(.secondary).gridCellColumns(2)
                }
                if let review = store.activeReview {
                    let images = review.evidence.filter { ($0.blockIDs ?? []).contains(block.id) }
                    if !images.isEmpty {
                        GridRow(alignment: .top) {
                            Color.clear.frame(width: 44, height: 0)
                            ScrollView(.horizontal) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(images) { item in
                                        EvidenceThumbnail(library: store.reviewLibrary, reviewID: review.id, evidence: item, state: store.reviewValidation?.evidenceStatus[item.id]) {
                                            onOpenScreenshot(item.id)
                                        }
                                    }
                                }
                            }.frame(height: 155).gridCellUnsizedAxes(.horizontal)
                        }
                    }
                }
            }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).padding(16).textSelection(.enabled)

        }.scrollIndicators(.visible)
    }
}
