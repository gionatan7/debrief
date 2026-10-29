import Foundation
import Testing
import DebriefControl
@testable import Debrief

@MainActor struct ProjectAndReviewScopeTests {
    @Test func directoryLabelsDistinguishWorktreesAndDeeperCollisions() {
        let labels = DirectoryNames.labels(for: ["/work/main/project", "/work/feature/project", "/work/other/feature/project", "/work/docs"])
        #expect(labels["/work/main/project"] == "main/project")
        #expect(labels["/work/feature/project"] == "work/feature/project")
        #expect(labels["/work/other/feature/project"] == "other/feature/project")
        #expect(labels["/work/docs"] == "docs")
    }

    @Test func switchingModesMatchesTheFileAndItsProposedCommit() async throws {
        let fixture = try await Fixture()
        for path in ["src/one.ts", "src/two.ts", "src/outside.ts"] { try fixture.write(path, "before\n") }
        try await fixture.commit()
        for path in ["src/one.ts", "src/two.ts", "src/outside.ts"] { try fixture.write(path, "after\n") }
        let repository = try await fixture.repository()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        await store.loadFiles()
        var record = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Mode fixture", paths: nil, mutationID: UUID().uuidString)
        let one = try #require(record.files.first { $0.path == "src/one.ts" })
        let two = try #require(record.files.first { $0.path == "src/two.ts" })
        record = try await store.reviewLibrary.submit(ReviewSubmission(version: 1, reviewID: record.id, expectedRevision: record.revision, mutationID: UUID().uuidString,
            proposals: [
                ProposedCommit(id: "one", message: "fix: update first file", purpose: "Review the first change.", blockIDs: one.blocks.map(\.id), dependsOn: []),
                ProposedCommit(id: "two", message: "fix: update second file", purpose: "Review the second change.", blockIDs: two.blocks.map(\.id), dependsOn: [])
            ], explanations: []))
        store.fileTree = true
        await store.selectChange(FileChange.ID(path: two.path, comparison: .unstaged))
        await store.setReviewMode(true)
        #expect(store.selectedProposalID == "two" && store.selectedReviewFileID == two.id)
        #expect(store.reviewDocument?.path == two.path && store.fileTree)
        await store.setReviewMode(false)
        #expect(store.selectedFile?.path == two.path && store.document?.path == two.path && store.fileTree)
        await store.selectChange(FileChange.ID(path: one.path, comparison: .unstaged))
        await store.setReviewMode(true)
        #expect(store.selectedProposalID == "one" && store.selectedReviewFileID == one.id)
        try await store.showReview(record.id)
        #expect(store.selectedReviewFileID == one.id, "All captured changes should retain an eligible selection")
        store.selectedReviewFileID = two.id; try await store.loadReviewDocument()
        await store.setReviewMode(false)
        #expect(store.selectedFile?.path == two.path, "Returning to Changes should follow the file selected in Reviews")
        await store.selectChange(FileChange.ID(path: "src/outside.ts", comparison: .unstaged))
        await store.setReviewMode(true)
        #expect(store.selectedProposalID == nil && store.selectedReviewFile?.path == "src/outside.ts")
        try await store.showReview(record.id, proposalID: "two")
        await store.setReviewMode(false)
        try fixture.write("uncaptured.ts", "new\n")
        store.repositories = [try await fixture.repository()]; await store.loadFiles()
        await store.selectChange(FileChange.ID(path: "uncaptured.ts", comparison: .unstaged))
        await store.setReviewMode(true)
        #expect(store.selectedProposalID == "two" && store.selectedReviewFileID == two.id, "An uncaptured file should keep the previous review selection")
    }

    @Test func aFileInMultipleProposalsRetainsTheSelectedProposal() async throws {
        let fixture = try await Fixture()
        let original = (0..<40).map { "line \($0)\n" }.joined()
        try fixture.write("shared.ts", original); try await fixture.commit()
        try fixture.write("shared.ts", original.replacingOccurrences(of: "line 2\n", with: "changed 2\n").replacingOccurrences(of: "line 30\n", with: "changed 30\n"))
        let repository = try await fixture.repository()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        await store.loadFiles()
        var record = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Shared fixture", paths: nil, mutationID: UUID().uuidString)
        let file = try #require(record.files.first)
        #expect(file.blocks.count == 2)
        record = try await store.reviewLibrary.submit(ReviewSubmission(version: 1, reviewID: record.id, expectedRevision: record.revision, mutationID: UUID().uuidString,
            proposals: file.blocks.enumerated().map { index, block in ProposedCommit(id: "part\(index)", message: "fix: update part \(index)", purpose: "Review a separate block.", blockIDs: [block.id], dependsOn: []) }, explanations: []))
        try await store.showReview(record.id, proposalID: "part1")
        await store.setReviewMode(false); await store.setReviewMode(true)
        #expect(store.selectedProposalID == "part1" && store.selectedReviewFileID == file.id)
    }

    @Test func editingAndRemovingRepositoriesPreserveIdentityOrganizationAndSourceData() async throws {
        let first = try await Fixture(), second = try await Fixture(), replacement = try await Fixture()
        for fixture in [first, second, replacement] {
            try fixture.write("file.ts", "before\n"); try await fixture.commit(); try fixture.write("file.ts", "after\n")
        }
        let data = first.root.appendingPathComponent("Data")
        let store = WorkspaceStore(dataDirectory: data)
        let alpha = WorkspaceProject(id: "alpha", name: "Alpha", directory: first.workspace.path)
        let beta = WorkspaceProject(id: "beta", name: "Beta", directory: second.workspace.path)
        try store.importProjects([alpha, beta])
        store.saveProjectGroup(name: "Work")
        let group = try #require(store.projectOrganization.groups.first)
        store.assignProject(alpha.directory, groupID: group.id)
        await store.loadProjects()
        await store.selectProject(alpha.id)
        let review = try await store.reviewLibrary.capture(repository: first.repository(), comparison: .combined, baseline: nil, title: "Retained", paths: nil, mutationID: UUID().uuidString)
        store.showProjects()
        let control = AppControl(store: store, startServer: false)
        let edit = await control.respond(ControlRequest("repositories.update", ["repository": store.repositoryCatalog.first { $0.registrationID == alpha.id }!.id, "directory": replacement.workspace.path]))
        #expect(edit.ok && store.project?.id == alpha.id && store.project?.name == "workspace")
        #expect(store.repository?.directory == replacement.workspace.path && store.browsingProjects)
        #expect(store.projectOrganization.assignments[replacement.workspace.path] == group.id)
        #expect(store.projectOrganization.assignments[first.workspace.path] == nil)
        #expect(store.projectOrganization.order == [replacement.workspace.path, second.workspace.path])
        let duplicate = await control.respond(ControlRequest("repositories.update", ["repository": store.repositoryCatalog.first { $0.registrationID == alpha.id }!.id, "directory": second.workspace.path]))
        let blank = await control.respond(ControlRequest("repositories.update", ["repository": store.repositoryCatalog.first { $0.registrationID == alpha.id }!.id]))
        #expect(!duplicate.ok && !blank.ok && store.project?.directory == replacement.workspace.path)
        let reopened = WorkspaceStore(dataDirectory: data)
        await reopened.loadProjects()
        #expect(reopened.projects.first?.name == "workspace" && reopened.projectOrganization == store.projectOrganization)
        let removed = await control.respond(ControlRequest("repositories.remove", ["repository": store.repositoryCatalog.first { $0.registrationID == alpha.id }!.id]))
        #expect(removed.ok && store.projects.map(\.id) == [beta.id])
        #expect(store.selectedProjectID == nil && store.repository == nil && store.document == nil && store.browsingProjects)
        #expect(store.projectOrganization.assignments.isEmpty && store.projectOrganization.order == [second.workspace.path])
        #expect(try String(contentsOf: first.workspace.appendingPathComponent("file.ts"), encoding: .utf8) == "after\n")
        #expect(try String(contentsOf: replacement.workspace.appendingPathComponent("file.ts"), encoding: .utf8) == "after\n")
        #expect(FileManager.default.fileExists(atPath: data.appendingPathComponent("Reviews/\(review.id)/review.json").path))
        #expect(try await store.reviewLibrary.load(review.id).id == review.id)
        let final = WorkspaceStore(dataDirectory: data)
        await final.loadProjects()
        #expect(final.projects.map(\.id) == [beta.id])
    }

    @Test func recentSortingUsesLaterReviewOrCommitAcrossLinkedRepositories() async throws {
        let reviewed = try await Fixture(), committed = try await Fixture(), container = try await Fixture(), linked = try await Fixture(), empty = try await Fixture()
        for (fixture, date) in [(reviewed, "2020-01-01T00:00:00Z"), (committed, "2030-01-01T00:00:00Z"), (container, "2010-01-01T00:00:00Z"), (linked, "2040-01-01T00:00:00Z")] {
            try fixture.write("file.ts", "before\n")
            try await commit(fixture, at: date)
        }
        try FileManager.default.createSymbolicLink(at: container.workspace.appendingPathComponent("linked"), withDestinationURL: linked.workspace)
        try reviewed.write("file.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: reviewed.root.appendingPathComponent("Data"))
        try store.importProjects([
            WorkspaceProject(id: "review", name: "Reviewed", directory: reviewed.workspace.path),
            WorkspaceProject(id: "commit", name: "Committed", directory: committed.workspace.path),
            WorkspaceProject(id: "linked", name: "Linked", directory: container.workspace.path),
            WorkspaceProject(id: "empty", name: "Empty", directory: empty.workspace.path)
        ])
        let review = try await store.reviewLibrary.capture(repository: reviewed.repository(), comparison: .combined, baseline: nil, title: "Recent review", paths: nil, mutationID: UUID().uuidString)
        store.setProjectSorting("recent")
        await store.refreshProjectActivity(force: true)
        #expect(store.organizedProjects(all: true).map(\.id) == ["linked", "commit", "review", "empty"])
        #expect(store.projectActivityDates[reviewed.workspace.path] == ISO8601DateFormatter().date(from: review.createdAt))
        #expect(store.projectActivityDates[container.workspace.path] == ISO8601DateFormatter().date(from: "2040-01-01T00:00:00Z"))
        #expect(store.projectActivityDates[empty.workspace.path] == nil)
        await store.selectProject("empty")
        #expect(store.organizedProjects(all: true).map(\.id) == ["linked", "commit", "review", "empty"])
        try committed.write("file.ts", "newer\n")
        try await commit(committed, at: "2060-01-01T00:00:00Z")
        await store.refreshProjectActivity(force: true)
        #expect(store.organizedProjects(all: true).first?.id == "commit")
    }

    private func commit(_ fixture: Fixture, at date: String) async throws {
        try await fixture.git(["add", "--all"])
        let output = try await CommandRunner.run("/usr/bin/env", ["GIT_AUTHOR_DATE=\(date)", "GIT_COMMITTER_DATE=\(date)", "/usr/bin/git", "-C", fixture.workspace.path,
                                                                "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-m", "Activity fixture"])
        #expect(output.status == 0)
    }

    @Test func newestReviewOpensAutomaticallyAndHistoryRemainsAnExplicitView() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n"); try await fixture.commit()
        try fixture.write("file.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        let repo = try await fixture.repository()
        let older = try await store.reviewLibrary.capture(repository: repo, comparison: .combined, baseline: nil, title: "Older", paths: nil, mutationID: UUID().uuidString)
        let current = try await store.reviewLibrary.capture(repository: repo, comparison: .combined, baseline: nil, title: "Current", paths: nil, mutationID: UUID().uuidString)
        await store.reloadReviews()
        #expect(store.activeReview == nil && !store.reviewMode)
        let control = AppControl(store: store, startServer: false)
        let opened = await control.respond(ControlRequest("view.set", ["browse": "reviews"]))
        #expect(opened.ok && opened.result?["currentReviewID"] == .string(current.id))
        #expect(store.activeReview?.id == current.id && store.reviewDocument?.modified == "after\n")
        try await store.showReview(older.id)
        #expect(store.viewingHistoricalReview && store.currentRepositoryReview?.id == current.id)
        await store.reloadReviews()
        #expect(store.activeReview?.id == older.id)
        await store.setReviewMode(false); await store.setReviewMode(true)
        #expect(store.activeReview?.id == current.id && !store.viewingHistoricalReview)
        let newer = try await store.reviewLibrary.capture(repository: repo, comparison: .combined, baseline: nil, title: "New current", paths: nil, mutationID: UUID().uuidString)
        await store.reloadReviews()
        #expect(store.activeReview?.id == newer.id && !store.viewingHistoricalReview)
        #expect(store.repositoryReviews.count == 3)
    }

    @Test func switchingRepositoriesOpensTheirCurrentReviewOrAnEmptyState() async throws {
        let first = try await Fixture(), second = try await Fixture(), empty = try await Fixture()
        for fixture in [first, second, empty] {
            try fixture.write("file.ts", "before\n"); try await fixture.commit(); try fixture.write("file.ts", "after\n")
        }
        let firstRepo = try await first.repository(), secondRepo = try await second.repository(), emptyRepo = try await empty.repository()
        let store = WorkspaceStore(dataDirectory: first.root.appendingPathComponent("Data"))
        store.repositories = [firstRepo, secondRepo, emptyRepo]
        await store.selectRepository(firstRepo.id)
        let firstReview = try await store.reviewLibrary.capture(repository: firstRepo, comparison: .combined, baseline: nil, title: "First", paths: nil, mutationID: UUID().uuidString)
        let secondReview = try await store.reviewLibrary.capture(repository: secondRepo, comparison: .combined, baseline: nil, title: "Second", paths: nil, mutationID: UUID().uuidString)
        await store.setReviewMode(true)
        #expect(store.activeReview?.id == firstReview.id)
        await store.selectRepository(secondRepo.id)
        #expect(store.reviewMode && store.activeReview?.id == secondReview.id)
        await store.selectRepository(emptyRepo.id)
        #expect(store.reviewMode && store.activeReview == nil && store.reviewDocument == nil && !store.isLoadingReview)
        try await store.showReview(firstReview.id)
        #expect(store.selectedRepositoryID == firstRepo.id && store.activeReview?.id == firstReview.id)
        await store.selectRepository(emptyRepo.id)
        await store.selectRepository(secondRepo.id)
        #expect(store.activeReview?.id == secondReview.id && store.reviewDocument?.modified == "after\n")
    }

    @Test func leavingReviewsWhileLoadingDoesNotReopenThem() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n"); try await fixture.commit(); try fixture.write("file.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        _ = try await store.reviewLibrary.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Current", paths: nil, mutationID: UUID().uuidString)
        var completed = false
        let opening = Task { await store.setReviewMode(true); completed = true }
        while !store.isLoadingReview && !completed { await Task.yield() }
        await store.setReviewMode(false)
        await opening.value
        #expect(!store.reviewMode && !store.isLoadingReview)
    }

    @Test func repositorySwitchPublishesFilenamePreviewAndCountsTogether() async throws {
        let first = try await Fixture(), second = try await Fixture()
        try first.write("first.ts", "before\n")
        try second.write("second.ts", "before\n")
        for fixture in [first, second] { try await fixture.commit() }
        try first.write("first.ts", "first change\n")
        try second.write("second.ts", "second change\n")
        let firstRepo = try await first.repository(), secondRepo = try await second.repository()
        let store = WorkspaceStore(dataDirectory: first.root.appendingPathComponent("Data"))
        store.repositories = [firstRepo, secondRepo]
        await store.selectRepository(firstRepo.id)
        #expect(store.document?.modified == "first change\n")
        var completed = false
        let switching = Task { await store.selectRepository(secondRepo.id); completed = true }
        while !completed {
            // Each suspension point must expose one coherent repository, never an empty interlude.
            if store.selectedRepositoryID == firstRepo.id {
                #expect(store.selectedFile?.path == "first.ts" && store.document?.path == "first.ts")
                #expect(store.document?.modified == "first change\n")
            } else {
                #expect(store.selectedRepositoryID == secondRepo.id)
                #expect(store.selectedFile?.path == "second.ts" && store.document?.path == "second.ts")
                #expect(store.document?.modified == "second change\n")
                #expect(store.selectedFileStatistics == LineChangeStats(additions: 1, deletions: 1))
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        await switching.value
        #expect(store.selectedRepositoryID == secondRepo.id && store.document?.path == "second.ts")
        #expect(store.pendingRepositoryID == nil && !store.isLoadingFiles && !store.isLoadingDiff)
        try await second.git(["checkout", "--", "second.ts"])
        store.repositories = [firstRepo, try await second.repository()]
        await store.selectRepository(firstRepo.id)
        await store.selectRepository(secondRepo.id)
        #expect(store.files.isEmpty && store.selectedFile == nil && store.document == nil)
        #expect(store.lineStatistics.isEmpty && !store.isLoadingFiles && !store.isLoadingDiff)
    }

    @Test func rapidRepositorySwitchesKeepLastSelectionAndCanReturnToCurrentRepository() async throws {
        let first = try await Fixture(), second = try await Fixture(), third = try await Fixture()
        for fixture in [first, second, third] {
            try fixture.write("file.ts", "before\n"); try await fixture.commit()
            try fixture.write("file.ts", fixture.workspace.path + "\n")
        }
        let firstRepo = try await first.repository(), secondRepo = try await second.repository(), thirdRepo = try await third.repository()
        let store = WorkspaceStore(dataDirectory: first.root.appendingPathComponent("Data"))
        store.repositories = [firstRepo, secondRepo, thirdRepo]
        await store.selectRepository(firstRepo.id)
        let abandoned = Task { await store.selectRepository(secondRepo.id) }
        while store.pendingRepositoryID != secondRepo.id && store.selectedRepositoryID != secondRepo.id { await Task.yield() }
        await store.selectRepository(thirdRepo.id)
        await abandoned.value
        #expect(store.selectedRepositoryID == thirdRepo.id)
        #expect(store.document?.modified == third.workspace.path + "\n")
        let cancelled = Task { await store.selectRepository(secondRepo.id) }
        while store.pendingRepositoryID != secondRepo.id && store.selectedRepositoryID != secondRepo.id { await Task.yield() }
        await store.selectRepository(thirdRepo.id)
        await cancelled.value
        #expect(store.selectedRepositoryID == thirdRepo.id && store.document?.modified == third.workspace.path + "\n")
        #expect(store.pendingRepositoryID == nil && !store.isLoadingFiles && !store.isLoadingDiff)
    }

    @Test func reviewPickerAndCLIStayWithinSelectedRepository() async throws {
        let first = try await Fixture(), second = try await Fixture()
        for fixture in [first, second] {
            try fixture.write("file.ts", "before\n")
            try await fixture.commit()
            try fixture.write("file.ts", "after\n")
        }
        let store = WorkspaceStore(dataDirectory: first.root.appendingPathComponent("Data"))
        try await store.openPath(first.workspace.path)
        let firstReview = try await store.reviewLibrary.capture(repository: first.repository(), comparison: .combined, baseline: nil, title: "First", paths: nil, mutationID: UUID().uuidString)
        let secondReview = try await store.reviewLibrary.capture(repository: second.repository(), comparison: .combined, baseline: nil, title: "Second", paths: nil, mutationID: UUID().uuidString)
        await store.reloadReviews()
        try await store.showReview(firstReview.id)
        #expect(store.repositoryReviews.map(\.id) == [firstReview.id])
        try await store.openPath(second.workspace.path)
        #expect(store.activeReview == nil && store.reviewDocument == nil)
        #expect(store.repositoryReviews.map(\.id) == [secondReview.id])
        #expect(store.reviewSummaries.count == 2)
        let control = AppControl(store: store, startServer: false)
        let scoped = await control.respond(ControlRequest("reviews.list"))
        let all = await control.respond(ControlRequest("reviews.list", ["all": "true"]))
        #expect(scoped.result?["total"] == .number(1))
        #expect(all.result?["total"] == .number(2))
        await store.setReviewMode(true)
        #expect(store.activeReview?.id == secondReview.id)
        await store.selectProject(first.workspace.path, preserveReviewMode: true)
        #expect(store.reviewMode && store.activeReview?.id == firstReview.id)
        #expect(store.repositoryReviews.map(\.id) == [firstReview.id])
    }

    @Test func localProjectsGroupsSortingAndBrowsingPersistWithoutExternalApps() async throws {
        let first = try await Fixture(name: "alpha"), second = try await Fixture(name: "beta")
        try first.write("file.ts", "content\n"); try await first.commit()
        try second.write("file.ts", "content\n"); try await second.commit()
        let data = first.root.appendingPathComponent("Data")
        let store = WorkspaceStore(dataDirectory: data)
        let alpha = WorkspaceProject(id: "alpha", name: "Zulu", directory: first.workspace.path)
        let beta = WorkspaceProject(id: "beta", name: "Alpha", directory: second.workspace.path)
        try store.importProjects([beta, alpha])
        await store.loadProjects()
        store.saveProjectGroup(name: "Local")
        let group = try #require(store.projectOrganization.groups.first)
        store.assignProject(beta.directory, groupID: group.id)
        #expect(store.organizedProjects(groupID: group.id).map(\.id) == [beta.id])
        #expect(store.organizedProjects().map(\.id) == [alpha.id])
        store.setProjectSorting("name")
        #expect(store.organizedProjects(all: true).map(\.id) == [alpha.id, beta.id])
        store.setProjectSorting("manual")
        store.moveProjects([alpha, beta], from: IndexSet(integer: 1), to: 0)
        store.setProjectsGrouped(false)
        #expect(store.organizedProjects(all: true).map(\.id) == [beta.id, alpha.id])
        let reopened = WorkspaceStore(dataDirectory: data)
        await reopened.loadProjects()
        #expect(reopened.projects.count == 2 && reopened.projectOrganization == store.projectOrganization)
        await store.startup()
        store.showProjects()
        await store.selectProject(beta.id)
        #expect(!store.browsingProjects && store.selectedProjectID == beta.id)
        store.showProjects()
        #expect(store.browsingProjects && store.selectedProjectID == beta.id)
        await store.selectProject(alpha.id)
        #expect(!store.browsingProjects && store.selectedProjectID == alpha.id)
        store.removeProjectGroup(group.id)
        #expect(store.projectOrganization.groups.isEmpty && store.projects.count == 2)
    }
}
