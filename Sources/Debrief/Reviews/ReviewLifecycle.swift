import Foundation
import SwiftUI
import DebriefControl

enum ReviewDisposition: String, Codable, CaseIterable, Hashable, Sendable {
    case active, archived, discarded
    var title: String { rawValue.capitalized }
}

struct ReviewLifecycle: Codable, Equatable, Sendable {
    let state: ReviewDisposition
    let changedAt: String
    let commits: [String]
}

extension ReviewLibrary {
    // Group state outlives snapshots, preventing old versions from resurfacing after head removal.
    func reviewLifecycles() throws -> [String: ReviewLifecycle] {
        let url = directory.appendingPathComponent("review-states.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: ReviewLifecycle].self, from: Data(contentsOf: url))
    }

    func requireActive(_ record: ReviewRecord) throws {
        let state = try reviewLifecycles()[record.groupID]?.state ?? .active
        guard state == .active else { throw ControlError("Restore this review before changing its captured work or annotations.") }
    }

    /// Reversible group transitions keep all captured contents and never write to the repository.
    func setDisposition(_ id: String, state: ReviewDisposition, expectedRevision: Int? = nil,
                        commits: [String] = [], threadID: String? = nil) async throws -> ReviewSummary {
        let record = try load(id)
        guard threadID == nil || record.threadID == nil || threadID == record.threadID else {
            throw ControlError("This review belongs to another thread. Select its thread explicitly.")
        }
        guard state == .archived || commits.isEmpty, commits.count <= 256 else { throw ControlError("Commit receipts apply only to archiving, with at most 256 commits.") }
        var verified: [String] = []
        for candidate in commits {
            guard (4...64).contains(candidate.count), candidate.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw ControlError("Provide actual Git commit hashes.") }
            let output = try await GitService.checked(record.repository, ["rev-parse", "--verify", candidate + "^{commit}"])
            let hash = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let reachable = try await GitService.command(record.repository, ["merge-base", "--is-ancestor", hash, "HEAD"])
            guard reachable.status == 0 else { throw ControlError("An archived commit must belong to the repository's current history.") }
            if !verified.contains(hash) { verified.append(hash) }
        }
        // Verification can suspend. Recheck the head before hiding work another update just published.
        guard let head = try list().first(where: { $0.groupID == record.groupID }) else { throw ControlError("Review not found.") }
        guard threadID == nil || head.threadID == nil || threadID == head.threadID else { throw ControlError("This review belongs to another thread.") }
        if let expectedRevision {
            guard head.id == id, head.revision == expectedRevision else { throw ControlError("Review changed. Read the latest snapshot before changing its state.") }
        }
        var states = try reviewLifecycles()
        let previous = states[record.groupID]
        var receipts = previous?.commits ?? []
        for hash in verified where !receipts.contains(hash) { receipts.append(hash) }
        if (previous?.state ?? .active) != state || receipts != (previous?.commits ?? []) {
            states[record.groupID] = ReviewLifecycle(state: state, changedAt: ISO8601DateFormatter().string(from: Date()), commits: receipts)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try write(encoder.encode(states), to: directory.appendingPathComponent("review-states.json"))
        }
        return try list().first { $0.id == head.id } ?? head
    }

    func pruneReviewLifecycles() throws {
        let states = try reviewLifecycles()
        guard !states.isEmpty else { return }
        let retained = Set(try list().map(\.groupID))
        let remaining = states.filter { retained.contains($0.key) }
        if remaining.count != states.count {
            try write(JSONEncoder().encode(remaining), to: directory.appendingPathComponent("review-states.json"))
        }
    }
}

extension WorkspaceStore {
    func changeReviewDisposition(_ id: String, to state: ReviewDisposition, expectedRevision: Int? = nil,
                                 commits: [String] = [], threadID: String? = nil) async throws -> ReviewSummary {
        let summary = try await reviewLibrary.setDisposition(id, state: state, expectedRevision: expectedRevision, commits: commits, threadID: threadID)
        invalidateProjectActivity()
        if activeReview?.groupID == summary.groupID {
            if state == .active { historicalReviewID = nil }
            else { clearReviewSelection(); preparedContext = nil }
        }
        await reloadReviews()
        return summary
    }
}

struct ReviewLifecycleActions: View {
    @Bindable var store: WorkspaceStore
    let reviewID: String

    var body: some View {
        if let summary = store.reviewSummaries.first(where: { $0.id == reviewID }) {
            if summary.disposition == .active {
                Button("Archive review") { change(summary, to: .archived) }
                    .help("Hide this completed review while keeping its data in Settings.")
            } else {
                Button("Restore review") { change(summary, to: .active) }
                    .help("Return this review and its history to active reviews.")
            }
            if summary.disposition != .discarded {
                Button("Discard review", role: .destructive) { change(summary, to: .discarded) }
                    .help("Move this review and its history to Discarded. Restore it in Settings → Reviews.")
            }
        }
    }

    private func change(_ summary: ReviewSummary, to state: ReviewDisposition) {
        let head = store.reviewSummaries.first { $0.groupID == summary.groupID } ?? summary
        Task {
            do { _ = try await store.changeReviewDisposition(head.id, to: state, expectedRevision: head.revision) }
            catch is CancellationError { }
            catch { store.reviewError = error.localizedDescription }
        }
    }
}
