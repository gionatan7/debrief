// Exercises real Git repositories with separate, visible metadata directories.
import Foundation
import Testing
@testable import Debrief

final class Fixture: @unchecked Sendable {
    let root: URL
    let workspace: URL

    init(name: String = "workspace") async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-tests-" + UUID().uuidString)
        workspace = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let output = try await CommandRunner.run("/usr/bin/git", ["init", "--initial-branch=main", "--separate-git-dir=" + root.appendingPathComponent("metadata").path, workspace.path])
        guard output.status == 0 else { throw RepositoryError(message: output.text) }
        try await git(["config", "user.name", "Debrief Tests"])
        try await git(["config", "user.email", "tests@example.invalid"])
        try await git(["config", "extensions.worktreeConfig", "true"])
        try await git(["config", "--worktree", "core.worktree", workspace.path])
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult func git(_ arguments: [String]) async throws -> Data {
        let result = try await CommandRunner.run("/usr/bin/git", ["-C", workspace.path, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + arguments)
        guard result.status == 0 else { throw RepositoryError(message: String(decoding: result.error, as: UTF8.self)) }
        return result.data
    }

    func write(_ path: String, _ text: String) throws {
        let url = workspace.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func commit() async throws {
        try await git(["add", "--all"])
        try await git(["commit", "-m", "Fixture"])
    }

    func repository() async throws -> Repository {
        try await GitService.status(Repository(name: "Fixture", directory: workspace.path))
    }
}

struct GitServiceTests {
    @Test func availabilityRequiresWorkingAppleGit() async throws {
        await #expect(throws: GitUnavailableError.self) {
            try await GitService.requireAvailable(git: "/Debrief-fixture/missing-git")
        }
        await #expect(throws: GitUnavailableError.self) {
            try await GitService.requireAvailable(developerSelector: "/usr/bin/false")
        }
        await #expect(throws: GitUnavailableError.self) {
            try await GitService.requireAvailable(git: "/usr/bin/false")
        }
        try await GitService.requireAvailable()
    }

    @Test func stagedAndUnstagedUseTheirOwnBaselines() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "const value = 1;\n")
        try await fixture.commit()
        try fixture.write("file.ts", "const value = 2;\n")
        try await fixture.git(["add", "file.ts"])
        try fixture.write("file.ts", "const value = 3;\n")
        let repository = try await fixture.repository()
        let file = try #require(repository.changes.first)
        #expect(file.indexStatus == "M")
        #expect(file.worktreeStatus == "M")
        let staged = try await GitService.document(file, in: repository, comparison: .staged, baseline: nil)
        #expect(staged.original == "const value = 1;\n")
        #expect(staged.modified == "const value = 2;\n")
        let unstaged = try await GitService.document(file, in: repository, comparison: .unstaged, baseline: nil)
        #expect(unstaged.original == staged.modified)
        #expect(unstaged.modified == "const value = 3;\n")
        let combined = try await GitService.document(file, in: repository, comparison: .combined, baseline: nil)
        #expect(combined.original == staged.original)
        #expect(combined.modified == unstaged.modified)
    }

    @Test func renamesAndUnusualPathsRemainIntact() async throws {
        let fixture = try await Fixture()
        let original = "folder/old file\nname.ts"
        let renamed = "folder/new file\nname.ts"
        try fixture.write(original, "unchanged\n")
        try await fixture.commit()
        try await fixture.git(["mv", "--", original, renamed])
        let repository = try await fixture.repository()
        let file = try #require(repository.changes.first)
        #expect(file.path == renamed)
        #expect(file.originalPath == original)
        let document = try await GitService.document(file, in: repository, comparison: .staged, baseline: nil)
        #expect(document.original == "unchanged\n")
        #expect(document.modified == document.original)
    }

    @Test func emptyRepositoryAndUntrackedFiles() async throws {
        let fixture = try await Fixture()
        try fixture.write("new.ts", "hello\n")
        let repository = try await fixture.repository()
        #expect(repository.head == nil)
        let file = try #require(repository.changes.first)
        #expect(file.isUntracked)
        let document = try await GitService.document(file, in: repository, comparison: .combined, baseline: nil)
        #expect(document.original.isEmpty)
        #expect(document.modified == "hello\n")
        #expect(document.changeKind == .added)
        let staged = try await GitService.files(in: repository, comparison: .staged, baseline: nil)
        #expect(staged.isEmpty)
    }

    @Test func filePresenceDistinguishesEmptyFilesFromAdditionsAndDeletions() async throws {
        let fixture = try await Fixture()
        try fixture.write("fill.ts", "")
        try fixture.write("clear.ts", "const retained = 1;\n")
        try fixture.write("deleted.ts", "const removed = 2;\n")
        try fixture.write("deleted-empty.ts", "")
        try await fixture.commit()
        try fixture.write("fill.ts", "const filled = 3;\n")
        try fixture.write("clear.ts", "")
        try fixture.write("added.ts", "const added = 4;\n")
        try fixture.write("added-empty.ts", "")
        for path in ["deleted.ts", "deleted-empty.ts"] {
            try FileManager.default.removeItem(at: fixture.workspace.appendingPathComponent(path))
        }
        let repository = try await fixture.repository()
        let cases: [(String, DiffChangeKind)] = [("fill.ts", .modified), ("clear.ts", .modified),
            ("added.ts", .added), ("added-empty.ts", .added), ("deleted.ts", .deleted), ("deleted-empty.ts", .deleted)]
        for comparison in [Comparison.combined, .staged] {
            if comparison == .staged { try await fixture.git(["add", "--all"]) }
            for (path, expected) in cases {
                let document = try await GitService.document(ChangedFile(path: path, indexStatus: "M", worktreeStatus: "M"),
                                                             in: repository, comparison: comparison, baseline: nil)
                #expect(document.changeKind == expected, "\(path) in \(comparison)")
            }
        }
    }

    @Test func stagedDeletionAndReplacementRetainBothStatuses() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "before\n")
        try await fixture.commit()
        try await fixture.git(["rm", "file.txt"])
        try fixture.write("file.txt", "replacement\n")
        let repository = try await fixture.repository()
        #expect(repository.changes.count == 1)
        let file = try #require(repository.changes.first)
        #expect(file.indexStatus == "D")
        #expect(file.hasUntrackedContent)
        let combined = try await GitService.document(file, in: repository, comparison: .combined, baseline: nil)
        #expect(combined.original == "before\n")
        #expect(combined.modified == "replacement\n")
        #expect(combined.changeKind == .modified)
        let staged = try await GitService.document(file, in: repository, comparison: .staged, baseline: nil)
        #expect(staged.modified.isEmpty)
        #expect(staged.changeKind == .deleted)
        let unstaged = try await GitService.document(file, in: repository, comparison: .unstaged, baseline: nil)
        #expect(unstaged.original.isEmpty)
        #expect(unstaged.modified == "replacement\n")
        #expect(unstaged.changeKind == .added)
        let sections = ChangeSection.sections(for: repository.changes, comparison: .combined)
        #expect(sections.map(\.comparison) == [.staged, .unstaged])
        #expect(sections.map { $0.changes.first?.status } == ["D", "U"])
        #expect(sections[0].changes[0].id != sections[1].changes[0].id)
    }

    @Test @MainActor func partiallyStagedRowsSelectTheirOwnComparison() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n")
        try await fixture.commit()
        try fixture.write("file.ts", "staged\n")
        try await fixture.git(["add", "file.ts"])
        try fixture.write("file.ts", "working\n")
        let repository = try await fixture.repository()
        let store = WorkspaceStore()
        store.repositories = [repository]
        store.selectedRepositoryID = repository.id
        await store.loadFiles()
        #expect(store.changeSections.map(\.title) == ["Staged", "Changes"])
        let staged = try #require(store.changeSections.first?.changes.first)
        let unstaged = try #require(store.changeSections.last?.changes.first)
        #expect(staged.file.path == unstaged.file.path)
        #expect(staged.id != unstaged.id)
        store.selectedChangeID = staged.id
        let stagedKey = store.diffKey
        await store.loadDiff()
        #expect(store.document?.original == "before\n")
        #expect(store.document?.modified == "staged\n")
        store.selectedChangeID = unstaged.id
        #expect(store.diffKey != stagedKey)
        #expect(store.document == nil)
        await store.loadDiff()
        #expect(store.document?.original == "staged\n")
        #expect(store.document?.modified == "working\n")
        store.selectedChangeID = nil
        store.isLoadingDiff = true
        await store.loadDiff()
        #expect(store.document == nil)
        #expect(!store.isLoadingDiff)
    }

    @Test func baselineIncludesCommittedAndUntrackedChanges() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "before\n")
        try await fixture.commit()
        try fixture.write("file.txt", "committed\n")
        try await fixture.commit()
        try fixture.write("new.txt", "new\n")
        let repository = try await fixture.repository()
        let baseline = try await GitService.resolve("HEAD~1", in: repository)
        let files = try await GitService.files(in: repository, comparison: .baseline, baseline: baseline)
        #expect(Set(files.map(\.path)) == ["file.txt", "new.txt"])
        let file = try #require(files.first { $0.path == "file.txt" })
        let document = try await GitService.document(file, in: repository, comparison: .baseline, baseline: baseline)
        #expect(document.original == "before\n")
        #expect(document.modified == "committed\n")
    }

    @Test func symlinksCompareTheirTargetsWithoutReadingTargetContents() async throws {
        let fixture = try await Fixture()
        try fixture.write("first.txt", "first\n")
        try fixture.write("second.txt", "second\n")
        let link = fixture.workspace.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "first.txt")
        try await fixture.commit()
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "second.txt")
        let repository = try await fixture.repository()
        let file = try #require(repository.changes.first)
        let document = try await GitService.document(file, in: repository, comparison: .combined, baseline: nil)
        #expect(document.original == "first.txt")
        #expect(document.modified == "second.txt")
    }

    @Test func binaryAndLargeFilesHaveBoundedPreviews() async throws {
        let fixture = try await Fixture()
        try Data([0, 1, 2]).write(to: fixture.workspace.appendingPathComponent("image.bin"))
        try Data(repeating: 65, count: GitService.maximumFileSize + 1).write(to: fixture.workspace.appendingPathComponent("large.txt"))
        let repository = try await fixture.repository()
        for file in repository.changes {
            let document = try await GitService.document(file, in: repository, comparison: .combined, baseline: nil)
            #expect(document.notice != nil)
            #expect(document.original.isEmpty && document.modified.isEmpty)
        }
        try await fixture.commit()
        try fixture.write("large.txt", "small replacement\n")
        let committed = try await fixture.repository()
        let large = try #require(committed.changes.first { $0.path == "large.txt" })
        let document = try await GitService.document(large, in: committed, comparison: .combined, baseline: nil)
        #expect(document.notice != nil, "Reading a large Git blob must also remain bounded")
    }

    @Test @MainActor func cachedComparisonsInvalidateForWorkingAndIndexChanges() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n")
        try await fixture.commit()
        try fixture.write("file.ts", "working one\n")
        let repository = try await fixture.repository()
        let store = WorkspaceStore()
        store.repositories = [repository]
        store.selectedRepositoryID = repository.id
        await store.loadFiles()
        await store.loadDiff()
        #expect(store.document?.original == "before\n")
        #expect(store.document?.modified == "working one\n")
        // Invalidate without relying on the filesystem watcher's debounce or a status refresh.
        try fixture.write("file.ts", "working two with different length\n")
        await store.loadDiff()
        #expect(store.document?.modified == "working two with different length\n")
        try await fixture.git(["add", "file.ts"])
        try fixture.write("file.ts", "working three\n")
        await store.loadDiff()
        #expect(store.document?.original == "working two with different length\n")
        #expect(store.document?.modified == "working three\n")
        store.repositories = [try await fixture.repository()]
        await store.loadFiles()
        store.selectedChangeID = FileChange.ID(path: "file.ts", comparison: .staged)
        await store.loadDiff()
        #expect(store.document?.original == "before\n")
        #expect(store.document?.modified == "working two with different length\n")
        try await fixture.git(["add", "file.ts"])
        await store.loadDiff()
        #expect(store.document?.modified == "working three\n")
    }

    @Test func workspaceJSONCAndSymlinkAliasesDeduplicateRepositories() async throws {
        let fixture = try await Fixture()
        let linked = try await Fixture()
        try FileManager.default.createSymbolicLink(at: fixture.workspace.appendingPathComponent("driver"), withDestinationURL: linked.workspace)
        let json = """
        { // VS Code workspace supports comments and trailing commas.
            "folders": [{"path": "."}, {"path": "./driver"}, {"path": "./driver"},],
        }
        """
        try fixture.write("test.code-workspace", json)
        let project = WorkspaceProject(id: "fixture", name: "Fixture", directory: fixture.workspace.path)
        let repositories = try await ProjectDiscovery.repositories(in: project)
        #expect(repositories.count == 2)
        #expect(repositories.map(\.name) == ["workspace", "driver"])
        #expect(repositories[1].directory == linked.workspace.resolvingSymlinksInPath().path)
    }

    @Test func cancelledProcessesExitPromptly() async throws {
        let task = Task { try await CommandRunner.run("/bin/sleep", ["30"]) }
        try await Task.sleep(for: .milliseconds(50))
        let clock = ContinuousClock()
        let started = clock.now
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch is CancellationError { }
        #expect(started.duration(to: clock.now) < .seconds(2))
    }

    @Test func linkedWorktreesHaveIndependentChangesAndMetadata() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "before\n")
        try await fixture.commit()
        let worktree = fixture.root.appendingPathComponent("review")
        try await fixture.git(["worktree", "add", "-b", "review", worktree.path])
        try Data("changed in worktree\n".utf8).write(to: worktree.appendingPathComponent("file.txt"))
        let repository = try await GitService.status(Repository(name: "review", directory: worktree.path))
        #expect(repository.branch == "review")
        #expect(repository.name == fixture.workspace.lastPathComponent)
        #expect(repository.changes.map(\.path) == ["file.txt"])
        #expect(repository.gitDirectory.hasSuffix("/worktrees/review"))
        let original = try await fixture.repository()
        #expect(original.changes.isEmpty)
    }

    @Test func aDirectoryInsideARepositoryDoesNotContainThatParentRepository() async throws {
        let fixture = try await Fixture()
        try fixture.write("web/index.html", "content\n")
        let project = WorkspaceProject(id: "web", name: "Web", directory: fixture.workspace.appendingPathComponent("web").path)
        #expect(try await ProjectDiscovery.repositories(in: project).isEmpty)
    }
}
