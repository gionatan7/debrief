import Foundation
import Testing
import DebriefControl
@testable import Debrief

@MainActor struct AppControlTests {
    @Test func missingGitIsReportedAndRepositoryOpeningRecovers() async throws {
        let fixture = try await Fixture()
        let installed = fixture.root.appendingPathComponent("git-installed")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"), gitAvailabilityCheck: {
            guard FileManager.default.fileExists(atPath: installed.path) else { throw GitUnavailableError() }
        })
        let control = AppControl(store: store, startServer: false)
        await store.startup()
        #expect(store.ready && store.gitUnavailable != nil)

        let request = ControlRequest("repositories.open", ["directory": fixture.workspace.path])
        let unavailable = await control.respond(request)
        #expect(!unavailable.ok && unavailable.code == "git_unavailable")
        #expect(unavailable.error?.contains("xcode-select --install") == true)
        let reload = await control.respond(ControlRequest("repositories.reload"))
        #expect(!reload.ok && reload.code == "git_unavailable")

        try Data().write(to: installed)
        await store.reloadRepositories()
        #expect(store.gitUnavailable == nil)
        let opened = await control.respond(request)
        #expect(opened.ok && store.selectedRepositoryID == fixture.workspace.path)
    }

    @Test func plainDiffsRemainIndependentOfReviewMetadata() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "const value = 1;\n")
        try await fixture.commit()
        try fixture.write("file.ts", "const value = 2;\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        var presentations = 0
        store.presentMainWindow = { presentations += 1 }
        let control = AppControl(store: store, startServer: false)
        let opened = await control.respond(ControlRequest("repositories.open", ["directory": fixture.workspace.path]))
        #expect(opened.ok)
        let selected = await control.respond(ControlRequest("changes.select", ["repository": fixture.workspace.path, "path": "file.ts", "comparison": "unstaged"]))
        #expect(selected.ok)
        #expect(!store.reviewMode && store.activeReview == nil && store.reviewValidation == nil)
        #expect(store.reviewSummaries.isEmpty)
        #expect(store.document?.original == "const value = 1;\n")
        #expect(store.document?.modified == "const value = 2;\n")
        let content = await control.respond(ControlRequest("changes.content", ["side": "after"]))
        #expect(content.result?["text"] == .string("const value = 2;\n"))
        #expect(presentations == 2, "Opening and selecting reveal the window; reading content leaves it alone")
        let reviews = try await store.reviewLibrary.list()
        #expect(reviews.isEmpty)
    }

    @Test func progressiveCaptureOpensBeforeAnnotationAndPreservesReaderWhileNotesArrive() async throws {
        let fixture = try await Fixture()
        let original = (1...80).map { "line \($0)\n" }.joined()
        try fixture.write("file.ts", original); try await fixture.commit()
        try fixture.write("file.ts", original.replacingOccurrences(of: "line 3\n", with: "first edit\n").replacingOccurrences(of: "line 77\n", with: "last edit\n"))
        let sourceStatus = try await fixture.git(["status", "--porcelain=v1"])
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        var presentations = 0
        store.presentMainWindow = { presentations += 1 }
        let repository = try await fixture.repository()
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        let control = AppControl(store: store, startServer: false)
        let paths = fixture.root.appendingPathComponent("paths.json")
        try JSONEncoder().encode(["file.ts"]).write(to: paths)
        let opened = await control.respond(ControlRequest("reviews.capture", ["repository": repository.id, "title": "Progressive review", "thread": "chat-a", "paths-file": paths.path, "mutation-id": UUID().uuidString, "show": "true"]))
        #expect(opened.ok && store.reviewMode && store.reviewDocument?.modified.contains("last edit") == true)
        #expect(presentations == 1)
        let record = try #require(store.activeReview)
        #expect(record.proposals.isEmpty && record.explanations.isEmpty && record.evidence.isEmpty)
        #expect(store.reviewValidation == nil && store.reviewError == nil)
        #expect(await store.reviewLibrary.replayValidationCache?.key == nil, "Opening must not wait for replay validation")
        let blocks = record.files.flatMap(\.blocks)
        #expect(blocks.count == 2)
        store.selectReviewBlock(blocks[1].id)
        let document = store.reviewDocument, focusRequest = store.reviewFocusRequest
        let summary = await control.respond(ControlRequest("reviews.blocks", ["review": record.id, "summary": "true"]))
        if case let .array(items) = summary.result?["items"] {
            #expect(items.count == 2 && items[0]["id"] == .string(blocks[0].id))
            #expect(items[0]["before"] == nil && items[0]["after"] == nil && items[0]["explanation"] == nil && items[0]["snippetTruncated"] == nil)
        } else { Issue.record("Expected compact block catalog") }
        let full = await control.respond(ControlRequest("reviews.blocks", ["review": record.id]))
        if case let .array(items) = full.result?["items"] { #expect(items[0]["after"] == .string(blocks[0].after)) }
        else { Issue.record("Expected snippets by default") }
        let input = fixture.root.appendingPathComponent("submission.json")
        let proposal = ProposedCommit(id: "known-stage-plan", message: "fix: preserve the existing stage message\n\nKeep its supplied rationale.", purpose: "Reuse the known plan.", blockIDs: blocks.map(\.id), dependsOn: [])
        try JSONEncoder().encode(ReviewSubmission(version: 1, reviewID: record.id, expectedRevision: record.revision, mutationID: UUID().uuidString,
            proposals: [proposal], explanations: [], merge: true)).write(to: input)
        let proposed = await control.respond(ControlRequest("reviews.submit", ["file": input.path]))
        #expect(proposed.ok && store.activeReview?.proposals == [proposal])
        #expect(presentations == 1, "Publishing notes keeps the reader's current window focus")
        #expect(store.reviewDocument == document && store.selectedReviewBlockID == blocks[1].id && store.reviewFocusRequest == focusRequest)
        try await store.showReview(record.id, proposalID: proposal.id, validate: false)
        store.selectReviewBlock(blocks[1].id)
        let proposalDocument = store.reviewDocument, proposalFocus = store.reviewFocusRequest
        for (index, block) in blocks.enumerated() {
            let current = try #require(store.activeReview)
            try JSONEncoder().encode(ReviewSubmission(version: 1, reviewID: record.id, expectedRevision: current.revision, mutationID: UUID().uuidString,
                proposals: [], explanations: [BlockExplanation(blockID: block.id, kind: "bug", what: "Apply edit \(index + 1).", why: "Correct the corresponding behavior.")], merge: true)).write(to: input)
            let batch = await control.respond(ControlRequest("reviews.submit", ["file": input.path]))
            #expect(batch.ok && store.activeReview?.explanations.count == index + 1)
            #expect(store.reviewDocument == proposalDocument && store.selectedReviewBlockID == blocks[1].id && store.reviewFocusRequest == proposalFocus)
            #expect(store.selectedProposalID == proposal.id && store.reviewValidation == nil)
        }
        let complete = await control.respond(ControlRequest("reviews.validate", ["review": record.id]))
        #expect(complete.ok && complete.result?["complete"] == .bool(true))
        #expect(complete.result?["proposalsMissingScreenshots"] == nil)
        #expect(store.activeReview?.evidence.isEmpty == true)
        #expect(try await fixture.git(["status", "--porcelain=v1"]) == sourceStatus)
    }

    @Test func hiddenUpdateWaitsForOwnedScopeBeforeOpening() async throws {
        let fixture = try await Fixture()
        let original = (1...50).map { "line \($0)\n" }.joined()
        try fixture.write("file.ts", original); try await fixture.commit()
        try fixture.write("file.ts", original.replacingOccurrences(of: "line 2\n", with: "owned edit\n"))
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let repository = try await fixture.repository()
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        let first = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Owned", paths: ["file.ts"], mutationID: UUID().uuidString, threadID: "chat-a")
        await store.reloadReviews(); try await store.showReview(first.id, validate: false)
        let displayed = store.reviewDocument
        try fixture.write("file.ts", displayed!.modified.replacingOccurrences(of: "line 49\n", with: "foreign edit\n"))
        let control = AppControl(store: store, startServer: false)
        let updated = await control.respond(ControlRequest("reviews.update", ["review": first.id, "expected-revision": "1", "mutation-id": UUID().uuidString, "show": "false"]))
        #expect(updated.ok && store.activeReview?.id == first.id && store.reviewDocument == displayed)
        let nextID = try #require(updated.result?["id"]?.string)
        let next = try await store.reviewLibrary.load(nextID)
        #expect(next.files[0].blocks.count == 2)
        let owned = try #require(next.files[0].blocks.first { $0.after.contains("owned edit") })
        let selection = fixture.root.appendingPathComponent("blocks.json")
        try JSONEncoder().encode([owned.id]).write(to: selection)
        let scoped = await control.respond(ControlRequest("reviews.scope", ["review": nextID, "expected-revision": "1", "mutation-id": UUID().uuidString, "blocks-file": selection.path, "show": "true"]))
        #expect(scoped.ok && store.activeReview?.id == scoped.result?["id"]?.string)
        #expect(store.reviewDocument?.modified.contains("owned edit") == true && store.reviewDocument?.modified.contains("foreign edit") == false)
        #expect(store.reviewValidation == nil && store.reviewError == nil)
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
