import SwiftUI
import XCTest
@testable import Debrief

@MainActor final class ReviewGroupRendererTests: XCTestCase {
    func testProposalsHaveDistinctFilesAndSelectionInBothBrowserModes() async throws {
        let fixture = try await Fixture()
        let original = (1...40).map { "line \($0)\n" }.joined()
        try fixture.write("src/shared.ts", original); try fixture.write("pending.ts", "before\n"); try await fixture.commit()
        try fixture.write("src/shared.ts", original.replacingOccurrences(of: "line 2\n", with: "first change\n").replacingOccurrences(of: "line 38\n", with: "second change\n"))
        try fixture.write("pending.ts", "after\n")
        let repository = try await fixture.repository()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        var review = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Two proposed commits", paths: nil, mutationID: UUID().uuidString)
        let file = try XCTUnwrap(review.files.first { $0.path == "src/shared.ts" })
        XCTAssertEqual(file.blocks.count, 2)
        let first = ProposedCommit(id: "first", message: "fix: handle the first case\n\nExplain the full first commit body.", purpose: "First logical fix.", blockIDs: [file.blocks[0].id], dependsOn: [])
        let second = ProposedCommit(id: "second", message: "fix: handle the second case\n\nExplain the full second commit body.", purpose: "Second logical fix.", blockIDs: [file.blocks[1].id], dependsOn: [])
        review = try await store.reviewLibrary.submit(ReviewSubmission(version: 1, reviewID: review.id, expectedRevision: review.revision, mutationID: UUID().uuidString, proposals: [first, second], explanations: []))
        await store.reloadReviews(); try await store.showReview(review.id, proposalID: first.id, fileID: file.id, validate: false)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 460, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ChangedFilesView(store: store))
        window.contentView = host
        defer { window.close() }
        func table(_ view: NSView) -> NSTableView? { (view as? NSTableView) ?? view.subviews.lazy.compactMap(table).first }
        func waitForRows(_ count: Int) async throws {
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(25)); host.layoutSubtreeIfNeeded()
                if table(host)?.numberOfRows == count { break }
            }
            XCTAssertEqual(table(host)?.numberOfRows, count)
        }
        func select(_ row: Int, proposalID: String) async throws {
            try await store.showReview(review.id, proposalID: proposalID, fileID: file.id, validate: false)
            for _ in 0..<40 {
                host.layoutSubtreeIfNeeded()
                if table(host)?.selectedRow == row { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(table(host)?.selectedRow, row)
            XCTAssertEqual(store.selectedProposalID, proposalID)
            XCTAssertEqual(store.selectedReviewFileID, file.id)
            XCTAssertEqual(store.reviewBlocks.map(\.id), proposalID == first.id ? first.blockIDs : second.blockIDs)
        }
        XCTAssertNotEqual(FileBrowserSelection.review(reviewID: review.id, fileID: file.id, proposalID: first.id),
            FileBrowserSelection.review(reviewID: review.id, fileID: file.id, proposalID: second.id))
        // Review, two proposal headers with their own copy of the shared file, and pending work.
        try await waitForRows(7)
        try await select(2, proposalID: first.id)
        try await select(4, proposalID: second.id)
        XCTAssertTrue(store.reviewDocument?.original.contains("first change") == true)
        XCTAssertTrue(store.reviewDocument?.modified.contains("second change") == true)
        try await select(2, proposalID: first.id)
        XCTAssertFalse(store.reviewDocument?.modified.contains("second change") == true)
        store.fileTree = true
        try await waitForRows(9)
        try await select(6, proposalID: second.id)
        try await select(3, proposalID: first.id)
        store.filter = "pending.ts"
        try await waitForRows(5)
        XCTAssertEqual(store.reviewGroups.count, 1)
    }

    func testMultipleReviewGroupsKeepRepeatedPathsDistinctInListAndTree() async throws {
        let fixture = try await Fixture()
        try fixture.write("src/shared.ts", "before\n"); try await fixture.commit()
        try fixture.write("src/shared.ts", "after\n")
        let repository = try await fixture.repository()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        let first = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "First review", paths: nil, mutationID: UUID().uuidString, threadID: "chat-a")
        let second = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Second review", paths: nil, mutationID: UUID().uuidString, threadID: "chat-b")
        await store.setReviewMode(true)
        XCTAssertEqual(store.activeReview?.id, second.id)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ChangedFilesView(store: store))
        window.contentView = host
        defer { window.close() }
        func table(_ view: NSView) -> NSTableView? { (view as? NSTableView) ?? view.subviews.lazy.compactMap(table).first }
        func waitForRows(_ count: Int) async throws {
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(25)); host.layoutSubtreeIfNeeded()
                if table(host)?.numberOfRows == count { break }
            }
            XCTAssertEqual(table(host)?.numberOfRows, count)
        }
        try await waitForRows(4)
        XCTAssertNotEqual(FileBrowserSelection.review(reviewID: first.id, fileID: first.files[0].id),
            FileBrowserSelection.review(reviewID: second.id, fileID: second.files[0].id))
        store.fileTree = true
        try await waitForRows(5)
        try await store.showReview(first.id)
        try await waitForRows(6)
        XCTAssertEqual(store.activeReview?.id, first.id)
        store.fileTree = false
        try await waitForRows(4)
        store.selectedRepositoryID = "/empty"
        await store.reloadReviews()
        try await waitForRows(0)
    }
}
