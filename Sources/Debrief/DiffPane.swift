// Native review controls surrounding a persistent read-only code comparison.
import SwiftUI

struct DiffPane: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        let status = store.selectedChange?.status ?? ""
        let selectedKind: DiffChangeKind = ["A", "U"].contains(status) ? .added : status == "D" ? .deleted : .modified
        let changeKind = store.isLoadingDiff ? selectedKind : store.document?.changeKind ?? selectedKind
        let supportsMarkdown = MarkdownImageSource.supportsDocument(store.selectedFile?.path)
        let showingMarkdown = supportsMarkdown && store.markdownPreview && store.document != nil
            && store.document?.notice == nil && !store.isLoadingDiff && store.diffError == nil
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                DiffFileTitle(path: store.selectedFile?.path ?? "Changes", changeKind: changeKind)
                if let stats = store.selectedFileStatistics { LineChangeBadge(stats: stats, filePath: store.selectedFile?.path) }
                Spacer(minLength: 8)
                CopyPromptMenu(store: store)
                if supportsMarkdown {
                    MarkdownPreviewToggle(isOn: $store.markdownPreview)
                        .disabled(store.document == nil || store.document?.notice != nil)
                }
                Picker("Diff layout", selection: $store.unified) {
                    Text("Split").tag(false)
                    Text("Unified").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 132)
                .disabled(changeKind != .modified || showingMarkdown)
                Toggle(isOn: $store.collapseUnchanged) { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                    .toggleStyle(IconToggleStyle()).help("Toggle Collapse Unchanged Regions")
                    .accessibilityLabel("Collapse Unchanged Regions")
                    .disabled(changeKind != .modified)
                Toggle(isOn: $store.wrap) { Image(systemName: "arrow.turn.down.left") }
                    .toggleStyle(IconToggleStyle()).help("Wrap long lines").accessibilityLabel("Wrap lines")
                    .disabled(showingMarkdown)
                HStack(spacing: 6) {
                    Button { store.navigate(-1) } label: { Image(systemName: "chevron.up") }
                        .help("Previous change (⌥↑)").accessibilityLabel("Previous change")
                    Button { store.navigate(1) } label: { Image(systemName: "chevron.down") }
                        .help("Next change (⌥↓)").accessibilityLabel("Next change")
                }
                .buttonStyle(.borderless)
                .disabled(showingMarkdown)
                Button { store.revealFile() } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("Reveal in Finder").accessibilityLabel("Reveal in Finder")
                    .disabled(store.selectedFile == nil)
            }
            .padding(.horizontal, 14).frame(height: 46).background(Color(reviewHex: palette.panel))
            Divider()
            if let document = store.document, document.notice == nil, !showingMarkdown {
                HStack(spacing: 0) {
                    Text(document.changeKind == .added ? document.modifiedLabel : document.originalLabel)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if document.changeKind == .modified, !store.unified {
                        Text(document.modifiedLabel).frame(maxWidth: .infinity, alignment: .leading)
                    } else if document.changeKind == .modified {
                        Text(document.modifiedLabel).foregroundStyle(.tertiary)
                    }
                }
                .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 14).frame(height: 28).background(.quaternary.opacity(0.35))
                Divider()
            }
            ZStack {
                DiffWebView(document: store.document, unified: store.unified, wrap: store.wrap,
                            collapseUnchanged: store.collapseUnchanged,
                            theme: store.theme, preserveContent: store.selectedChangeID != nil,
                            navigationRequest: store.navigationRequest, navigationDirection: store.navigationDirection) { error in
                    store.diffError = error
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(showingMarkdown)
                .allowsHitTesting(!showingMarkdown)
                if showingMarkdown, let document = store.document {
                    MarkdownPreview(document: document, collapseUnchanged: store.collapseUnchanged)
                } else if let document = store.document, document.images != nil, !store.isLoadingDiff {
                    ImageFilePreview(document: document)
                        .background(Color(reviewHex: palette.background))
                } else if store.isLoadingDiff {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(reviewHex: palette.background))
                } else if let error = store.diffError {
                    ContentUnavailableView {
                        Label("Couldn’t load comparison", systemImage: "exclamationmark.triangle")
                    } description: { Text(error).textSelection(.enabled) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(reviewHex: palette.background))
                } else if let notice = store.document?.notice {
                    ContentUnavailableView {
                        Label("Preview unavailable", systemImage: "doc")
                    } description: { Text(notice) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(reviewHex: palette.background))
                } else if store.document == nil {
                    ZStack {
                        if !store.repositories.isEmpty {
                            ContentUnavailableView {
                                Label("Select a file to review", systemImage: "doc.text.magnifyingglass")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(reviewHex: palette.background))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(reviewHex: palette.background))
    }
}

struct DiffFileTitle: View {
    let path: String
    let changeKind: DiffChangeKind
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        Text(path)
            .font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(changeKind == .added ? Color.green : changeKind == .deleted ? Color.red : Color(reviewHex: palette.foreground))
            .textSelection(.enabled).help(path)
            .accessibilityValue(changeKind == .added ? "Added file" : changeKind == .deleted ? "Deleted file" : "")
            .accessibilityIdentifier("diff-file-title")
    }
}

/// Borderless icon toggle that marks its on state with the theme tint, like the segmented pickers.
/// `.toggleStyle(.button)` ignores `.tint` and draws the system accent instead.
struct IconToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            configuration.label
                .foregroundStyle(configuration.isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 26, height: 22)
                .background(configuration.isOn ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.clear),
                            in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}

struct LineChangeBadge: View {
    let stats: LineChangeStats
    var filePath: String? = nil
    var body: some View {
        if !stats.isBinary && (stats.hasChanges || stats.buildEstimate != nil) {
            HStack(spacing: 7) {
                if let estimate = stats.buildEstimate {
                    BuildDeltaBadge(estimate: estimate, isMuted: filePath.map(TestFilePath.matches) ?? false)
                } else {
                    Text("+\(stats.additions)").foregroundStyle(.green)
                    Text("−\(stats.deletions)").foregroundStyle(.red)
                }
            }.font(.system(size: 11, weight: .medium, design: .monospaced)).fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel((stats.buildEstimate?.accessibilityLabel ?? "\(stats.additions) lines added, \(stats.deletions) lines removed")
                    + (stats.buildEstimate != nil && filePath.map(TestFilePath.matches) == true ? ". Test file, excluded from Build totals." : ""))
        }
    }
}

struct BuildDeltaBadge: View {
    let estimate: BuildLineEstimate
    var isMuted = false
    var body: some View {
        let description = estimate.accessibilityLabel + (isMuted ? ". Test file, excluded from Build totals." : "")
        Text(estimate.label)
            .foregroundStyle((estimate.isPending || estimate.isUnavailable) && !estimate.isPartial || estimate.delta == 0 ? Color.secondary : estimate.delta > 0 ? .green : .red)
            .opacity(isMuted ? 0.5 : 1)
            .help(description)
            .accessibilityLabel(description)
    }
}
