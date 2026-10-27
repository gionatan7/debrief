import SwiftUI

struct CopyPromptMenu: View {
    @Bindable var store: WorkspaceStore
    @State private var showingFeedback = false
    var body: some View {
        Menu {
            Button("Copy current file prompt") { copy("file") }
                .disabled(store.reviewMode ? store.selectedReviewFileID == nil : store.selectedFile == nil)
            if store.reviewMode {
                Button("Copy selected block prompt") { copy("block") }.disabled(store.selectedReviewBlockID == nil)
            }
            if store.reviewMode {
                if store.selectedProposalID != nil { Button("Copy whole proposal prompt") { copy("changes") } }
                Button("Copy whole review prompt") { copy("review") }.disabled(store.activeReview == nil)
            } else {
                Button("Copy all changes prompt") { copy("changes") }.disabled(store.files.isEmpty)
            }
        } label: { Image(systemName: "doc.on.clipboard") }
        .menuStyle(.borderlessButton).fixedSize().help("Copy context as a prompt").accessibilityLabel("Copy as prompt")
        .popover(isPresented: $showingFeedback) { Text(store.contextFeedback ?? "Prompt copied.").font(.callout).padding(14).frame(maxWidth: 320) }
    }
    private func copy(_ scope: String) { Task { await store.copyContext(scope: scope); showingFeedback = true } }
}

struct CopyBlockPromptButton: View {
    @Bindable var store: WorkspaceStore
    let blockID: String
    @State private var showingFeedback = false
    var body: some View {
        Button { Task { await store.copyContext(scope: "block", blockID: blockID); showingFeedback = true } } label: { Image(systemName: "doc.on.clipboard") }
            .buttonStyle(.borderless).help("Copy this block as a prompt").accessibilityLabel("Copy block as prompt")
            .popover(isPresented: $showingFeedback) { Text(store.contextFeedback ?? "Prompt copied.").font(.callout).padding(14).frame(maxWidth: 320) }
    }
}
