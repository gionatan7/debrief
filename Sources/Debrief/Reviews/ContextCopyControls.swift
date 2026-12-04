import SwiftUI

struct CopyPromptMenu: View {
    @Bindable var store: WorkspaceStore
    @State private var showingFeedback = false
    var body: some View {
        let path = store.reviewMode ? store.selectedReviewFile?.path : store.selectedFile?.path
        Menu {
            Button("Copy Filename") { copyFileValue(path.map { ($0 as NSString).lastPathComponent }) }
                .disabled(path == nil)
            Button("Copy Relative Path") { copyFileValue(path) }
                .disabled(path == nil)
            Divider()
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
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "doc.on.clipboard")
                ToolbarChevron()
            }
            .font(.system(size: ToolbarControlSize.compact.fontSize, weight: .medium))
            .frame(width: 30, height: ToolbarControlSize.compact.height).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("Copy filename, path, or context").accessibilityLabel("Copy context")
        .popover(isPresented: $showingFeedback) { Text(store.contextFeedback ?? "Prompt copied.").font(.callout).padding(14).frame(maxWidth: 320) }
    }
    private func copyFileValue(_ value: String?) {
        guard let value else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    private func copy(_ scope: String) { Task { await store.copyContext(scope: scope); showingFeedback = true } }
}

struct CopyBlockPromptButton: View {
    @Bindable var store: WorkspaceStore
    let blockID: String
    @State private var showingFeedback = false
    var body: some View {
        Button { Task { await store.copyContext(scope: "block", blockID: blockID); showingFeedback = true } } label: { Image(systemName: "doc.on.clipboard") }
            .buttonStyle(ToolbarCommandStyle()).help("Copy this block as a prompt").accessibilityLabel("Copy block as prompt")
            .popover(isPresented: $showingFeedback) { Text(store.contextFeedback ?? "Prompt copied.").font(.callout).padding(14).frame(maxWidth: 320) }
    }
}
