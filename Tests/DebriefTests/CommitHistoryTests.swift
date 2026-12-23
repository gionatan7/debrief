import Foundation
import Testing
@testable import Debrief

struct CommitHistoryTests {
    @Test func historyPagesArePinnedToTheSelectedHeadAndRetainMetadata() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "initial\n")
        try await fixture.git(["add", "file.txt"])
        try await fixture.git(["commit", "-m", "Initial"])
        try fixture.write("file.txt", "second\n")
        try await fixture.git(["commit", "-am", "Second commit"])
        let repository = try await fixture.repository()
        let first = try await GitService.commitPage(in: repository, offset: 0, pageSize: 1)
        let newest = try #require(first.commits.first)
        #expect(newest.subject == "Second commit")
        #expect(newest.author == "Debrief Tests")
        #expect(newest.date.timeIntervalSince1970 > 0)
        #expect(newest.id == repository.head)
        #expect(first.hasMore)

        try fixture.write("file.txt", "third\n")
        try await fixture.commit()
        let next = try await GitService.commitPage(in: repository, offset: 1, pageSize: 1)
        #expect(next.commits.map(\.subject) == ["Initial"])
        #expect(next.commits.first?.id == newest.firstParent)
        #expect(next.commits.first?.firstParent == nil)
        #expect(!next.hasMore)
    }

    @Test func commitPreviewsReadHistoricalBlobsAndHandleRootCommits() async throws {
        let fixture = try await Fixture()
        let old = "old name\nentry.txt", new = "new name\nentry.txt"
        try fixture.write(old, "original\n")
        try await fixture.commit()
        try await fixture.git(["mv", "--", old, new])
        try await fixture.commit()
        try fixture.write(new, "uncommitted\n")
        let repository = try await fixture.repository()
        let page = try await GitService.commitPage(in: repository, offset: 0)
        let rename = try #require(page.commits.first)
        let renameChanges = try await GitService.commitChanges(rename, in: repository)
        let file = try #require(renameChanges.files.first)
        #expect(file.path == new)
        #expect(file.originalPath == old)
        #expect(renameChanges.statistics[new] == LineChangeStats())
        #expect(renameChanges.statistics[old] == nil)
        let renamed = try await GitService.document(file, in: repository, comparison: .baseline,
                                                     baseline: rename.firstParent, targetCommit: rename.id)
        #expect(renamed.original == "original\n")
        #expect(renamed.modified == "original\n")
        #expect(renamed.modifiedLabel == rename.shortID)

        let root = try #require(page.commits.last)
        let rootChanges = try await GitService.commitChanges(root, in: repository)
        let added = try #require(rootChanges.files.first)
        #expect(rootChanges.statistics[old] == LineChangeStats(additions: 1))
        #expect(rootChanges.total == LineChangeStats(additions: 1))
        let initial = try await GitService.document(added, in: repository, comparison: .baseline,
                                                     baseline: nil, targetCommit: root.id)
        #expect(initial.changeKind == .added)
        #expect(initial.modified == "original\n")
    }

    @Test @MainActor func commitCountsUseTheFirstParentAndIgnoreWorkingChanges() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "keep\nold\nend\n")
        try await fixture.commit()
        try await fixture.git(["switch", "-c", "topic"])
        try fixture.write("file.txt", "keep\nnew\nmore\nend\n")
        try Data([0, 0xff]).write(to: fixture.workspace.appendingPathComponent("image.bin"))
        try await fixture.commit()
        try await fixture.git(["switch", "main"])
        try fixture.write("main.txt", "Only on main\n")
        try await fixture.commit()
        try await fixture.git(["merge", "--no-ff", "-m", "Merge topic", "topic"])
        try fixture.write("file.txt", "uncommitted\n")

        let repository = try await fixture.repository()
        let history = CommitHistory()
        await history.open(repository)
        let merge = try #require(history.selected)
        #expect(merge.parents.count == 2)
        await history.loadFiles(for: merge, in: repository)
        let changes = try #require(history.changes)
        #expect(changes.files.map(\.path) == ["file.txt", "image.bin"])
        #expect(changes.statistics["file.txt"] == LineChangeStats(additions: 2, deletions: 1))
        #expect(changes.statistics["image.bin"]?.isBinary == true)
        #expect(changes.total == LineChangeStats(additions: 2, deletions: 1))

        history.selectedID = merge.firstParent
        #expect(history.changes == nil)
        let parent = try #require(history.selected)
        await history.loadFiles(for: parent, in: repository)
        #expect(history.changes?.total == LineChangeStats(additions: 1))
    }

    @Test @MainActor func comparisonFromHistoryUsesExactCommitAndCurrentHead() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "first\n")
        try await fixture.commit()
        try fixture.write("file.txt", "second\n")
        try await fixture.commit()
        try fixture.write("file.txt", "working\n")
        let repository = try await fixture.repository()
        let page = try await GitService.commitPage(in: repository, offset: 0)
        let base = try #require(page.commits.last)
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("app-data"))
        store.repositories = [repository]
        store.selectedRepositoryID = repository.id
        store.browsingCommits = true
        await store.selectComparison(.baseline, baseline: base.id, includeUncommitted: false)
        #expect(!store.browsingCommits)
        #expect(store.resolvedBaseline == base.id)
        #expect(store.document?.original == "first\n")
        #expect(store.document?.modified == "second\n")
        #expect(try await fixture.repository().changes.count == 1)
    }
}
