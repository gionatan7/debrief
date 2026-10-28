import Foundation
import Testing
import DebriefControl
@testable import Debrief

struct StorageTests {
    private func review(_ fixture: Fixture, library: ReviewLibrary) async throws -> ReviewRecord {
        try fixture.write("file.ts", "const value = 1;\n")
        try await fixture.commit()
        try fixture.write("file.ts", "const value = 2;\n")
        let record = try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Retention fixture", paths: nil, mutationID: UUID().uuidString)
        let ids = record.files.flatMap(\.blocks).map(\.id)
        return try await library.submit(ReviewSubmission(version: 1, reviewID: record.id, expectedRevision: record.revision, mutationID: UUID().uuidString,
            proposals: [ProposedCommit(id: "fix", message: "fix: update fixture value", purpose: "Exercise retention without changing source files.", blockIDs: ids, dependsOn: [])],
            explanations: ids.map { BlockExplanation(blockID: $0, kind: "bug", what: "Update the initial value.", why: "Cover the captured edit in the retention fixture.") }))
    }

    private func attach(_ record: ReviewRecord, fixture: Fixture, library: ReviewLibrary) async throws -> ReviewRecord {
        // A tiny PNG exercises import; it is test data, not claimed product evidence.
        let image = fixture.root.appendingPathComponent("image.png")
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a9xkAAAAASUVORK5CYII="
        try #require(Data(base64Encoded: png)).write(to: image)
        let validation = try await library.validate(record.id)
        return try await library.attach(EvidenceInput(reviewID: record.id, expectedRevision: record.revision, mutationID: UUID().uuidString,
            proposalID: "fix", path: image.path, caption: "Retention image fixture", stateID: #require(validation.proposalStates.first).after,
            scope: "proposal", phase: "after", capturedAt: nil))
    }

    @Test func independentImageAndTextRetentionPreserveNotesAndCaptions() async throws {
        let fixture = try await Fixture()
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        var record = try await review(fixture, library: library)
        record = try await attach(record, fixture: fixture, library: library)
        record = try await attach(record, fixture: fixture, library: library)
        let now = Date()
        record.evidence[0].importedAt = ISO8601DateFormatter().string(from: now.addingTimeInterval(-40 * 86400))
        record.evidence[1].importedAt = ISO8601DateFormatter().string(from: now.addingTimeInterval(-2 * 86400))
        try await library.persist(record)
        #expect(try await library.retention() == RetentionPolicy())
        #expect(try await library.cleanupPlan(now: now).isEmpty)
        let sourceStatus = try await fixture.git(["status", "--porcelain=v1"])
        try await library.setRetention(RetentionPolicy(imageDays: 30, textDays: nil))
        let plan = try await library.cleanupPlan(now: now)
        #expect(plan.reviews.isEmpty && plan.imageCount == 1 && plan.bytes > 0)
        let report = try await library.applyStoragePlan(plan)
        #expect(report.errors.isEmpty && report.removedImages == 1)
        let kept = try await library.load(record.id)
        #expect(kept.explanations == record.explanations && kept.proposals == record.proposals)
        #expect(kept.evidence[0].purgedAt != nil && kept.evidence[1].purgedAt == nil)
        #expect(kept.evidence[0].caption == record.evidence[0].caption)
        let validation = try await library.validate(record.id)
        #expect(validation.evidenceStatus[kept.evidence[0].id] == "purged" && validation.complete)
        #expect(try await library.content(record.id, #require(record.files.first).id, side: "after") == "const value = 2;\n")
        let inventory = try await library.storageInventory()
        #expect(inventory.entries.first?.imageCount == 1 && inventory.textBytes > 0)
        let reloaded = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        #expect(try await reloaded.retention().imageDays == 30)
        #expect(try await reloaded.retention().textDays == nil)
        // Text expires from capture and removes the complete review, even if image retention is never.
        try await library.setRetention(RetentionPolicy(imageDays: nil, textDays: 90))
        let later = try await library.cleanupPlan(now: now.addingTimeInterval(91 * 86400))
        #expect(later.reviews.count == 1 && later.imageCount == 1)
        let removed = try await library.applyStoragePlan(later)
        #expect(removed.removedReviewIDs == [record.id])
        #expect(try await library.list().isEmpty)
        #expect(try await fixture.git(["status", "--porcelain=v1"]) == sourceStatus)
    }

    @Test func purgePreviewRejectsChangedRevisionAndSupportsRepositoryFilter() async throws {
        let fixture = try await Fixture()
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let record = try await review(fixture, library: library)
        #expect(try await library.purgePlan(StorageFilter(scope: .text, repository: "/other/repository")).isEmpty)
        #expect(try await library.purgePlan(StorageFilter(scope: .text, reviewID: record.id, olderThanDays: 1)).isEmpty)
        let preview = try await library.purgePlan(StorageFilter(scope: .text, reviewID: record.id))
        #expect(!preview.isEmpty)
        #expect(try await library.list().count == 1)
        _ = try await library.submit(ReviewSubmission(version: 1, reviewID: record.id, expectedRevision: record.revision, mutationID: UUID().uuidString,
                                                       proposals: record.proposals, explanations: record.explanations))
        do { _ = try await library.applyStoragePlan(preview); Issue.record("Accepted stale purge preview") }
        catch { #expect(error.localizedDescription.contains("preview")) }
        #expect(try await library.list().count == 1)
        #expect(throws: (any Error).self) { try RetentionPolicy(imageDays: 0).validate() }
        #expect(throws: (any Error).self) { try RetentionPolicy(textDays: -1).validate() }
    }

    @Test func committedDeletionIsRecoveredEvenWithManualRetention() async throws {
        let fixture = try await Fixture()
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let record = try await review(fixture, library: library)
        let pending = fixture.root.appendingPathComponent("Data/Reviews/PendingDelete-" + UUID().uuidString)
        try FileManager.default.moveItem(at: fixture.root.appendingPathComponent("Data/Reviews/" + record.id), to: pending)
        let reloaded = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        #expect(try await reloaded.list().isEmpty)
        #expect(try await reloaded.storageInventory().pendingBytes > 0)
        let plan = try await reloaded.cleanupPlan()
        #expect(plan.pending.count == 1)
        let result = try await reloaded.applyStoragePlan(plan)
        #expect(result.errors.isEmpty && result.removedBytes > 0)
        #expect(!FileManager.default.fileExists(atPath: pending.path))
    }
    @Test func failedMetadataSaveDoesNotDeleteImages() async throws {
        let fixture = try await Fixture()
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        var record = try await review(fixture, library: library)
        record = try await attach(record, fixture: fixture, library: library)
        let folder = fixture.root.appendingPathComponent("Data/Reviews/" + record.id)
        let metadata = folder.appendingPathComponent("review.json")
        let backup = folder.appendingPathComponent("saved.json")
        try FileManager.default.moveItem(at: metadata, to: backup)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        let plan = try await library.purgePlan(StorageFilter(scope: .images, reviewID: record.id))
        let report = try await library.applyStoragePlan(plan)
        #expect(!report.errors.isEmpty && report.removedImages == 0)
        let evidence = try #require(record.evidence.first)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(evidence.relativePath).path))
        #expect(try await library.load(record.id).evidence.first?.purgedAt == nil)
        try FileManager.default.removeItem(at: metadata)
        try FileManager.default.moveItem(at: backup, to: metadata)
    }

    @Test func explicitTextPurgeCanRemoveUnreadableReview() async throws {
        let fixture = try await Fixture()
        let data = fixture.root.appendingPathComponent("Data")
        let library = ReviewLibrary(directory: data)
        let record = try await review(fixture, library: library)
        try Data("invalid JSON".utf8).write(to: data.appendingPathComponent("Reviews/" + record.id + "/review.json"))
        let reloaded = ReviewLibrary(directory: data)
        #expect(try await reloaded.storageInventory().entries.first?.title == "Unreadable review")
        let plan = try await reloaded.purgePlan(StorageFilter(scope: .text, reviewID: record.id))
        #expect(plan.reviews.count == 1)
        let report = try await reloaded.applyStoragePlan(plan)
        #expect(report.errors.isEmpty && report.removedReviewIDs == [record.id])
        #expect(try await reloaded.storageInventory().entries.isEmpty)
    }

    @Test @MainActor func partialPurgeFailureReturnsStructuredCLIError() async throws {
        let fixture = try await Fixture()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let library = store.reviewLibrary
        var record = try await review(fixture, library: library)
        record = try await attach(record, fixture: fixture, library: library)
        let folder = fixture.root.appendingPathComponent("Data/Reviews/" + record.id)
        let metadata = folder.appendingPathComponent("review.json"), backup = folder.appendingPathComponent("saved.json")
        try FileManager.default.moveItem(at: metadata, to: backup)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        let control = AppControl(store: store, startServer: false)
        let preview = await control.respond(ControlRequest("storage.purge", ["scope": "images", "review": record.id]))
        let id = try #require(preview.result?["planID"]?.string)
        let response = await control.respond(ControlRequest("storage.purge", ["scope": "images", "review": record.id, "confirm": "true", "plan-id": id]))
        #expect(!response.ok && response.code == "cleanup_incomplete")
        #expect(response.result?["removedImages"] == .number(0))
        try FileManager.default.removeItem(at: metadata)
        try FileManager.default.moveItem(at: backup, to: metadata)
    }

}
