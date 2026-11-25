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
        let file = try #require(try await GitService.commitFiles(rename, in: repository).first)
        #expect(file.path == new)
        #expect(file.originalPath == old)
        let renamed = try await GitService.document(file, in: repository, comparison: .baseline,
                                                     baseline: rename.firstParent, targetCommit: rename.id)
        #expect(renamed.original == "original\n")
        #expect(renamed.modified == "original\n")
        #expect(renamed.modifiedLabel == rename.shortID)

        let root = try #require(page.commits.last)
        let added = try #require(try await GitService.commitFiles(root, in: repository).first)
        let initial = try await GitService.document(added, in: repository, comparison: .baseline,
                                                     baseline: nil, targetCommit: root.id)
        #expect(initial.changeKind == .added)
        #expect(initial.modified == "original\n")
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
