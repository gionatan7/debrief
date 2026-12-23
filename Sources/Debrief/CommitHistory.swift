import Foundation
import Observation

struct GitCommit: Identifiable, Sendable {
    let id: String
    let parents: [String]
    let author: String
    let date: Date
    let subject: String

    var shortID: String { String(id.prefix(8)) }
    var firstParent: String? { parents.first }
}

struct CommitChanges: Sendable {
    let files: [ChangedFile]
    let statistics: [String: LineChangeStats]
    let total: LineChangeStats

    init(files: [ChangedFile], statistics: [String: LineChangeStats]) {
        self.files = files
        self.statistics = statistics
        total = LineChangeStats.total(statistics.values)
    }
}

extension GitService {
    /// Traverse one page of a pinned HEAD, so a new commit cannot shift the page offsets.
    static func commitPage(in repository: Repository, offset: Int, pageSize: Int = 100) async throws -> (commits: [GitCommit], hasMore: Bool) {
        guard let head = repository.head else { return ([], false) }
        let output = try await checked(repository.directory, [
            "log", "-z", "--encoding=UTF-8", "--no-notes", "--no-show-signature",
            "--format=%H%x00%P%x00%an%x00%at%x00%s",
            "--skip=\(offset)", "--max-count=\(pageSize + 1)", head, "--"
        ])
        let fields = String(decoding: output, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false)
        var commits: [GitCommit] = []
        for index in stride(from: 0, to: max(0, fields.count - 4), by: 5) {
            guard let seconds = Int64(fields[index + 3]) else { throw RepositoryError(message: "Git returned an invalid commit date.") }
            commits.append(GitCommit(
                id: String(fields[index]), parents: fields[index + 1].split(separator: " ").map(String.init),
                author: String(fields[index + 2]), date: Date(timeIntervalSince1970: TimeInterval(seconds)),
                subject: String(fields[index + 4])
            ))
        }
        return (Array(commits.prefix(pageSize)), commits.count > pageSize)
    }

    /// Merges are shown against their first parent, matching the branch they were merged into.
    static func commitChanges(_ commit: GitCommit, in repository: Repository) async throws -> CommitChanges {
        let revisions = commit.firstParent.map { [$0, commit.id] } ?? ["--root", commit.id]
        let data = try await checked(repository.directory,
            ["diff-tree", "-r", "--no-commit-id", "--raw", "--numstat", "-z", "--no-ext-diff", "--no-textconv", "-M"]
                + revisions + ["--"])
        return try GitParsing.commitChanges(data)
    }
}

@MainActor @Observable
final class CommitHistory {
    struct Source: Equatable {
        let directory: String
        let head: String?

        init(_ repository: Repository) {
            directory = repository.directory
            head = repository.head
        }
    }

    private(set) var source: Source?
    private(set) var commits: [GitCommit] = []
    private(set) var hasMore = false
    private(set) var loading = false
    private(set) var error: String?
    @ObservationIgnored private var request = UUID()
    var selectedID: String? {
        didSet {
            if oldValue != selectedID {
                changes = nil
                selectedPath = nil
                filesError = nil
            }
        }
    }
    var selected: GitCommit? { commits.first { $0.id == selectedID } }
    private(set) var changes: CommitChanges?
    var files: [ChangedFile] { changes?.files ?? [] }
    private(set) var filesError: String?
    var filesLoaded: Bool { changes != nil }
    var selectedPath: String?
    var selectedFile: ChangedFile? { files.first { $0.path == selectedPath } }

    func open(_ repository: Repository) async {
        let next = Source(repository)
        if source != next {
            if source?.directory != next.directory { selectedID = nil }
            source = next
            commits = []
            hasMore = false
            error = nil
        }
        if commits.isEmpty { await loadPage(in: repository, first: true) }
    }

    func loadPage(in repository: Repository, first: Bool = false) async {
        let source = Source(repository)
        guard source == self.source, first || (!loading && hasMore) else { return }
        let id = UUID()
        request = id
        loading = true
        error = nil
        defer { if request == id { loading = false } }
        do {
            let page = try await GitService.commitPage(in: repository, offset: first ? 0 : commits.count)
            try Task.checkCancellation()
            guard request == id, source == self.source else { return }
            if first { commits = page.commits } else { commits.append(contentsOf: page.commits) }
            hasMore = page.hasMore
            if selected == nil { selectedID = commits.first?.id }
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, request == id, source == self.source else { return }
            self.error = error.localizedDescription
        }
    }

    func loadFiles(for commit: GitCommit, in repository: Repository) async {
        let source = Source(repository)
        do {
            let loaded = try await GitService.commitChanges(commit, in: repository)
            try Task.checkCancellation()
            guard source == self.source, selectedID == commit.id else { return }
            changes = loaded
            filesError = nil
            if !files.contains(where: { $0.path == selectedPath }) { selectedPath = files.first?.path }
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, source == self.source, selectedID == commit.id else { return }
            filesError = error.localizedDescription
        }
    }
}
