import SwiftUI

struct PullRequestViewer: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.reviewPalette) private var palette
    @State private var address = ""
    @State private var request: LoadRequest?
    @State private var pullRequest: GitHubPullRequest?
    @State private var selectedFile: String?
    @State private var filter = ""
    @State private var error: String?
    @State private var loading = false

    private struct LoadRequest: Equatable {
        let id = UUID()
        let link: GitHubPullRequestLink
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("GitHub pull request URL", text: $address)
                    .accessibilityIdentifier("pull-request-url")
                    .onSubmit(open)
                Button("Open", action: open)
                    .disabled(GitHubPullRequestLink(address) == nil)
                if let pullRequest {
                    Button("Reload", systemImage: "arrow.clockwise") {
                        request = LoadRequest(link: pullRequest.link)
                    }
                    .labelStyle(.iconOnly)
                    .help("Reload pull request")
                    .disabled(loading)
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if loading {
                ProgressView("Loading pull request…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error {
                ContentUnavailableView {
                    Label("Couldn’t load pull request", systemImage: "exclamationmark.triangle")
                } description: { Text(error) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let pullRequest {
                details(pullRequest)
            } else {
                ContentUnavailableView("Open a Pull Request", systemImage: "arrow.triangle.pull")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 850, idealWidth: 960, minHeight: 520, idealHeight: 620)
        .background(Color(reviewHex: palette.panel))
        .task(id: request) {
            guard let request else { return }
            loading = true
            error = nil
            if pullRequest?.link != request.link { pullRequest = nil; selectedFile = nil; filter = "" }
            defer { if self.request == request { loading = false } }
            do {
                let result = try await GitHubPullRequest.load(request.link)
                try Task.checkCancellation()
                guard self.request == request else { return }
                pullRequest = result
                if !result.files.contains(where: { $0.id == selectedFile }) {
                    selectedFile = result.files.first?.id
                }
            } catch {
                guard !Task.isCancelled, self.request == request else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func open() {
        guard let link = GitHubPullRequestLink(address) else { return }
        request = LoadRequest(link: link)
    }

    private func details(_ pullRequest: GitHubPullRequest) -> some View {
        let metadata = pullRequest.metadata
        let files = pullRequest.files.filter { filter.isEmpty || $0.filename.localizedStandardContains(filter) }
        return VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(metadata.title).font(.headline).lineLimit(2).textSelection(.enabled)
                    Text("\(pullRequest.link.title) · \(metadata.status) · \(metadata.head.label) → \(metadata.base.label)")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                LineChangeBadge(stats: LineChangeStats(additions: metadata.additions, deletions: metadata.deletions))
                Link("Open on GitHub", destination: pullRequest.link.url)
            }
            .padding(12)
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    TextField("Filter files", text: $filter).padding(10)
                    Divider()
                    List(files, selection: $selectedFile) { file in
                        HStack(spacing: 5) {
                            Text(file.filename).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            LineChangeBadge(stats: LineChangeStats(additions: file.additions, deletions: file.deletions))
                        }
                        .tag(file.id)
                        .help(file.filename)
                    }
                    .listStyle(.sidebar)
                    .accessibilityLabel("Pull request files")
                    if metadata.changedFiles > pullRequest.files.count {
                        Text("GitHub returned \(pullRequest.files.count) of \(metadata.changedFiles) files")
                            .font(.caption).foregroundStyle(.secondary).padding(8)
                    }
                }
                .frame(minWidth: 220, idealWidth: 305, maxWidth: 460)
                if let file = pullRequest.files.first(where: { $0.id == selectedFile }) {
                    PullRequestPatchPane(file: file).id(file.id)
                } else {
                    ContentUnavailableView(pullRequest.files.isEmpty ? "No changed files" : "Select a file",
                                           systemImage: "doc.text.magnifyingglass")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

private struct PullRequestPatchPane: View {
    let file: GitHubPullRequest.File
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            Text(file.previousFilename.map { "\($0) → \(file.filename)" } ?? file.filename)
                .font(.callout.weight(.semibold))
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            Divider()
            if let patch = file.patch, !patch.isEmpty, patch.utf8.count <= 256 * 1024 {
                ScrollView([.horizontal, .vertical]) {
                    Text(highlighted(patch))
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ContentUnavailableView {
                    Label("Patch unavailable", systemImage: "doc")
                } description: {
                    Text(file.additions == 0 && file.deletions == 0
                         ? "GitHub returned no text patch for this file."
                         : "View the full change on GitHub.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(reviewHex: palette.background))
    }

    private func highlighted(_ patch: String) -> AttributedString {
        var result = AttributedString()
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            var value = AttributedString(String(line) + "\n")
            switch line.first {
            case "+": value.foregroundColor = .green
            case "-": value.foregroundColor = .red
            case "@": value.foregroundColor = .secondary
            default: break
            }
            result += value
        }
        return result
    }
}
