import Foundation
import Testing
import DebriefControl
import CoreGraphics
import ImageIO
@testable import Debrief

@MainActor struct ScopedReviewTests {
    private func lines(_ first: String, _ last: String) -> String {
        ([first] + (2..<40).map { "line \($0)" } + [last]).joined(separator: "\n") + "\n"
    }

    private func annotate(_ record: ReviewRecord, library: ReviewLibrary) async throws -> ReviewRecord {
        let blocks = record.files.flatMap(\.blocks)
        return try await library.submit(ReviewSubmission(version: 1, reviewID: record.id, expectedRevision: record.revision, mutationID: UUID().uuidString,
            proposals: [ProposedCommit(id: "change", message: "fix: update behavior", purpose: "Explain this work.", blockIDs: blocks.map(\.id), dependsOn: [])],
            explanations: blocks.map { BlockExplanation(blockID: $0.id, kind: "bug", what: $0.after, why: "Correct the fixture behavior.") }))
    }

    @Test func selectingBlocksProjectsOnlyOwnedHunksAndPreservesSourceAndIndex() async throws {
        let fixture = try await Fixture()
        try fixture.write("shared.ts", lines("original first", "original last")); try await fixture.commit()
        let working = lines("our change", "another thread")
        try fixture.write("shared.ts", working)
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let full = try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Current chat", paths: ["shared.ts"], mutationID: UUID().uuidString, threadID: "chat-a")
        #expect(full.files[0].blocks.count == 2)
        let first = try #require(full.files[0].blocks.first { $0.after.contains("our change") })
        let mutation = UUID().uuidString
        var scoped = try await library.scope(full.id, blockIDs: [first.id], expectedRevision: 1, mutationID: mutation)
        #expect(scoped.groupID == full.groupID && scoped.previousReviewID == full.id && scoped.threadID == "chat-a")
        let after = try await library.content(scoped.id, scoped.files[0].id, side: "after")
        #expect(after == lines("our change", "original last"))
        #expect(try await library.sourceState(scoped) == "matches")
        #expect(try String(contentsOf: fixture.workspace.appendingPathComponent("shared.ts"), encoding: .utf8) == working)
        #expect(try await fixture.git(["diff", "--cached"]).isEmpty)
        #expect(try await library.scope(full.id, blockIDs: [first.id], expectedRevision: 1, mutationID: mutation).id == scoped.id)
        scoped = try await annotate(scoped, library: library)
        let result = try await library.validate(scoped.id)
        #expect(result.sequence == "patches_apply_in_order" && result.unassignedBlockIDs.isEmpty && result.unexplainedBlockIDs.isEmpty)
        #expect(result.sourceState == "matches")
        try fixture.write("shared.ts", lines("our change", "foreign work changed again"))
        #expect(try await library.sourceState(scoped) == "stale", "Fresh source checks include omitted hunks without displaying them")
        #expect(try await library.load(full.id).files[0].blocks.count == 2)
    }

    @Test func scopeRejectsEmptyUnknownAndPartialStructuralSelections() async throws {
        let fixture = try await Fixture()
        try fixture.write("old.ts", lines("before first", "before last")); try await fixture.commit()
        try await fixture.git(["mv", "old.ts", "new.ts"])
        try fixture.write("new.ts", lines("after first", "after last"))
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let full = try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Rename", paths: nil, mutationID: UUID().uuidString)
        #expect(full.files[0].oldPath == "old.ts" && full.files[0].blocks.count == 2)
        await #expect(throws: (any Error).self) { try await library.scope(full.id, blockIDs: [], expectedRevision: 1, mutationID: UUID().uuidString) }
        await #expect(throws: (any Error).self) { try await library.scope(full.id, blockIDs: ["unknown"], expectedRevision: 1, mutationID: UUID().uuidString) }
        await #expect(throws: (any Error).self) { try await library.scope(full.id, blockIDs: [full.files[0].blocks[0].id], expectedRevision: 1, mutationID: UUID().uuidString) }
        #expect(try await library.list().count == 1, "Failed scope operations leave no partial snapshots")
    }

    @Test func updatesKeepUnchangedNotesAndMergeOnlyNewExplanations() async throws {
        let fixture = try await Fixture()
        try fixture.write("shared.ts", lines("before first", "before last")); try await fixture.commit()
        try fixture.write("shared.ts", lines("first change", "stable change"))
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        var first = try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Named work", paths: nil, mutationID: UUID().uuidString, threadID: "chat-a")
        first = try await annotate(first, library: library)
        try fixture.write("shared.ts", lines("revised first change", "stable change"))
        let mutation = UUID().uuidString
        var next = try await library.update(first.id, expectedRevision: first.revision, title: nil, paths: nil, mutationID: mutation, threadID: "chat-a")
        #expect(next.id != first.id && next.title == first.title && next.groupID == first.groupID)
        #expect(next.explanations.count == 1 && next.explanations[0].what == "stable change\n")
        #expect(try await library.load(first.id).explanations.count == 2, "Previous snapshots remain intact")
        #expect(try await library.update(first.id, expectedRevision: first.revision, title: nil, paths: nil, mutationID: mutation, threadID: "chat-a").id == next.id)
        await #expect(throws: (any Error).self) { try await library.update(first.id, expectedRevision: first.revision, title: "Different request", paths: nil, mutationID: mutation, threadID: "chat-a") }
        await #expect(throws: (any Error).self) { try await library.update(first.id, expectedRevision: first.revision, title: nil, paths: nil, mutationID: UUID().uuidString, threadID: "chat-a") }
        await #expect(throws: (any Error).self) { try await library.update(next.id, expectedRevision: next.revision, title: nil, paths: nil, mutationID: UUID().uuidString, threadID: "chat-b") }
        let changed = try #require(next.files[0].blocks.first { $0.after.contains("revised") })
        next = try await library.submit(ReviewSubmission(version: 1, reviewID: next.id, expectedRevision: next.revision, mutationID: UUID().uuidString,
            proposals: [ProposedCommit(id: "change", message: "fix: update behavior", purpose: "Explain this work.", blockIDs: next.files.flatMap(\.blocks).map(\.id), dependsOn: [])],
            explanations: [BlockExplanation(blockID: changed.id, kind: "bug", what: "Explain the revised change.", why: "Handle the additional case.")], merge: true))
        #expect(next.explanations.count == 2)
        let validation = try await library.validate(next.id)
        #expect(validation.sequence == "patches_apply_in_order" && validation.sourceState == "matches" && validation.unexplainedBlockIDs.isEmpty)
        let key = await library.replayValidationCache?.key
        _ = try await library.validate(next.id)
        #expect(await library.replayValidationCache?.key == key)
        try fixture.write("shared.ts", lines("source changed", "stable change"))
        #expect(try await library.validate(next.id).sourceState == "stale", "Cached replay never skips current source validation")
    }

    @Test func multipleThreadsKeepIndependentCurrentGroupsAndSelection() async throws {
        let fixture = try await Fixture(), other = try await Fixture()
        try fixture.write("a.ts", "before\n"); try fixture.write("b.ts", "before\n"); try await fixture.commit()
        try fixture.write("a.ts", "first\n"); try fixture.write("b.ts", "second\n")
        let repository = try await fixture.repository()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        let first = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "First chat", paths: ["a.ts"], mutationID: UUID().uuidString, threadID: "chat-a")
        await store.reloadReviews(); try await store.showReview(first.id)
        let second = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Second chat", paths: ["b.ts"], mutationID: UUID().uuidString, threadID: "chat-b")
        await store.reloadReviews()
        #expect(store.currentRepositoryReviews.count == 2 && store.reviewGroups.count == 2)
        #expect(store.activeReview?.id == first.id, "Another chat must not steal the selected review")
        let replaced = try await store.reviewLibrary.update(first.id, expectedRevision: 1, title: nil, paths: nil, mutationID: UUID().uuidString, threadID: "chat-a")
        await store.reloadReviews()
        #expect(store.activeReview?.id == replaced.id)
        #expect(Set(store.currentRepositoryReviews.map(\.id)) == Set([replaced.id, second.id]))
        #expect(store.reviewGroups.count == 2 && store.repositoryReviews.count == 3)
        let control = AppControl(store: store, startServer: false)
        let scoped = await control.respond(ControlRequest("reviews.list", ["thread": "chat-b"]))
        #expect(scoped.ok)
        if case let .array(items) = scoped.result?["items"] { #expect(items.count == 1) }
        else { Issue.record("Expected a paginated review list") }
        let reopened = await control.respond(ControlRequest("reviews.validate", ["review": second.id, "show": "true"]))
        #expect(reopened.ok && store.activeReview?.id == second.id && store.reviewValidation?.reviewID == second.id)
        store.selectedRepositoryID = other.workspace.path
        await store.reloadReviews()
        #expect(store.reviewGroups.isEmpty && store.currentRepositoryReviews.isEmpty)
    }

    @Test func scopedCLIFlagsAreStrict() throws {
        let update = try CLIArguments.parse(["reviews", "update", "review", "--expected-revision", "2", "--mutation-id", UUID().uuidString, "--thread", "chat-a"])
        #expect(update.operation == "reviews.update" && update.arguments["thread"] == "chat-a")
        #expect(try CLIArguments.parse(["reviews", "blocks", "review", "--unexplained", "true"]).arguments["unexplained"] == "true")
        #expect(try CLIArguments.parse(["reviews", "blocks", "review", "--summary", "true"]).arguments["summary"] == "true")
        for command in ["capture", "update", "scope"] {
            let arguments = ["reviews", command] + (command == "capture" ? [] : ["review"]) + ["--show", "false"]
            #expect(try CLIArguments.parse(arguments).arguments["show"] == "false")
        }
        #expect(throws: (any Error).self) { try CLIArguments.parse(["reviews", "validate", "review", "--show", "yes"]) }
        #expect(throws: (any Error).self) { try CLIArguments.parse(["reviews", "blocks", "review", "--summary", "yes"]) }
    }

    @Test func chatCaptureRequiresAnExplicitFileScopeOrAllChangesOptIn() async throws {
        let fixture = try await Fixture()
        try fixture.write("owned.ts", "one\n"); try fixture.write("foreign.ts", "two\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let control = AppControl(store: store, startServer: false)
        let args = ["repository": fixture.workspace.path, "title": "Chat scope", "thread": "chat-a", "mutation-id": UUID().uuidString]
        let rejected = await control.respond(ControlRequest("reviews.capture", args))
        #expect(!rejected.ok && rejected.error?.contains("--paths-file") == true)
        #expect(try await store.reviewLibrary.list().isEmpty)
        let paths = fixture.root.appendingPathComponent("paths.json")
        try JSONEncoder().encode(["owned.ts"]).write(to: paths)
        var scoped = args; scoped["paths-file"] = paths.path
        let accepted = await control.respond(ControlRequest("reviews.capture", scoped))
        #expect(accepted.ok)
        let id = try #require(accepted.result?["id"]?.string)
        #expect(try await store.reviewLibrary.load(id).files.map(\.path) == ["owned.ts"])
        #expect(store.repositories.isEmpty && store.selectedRepositoryID == nil, "Capture must not need project-picker setup or change selection")
    }

    @Test func replacingTheLegacyHeadDoesNotResurrectOlderReviews() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n"); try await fixture.commit(); try fixture.write("file.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let repository = try await fixture.repository()
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        _ = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Old legacy", paths: nil, mutationID: UUID().uuidString)
        let head = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Legacy head", paths: nil, mutationID: UUID().uuidString)
        let update = try await store.reviewLibrary.update(head.id, expectedRevision: 1, title: nil, paths: nil, mutationID: UUID().uuidString, threadID: "chat-a")
        await store.reloadReviews()
        #expect(store.repositoryReviews.count == 3)
        #expect(store.currentRepositoryReviews.map(\.id) == [update.id])
    }

    @Test func updatedEvidenceSurvivesRemovingThePreviousSnapshotsImage() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n"); try await fixture.commit(); try fixture.write("file.ts", "after\n")
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        var record = try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Evidence fixture", paths: nil, mutationID: UUID().uuidString, threadID: "chat-a")
        record = try await annotate(record, library: library)
        let url = fixture.root.appendingPathComponent("evidence.png")
        let provider = try #require(CGDataProvider(data: Data([255, 0, 0, 255]) as CFData))
        let image = try #require(CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil); #expect(CGImageDestinationFinalize(destination))
        record = try await library.attach(EvidenceInput(reviewID: record.id, expectedRevision: record.revision, mutationID: UUID().uuidString,
            proposalID: "change", path: url.path, caption: "Combined workspace fixture", stateID: record.fingerprint, scope: "combined", phase: "after", capturedAt: nil))
        let updated = try await library.update(record.id, expectedRevision: record.revision, title: nil, paths: nil, mutationID: UUID().uuidString, threadID: "chat-a")
        let oldURL = try await library.evidenceURL(record.id, evidenceID: record.evidence[0].id)
        let newURL = try await library.evidenceURL(updated.id, evidenceID: updated.evidence[0].id)
        let expected = try Data(contentsOf: oldURL)
        try FileManager.default.removeItem(at: oldURL)
        #expect(try Data(contentsOf: newURL) == expected)
        #expect(try await library.validate(updated.id).complete)
    }
}
