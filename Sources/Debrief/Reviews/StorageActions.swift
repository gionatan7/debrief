import Foundation
import DebriefControl

extension WorkspaceStore {
    func refreshStorage() async {
        do { storageInventory = try await reviewLibrary.storageInventory(); storageError = nil }
        catch { storageError = error.localizedDescription }
    }

    func startRetentionCleanup() {
        guard maintenanceTask == nil else { return }
        maintenanceTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.runRetentionCleanup()
                do { try await Task.sleep(for: .seconds(3600)) } catch { return }
            }
        }
    }

    func runRetentionCleanup() async {
        guard !storageBusy else { return }
        do {
            let plan = try await reviewLibrary.cleanupPlan()
            if !plan.isEmpty { _ = try await applyStorage(plan) }
        } catch { storageError = error.localizedDescription }
    }

    func saveRetention(_ policy: RetentionPolicy) async throws -> StorageReport {
        try await reviewLibrary.setRetention(policy)
        let plan = try await reviewLibrary.cleanupPlan()
        return try await applyStorage(plan)
    }

    func applyStorage(_ plan: StoragePlan) async throws -> StorageReport {
        guard !storageBusy else { throw ControlError("Storage cleanup is already running.") }
        storageBusy = true
        defer { storageBusy = false }
        let report = try await reviewLibrary.applyStoragePlan(plan)
        if !report.removedReviewIDs.isEmpty { reviewRequest += 1; preparedContext = nil; contextFeedback = nil }
        if let review = activeReview {
            if report.removedReviewIDs.contains(review.id) {
                activeReview = nil; reviewDocument = nil; reviewValidation = nil
                selectedProposalID = nil; selectedReviewFileID = nil; selectedReviewBlockID = nil
                reviewFocusLine = nil; reviewError = nil; reviewMode = false
            } else if report.imageReviewIDs.contains(review.id) {
                activeReview = try await reviewLibrary.load(review.id)
                reviewValidation = nil
                await validateReview()
            }
        }
        await reloadReviews()
        await refreshStorage()
        storageFeedback = "Removed \(report.removedReviewIDs.count) reviews and \(report.removedImages) images (\(ByteCountFormatter.string(fromByteCount: report.removedBytes, countStyle: .file)))."
        storageError = report.errors.isEmpty ? nil : report.errors.joined(separator: "\n")
        return report
    }
}
