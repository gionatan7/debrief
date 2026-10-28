import Foundation
import Testing
import DebriefControl
@testable import Debrief

@MainActor struct ReviewLifecycleTests {
    private func capture(_ fixture: Fixture, library: ReviewLibrary, thread: String = "chat-a") async throws -> ReviewRecord {
        try fixture.write("file.ts", "const value = 1;\n"); try await fixture.commit()
        try fixture.write("file.ts", "const value = 2;\n")
        return try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil,
            title: "Review lifecycle", paths: ["file.ts"], mutationID: UUID().uuidString, threadID: thread)
    }

    @Test func archiveDiscardAndRestoreKeepEverySnapshotAndDoNotResurrectHistory() async throws {
        let fixture = try await Fixture()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let first = try await capture(fixture, library: store.reviewLibrary)
        try fixture.write("file.ts", "const value = 3;\n")
        let next = try await store.reviewLibrary.update(first.id, expectedRevision: first.revision, title: nil, paths: nil, mutationID: UUID().uuidString, threadID: "chat-a")
        let repository = try await fixture.repository()
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        await store.reloadReviews(); try await store.showReview(next.id, validate: false)
        let source = try await fixture.git(["status", "--porcelain=v1"])
        let contents = try await store.reviewLibrary.content(next.id, next.files[0].id, side: "after")
        let control = AppControl(store: store, startServer: false)
        let archived = await control.respond(ControlRequest("reviews.archive", ["review": next.id, "expected-revision": "1", "thread": "chat-a"]))
        #expect(archived.ok && archived.result?["state"] == .string("archived"))
        #expect(store.currentRepositoryReviews.isEmpty && store.reviewGroups.isEmpty && store.activeReview == nil)
        #expect(store.reviewSummaries.count == 2 && store.reviewSummaries.allSatisfy { $0.disposition == .archived })
        let repeated = try await store.reviewLibrary.setDisposition(next.id, state: .archived, expectedRevision: 1)
        #expect(repeated.stateChangedAt == archived.result?["stateChangedAt"]?.string)
        let active = await control.respond(ControlRequest("reviews.list", ["repository": repository.id]))
        if case let .array(items) = active.result?["items"] { #expect(items.isEmpty) } else { Issue.record("Expected review list") }
        let archiveList = await control.respond(ControlRequest("reviews.list", ["repository": repository.id, "state": "archived"]))
        if case let .array(items) = archiveList.result?["items"] { #expect(items.count == 2) } else { Issue.record("Expected archived snapshots") }
        let reopened = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        #expect(try await reopened.list().allSatisfy { $0.disposition == .archived })
        let discarded = await control.respond(ControlRequest("reviews.discard", ["review": first.id]))
        #expect(discarded.ok && discarded.result?["state"] == .string("discarded"))
        #expect(try await reopened.content(next.id, next.files[0].id, side: "after") == contents)
        #expect(try await fixture.git(["status", "--porcelain=v1"]) == source)
        let restored = await control.respond(ControlRequest("reviews.restore", ["review": next.id, "expected-revision": "1"]))
        #expect(restored.ok && store.currentRepositoryReviews.map(\.id) == [next.id])
        #expect(store.reviewGroups.map(\.id) == [next.id])
        // Deleting an archived head must not make its retained predecessor active again.
        _ = try await store.changeReviewDisposition(next.id, to: .archived)
        let plan = try await store.reviewLibrary.purgePlan(StorageFilter(scope: .text, reviewID: next.id))
        #expect(try await store.reviewLibrary.applyStoragePlan(plan).errors.isEmpty)
        await store.reloadReviews()
        #expect(store.currentRepositoryReviews.isEmpty && store.reviewSummaries.map(\.id) == [first.id])
        #expect(store.reviewSummaries.first?.disposition == .archived)
    }

    @Test func automaticArchiveRecordsRealCommitsAndRejectsStaleOrForeignRequests() async throws {
        let fixture = try await Fixture()
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let first = try await capture(fixture, library: library)
        let next = try await library.update(first.id, expectedRevision: 1, title: nil, paths: nil, mutationID: UUID().uuidString, threadID: "chat-a")
        await #expect(throws: (any Error).self) { try await library.setDisposition(first.id, state: .archived, expectedRevision: first.revision) }
        await #expect(throws: (any Error).self) { try await library.setDisposition(next.id, state: .archived, threadID: "chat-b") }
        await #expect(throws: (any Error).self) { try await library.setDisposition(next.id, state: .archived, commits: ["HEAD"]) }
        await #expect(throws: (any Error).self) { try await library.setDisposition(next.id, state: .archived, commits: [String(repeating: "f", count: 40)]) }
        #expect(try await library.list().allSatisfy { $0.disposition == .active })
        try await fixture.commit()
        let hash = String(decoding: try await fixture.git(["rev-parse", "HEAD"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let before = try await fixture.git(["status", "--porcelain=v1"])
        let archived = try await library.setDisposition(next.id, state: .archived, expectedRevision: next.revision, commits: [hash, hash], threadID: "chat-a")
        #expect(archived.committedRevisions == [hash] && archived.disposition == .archived)
        #expect(try await fixture.git(["status", "--porcelain=v1"]) == before)
        await #expect(throws: (any Error).self) {
            try await library.update(next.id, expectedRevision: next.revision, title: nil, paths: nil, mutationID: UUID().uuidString, threadID: "chat-a")
        }
        let block = try #require(next.files.first?.blocks.first)
        await #expect(throws: (any Error).self) {
            try await library.submit(ReviewSubmission(version: 1, reviewID: next.id, expectedRevision: next.revision, mutationID: UUID().uuidString,
                proposals: [], explanations: [BlockExplanation(blockID: block.id, kind: "feature", what: "Change the value.", why: "Exercise archival.")], merge: true))
        }
        _ = try await library.setDisposition(next.id, state: .active)
        let restored = try await library.submit(ReviewSubmission(version: 1, reviewID: next.id, expectedRevision: next.revision, mutationID: UUID().uuidString,
            proposals: [], explanations: [BlockExplanation(blockID: block.id, kind: "feature", what: "Change the value.", why: "Exercise restored annotations.")], merge: true))
        #expect(restored.explanations.count == 1)
    }

    @Test func closingOneChatKeepsOtherActiveReviewsAndPlainDiffsAvailable() async throws {
        let fixture = try await Fixture()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let first = try await capture(fixture, library: store.reviewLibrary)
        let repository = try await fixture.repository()
        let other = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil,
            title: "Other chat", paths: ["file.ts"], mutationID: UUID().uuidString, threadID: "chat-b")
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        await store.loadFiles(); await store.loadDiff(); await store.reloadReviews()
        try await store.showReview(other.id, validate: false)
        let document = store.reviewDocument, file = store.selectedReviewFileID
        _ = try await store.changeReviewDisposition(first.id, to: .discarded)
        #expect(store.activeReview?.id == other.id && store.reviewDocument == document && store.selectedReviewFileID == file)
        #expect(store.currentRepositoryReviews.map(\.id) == [other.id])
        _ = try await store.changeReviewDisposition(other.id, to: .archived)
        #expect(store.activeReview == nil && store.reviewGroups.isEmpty)
        await store.setReviewMode(false)
        #expect(store.document?.modified == "const value = 2;\n")
    }

    @Test func lifecycleFlagsParseWithoutMutationIDs() throws {
        for action in ["archive", "discard", "restore"] {
            let request = try CLIArguments.parse(["reviews", action, "review", "--expected-revision", "2", "--thread", "chat-a"])
            #expect(request.operation == "reviews." + action && request.arguments["thread"] == "chat-a")
        }
        #expect(try CLIArguments.parse(["reviews", "list", "--state", "all"]).arguments["state"] == "all")
        #expect(try CLIArguments.parse(["reviews", "archive", "review", "--commits", "abc123,def456"]).arguments["commits"] == "abc123,def456")
    }
}
