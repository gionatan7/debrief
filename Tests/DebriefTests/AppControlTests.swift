import Foundation
import Testing
import DebriefControl
@testable import Debrief

@MainActor struct AppControlTests {
    @Test func plainDiffsRemainIndependentOfReviewMetadata() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "const value = 1;\n")
        try await fixture.commit()
        try fixture.write("file.ts", "const value = 2;\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let control = AppControl(store: store, startServer: false)
        let opened = await control.respond(ControlRequest("projects.open", ["directory": fixture.workspace.path]))
        #expect(opened.ok)
        let selected = await control.respond(ControlRequest("changes.select", ["repository": fixture.workspace.path, "path": "file.ts", "comparison": "unstaged"]))
        #expect(selected.ok)
        #expect(!store.reviewMode && store.activeReview == nil && store.reviewValidation == nil)
        #expect(store.reviewSummaries.isEmpty)
        #expect(store.document?.original == "const value = 1;\n")
        #expect(store.document?.modified == "const value = 2;\n")
        let content = await control.respond(ControlRequest("changes.content", ["side": "after"]))
        #expect(content.result?["text"] == .string("const value = 2;\n"))
        let reviews = try await store.reviewLibrary.list()
        #expect(reviews.isEmpty)
    }

    @Test func reopeningReviewRechecksSourceAndKeepsCapturedDiff() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n")
        try await fixture.commit()
        try fixture.write("file.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        let record = try await store.reviewLibrary.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Reopen fixture", paths: nil, mutationID: UUID().uuidString)
        // Merely capturing metadata does not change the normal diff browser.
        #expect(!store.reviewMode)
        try await store.showReview(record.id)
        #expect(store.reviewValidation?.sourceState == "matches")
        store.reviewMode = false
        try fixture.write("file.ts", "later\n")
        try await store.showReview(record.id)
        #expect(store.reviewValidation?.sourceState == "stale")
        #expect(store.reviewDocument?.modified == "after\n")
    }
    @Test func standaloneStartupRestoresManuallyOpenedProject() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n")
        try await fixture.commit()
        try fixture.write("file.ts", "after\n")
        let data = fixture.root.appendingPathComponent("Data")
        let original = WorkspaceStore(dataDirectory: data)
        try await original.openPath(fixture.workspace.path)
        let reopened = WorkspaceStore(dataDirectory: data)
        await reopened.startup()
        #expect(reopened.ready && reopened.repository?.directory == fixture.workspace.path)
        #expect(reopened.document?.modified == "after\n")
        #expect(!reopened.reviewMode)
    }

    @Test func cancelledReviewRefreshKeepsLastValidation() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n")
        try await fixture.commit()
        try fixture.write("file.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        let record = try await store.reviewLibrary.capture(repository: fixture.repository(), comparison: .combined, baseline: nil,
                                                           title: "Refresh fixture", paths: nil, mutationID: UUID().uuidString)
        try await store.showReview(record.id)
        let previous = try #require(store.reviewValidation)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await store.validateReview()
        }
        await task.value
        #expect(store.reviewValidation?.sourceState == previous.sourceState)
        #expect(store.reviewValidation?.issues == previous.issues)
        #expect(store.reviewError == nil)
        #expect(store.reviewDocument?.modified == "after\n")
    }

    @Test func commentNavigationTracksSelectionAndCrossesFiles() async throws {
        let fixture = try await Fixture()
        let original = (1...40).map { "line \($0)\n" }.joined()
        try fixture.write("a.ts", original)
        try fixture.write("b.ts", "before\n")
        try await fixture.commit()
        try fixture.write("a.ts", original.replacingOccurrences(of: "line 2\n", with: "first\n").replacingOccurrences(of: "line 35\n", with: "second\n"))
        try fixture.write("b.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        let record = try await store.reviewLibrary.capture(repository: fixture.repository(), comparison: .combined, baseline: nil,
                                                           title: "Navigation fixture", paths: nil, mutationID: UUID().uuidString)
        try await store.showReview(record.id)
        let comments = store.reviewComments
        #expect(comments.count == 3)
        #expect(store.currentReviewBlock?.id == comments[0].block.id)
        let control = AppControl(store: store, startServer: false)
        let next = await control.respond(ControlRequest("reviews.next-comment"))
        #expect(next.ok && store.currentReviewBlock?.id == comments[1].block.id)
        #expect(store.reviewFocusLine == 35)
        try await store.navigateReviewComment(1)
        #expect(store.currentReviewBlock?.id == comments[2].block.id)
        #expect(store.reviewDocument?.path == "b.ts" && store.reviewDocument?.modified == "after\n")
        try await store.navigateReviewComment(-1)
        #expect(store.currentReviewBlock?.id == comments[1].block.id && store.reviewDocument?.path == "a.ts")
        let focusRequest = store.reviewFocusRequest
        store.selectReviewBlock(comments[0].block.id, reveal: false)
        #expect(store.currentReviewBlock?.id == comments[0].block.id && store.reviewFocusRequest == focusRequest)
        let tab = await control.respond(ControlRequest("view.set", ["review-tab": "screenshots", "comments": "false"]))
        #expect(tab.ok && store.reviewTab == "screenshots" && !store.reviewCommentsExpanded)
        let invalid = await control.respond(ControlRequest("view.set", ["review-tab": "invalid"]))
        #expect(!invalid.ok && store.reviewTab == "screenshots")
    }

}
