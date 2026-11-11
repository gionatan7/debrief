import Foundation
import Testing
import JavaScriptCore
import DebriefControl
@testable import Debrief

@Suite(.serialized) struct BuildLineCountTests {
    @Test func buildNetPreservesRawCountsAndPropagatesIncompleteEstimates() {
        let added = LineChangeStats(additions: 129, deletions: 59).withBuildEstimate(LineChangeStats(additions: 12, deletions: 4))
        let removed = LineChangeStats(additions: 2, deletions: 9).withBuildEstimate(LineChangeStats(additions: 1, deletions: 5))
        #expect(added.additions == 129 && added.deletions == 59 && added.delta == 70)
        #expect(added.buildEstimate?.label == "~8")
        #expect(removed.buildEstimate?.label == "~4")
        let total = LineChangeStats.total([added, removed])
        #expect(total == LineChangeStats(additions: 131, deletions: 68, buildEstimate: BuildLineEstimate(delta: 4)))
        #expect(BuildLineEstimate().label == "~0")
        let pending = LineChangeStats(additions: 7, deletions: 3).withBuildEstimate(nil)
        #expect(pending.additions == 7 && pending.deletions == 3 && pending.buildEstimate?.label == "~…")
        #expect(LineChangeStats.total([added, pending]).buildEstimate?.isPending == true)
        let unavailable = removed.withBuildEstimate(LineChangeStats(isUnavailable: true))
        #expect(unavailable.additions == 2 && unavailable.deletions == 9 && unavailable.buildEstimate?.label == "~ N/A")
        #expect(LineChangeStats.total([added, unavailable]).buildEstimate?.isUnavailable == true)
        let partial = LineChangeStats.total([added, unavailable])
        #expect(partial.buildEstimate?.isPartial == true && partial.buildEstimate?.label == "~8")
        #expect(partial.buildEstimate?.accessibilityLabel.contains("Excludes") == true)
        #expect(LineChangeStats.total([added, pending]).buildEstimate?.label == "~8")
        #expect(LineChangeStats.total([unavailable]).buildEstimate?.label == "~ N/A")
        let binary = LineChangeStats().withBuildEstimate(LineChangeStats(isBinary: true))
        #expect(binary.isBinary && binary.buildEstimate == nil, "Binary files must not display a zero NLOC estimate")
    }

    @Test func embeddedCompilerWorksWithoutNodeAndErasesTypesAndComments() async throws {
        let url = try #require(Bundle.module.url(forResource: "build-counts", withExtension: "js", subdirectory: "Resources"))
        let engine = try #require(JSContext())
        engine.evaluateScript(try String(contentsOf: url, encoding: .utf8))
        #expect(engine.exception == nil, "\(engine.exception?.toString() ?? "")")
        let counter = BuildLineCounter()
        let typeOnly = await counter.count(DiffDocument(path: "app.ts", original: "export const value: number = 1;", modified: "export interface Item { value: number }\nexport const value: unknown = 1; // comment"))
        #expect(typeOnly == LineChangeStats(isApproximate: true))
        let runtime = await counter.count(DiffDocument(path: "app.ts", original: "export const value: number = 1;", modified: "export const value: unknown = 2;"))
        #expect(runtime == LineChangeStats(isApproximate: true))
        let rename = await counter.count(DiffDocument(path: "app.js", original: "const value: number = 1;", modified: "const value = 1;"), oldPath: "app.ts")
        #expect(rename == LineChangeStats(isApproximate: true))
        let invalid = await counter.count(DiffDocument(path: "app.ts", modified: "const value: = ;"))
        #expect(invalid.isUnavailable && invalid.isApproximate)
        await counter.release()
    }

    @Test func batchedBlobsPreserveBinaryBodiesAndNewlinesInPaths() async throws {
        let fixture = try await Fixture()
        let path = "first\nfile.txt"
        try fixture.write(path, "hello\n")
        let binary = Data([0, 10, 0, 255])
        try binary.write(to: fixture.workspace.appendingPathComponent("binary.dat"))
        try await fixture.commit()
        let repository = try await fixture.repository()
        let head = try #require(repository.head)
        let info = try await GitService.buildBlobInfo([head + ":" + path, head + ":absent", head + ":binary.dat"], in: repository)
        #expect(info[1] == .missing)
        let objects = info.compactMap { record -> (id: String, size: Int)? in
            if case let .blob(id, size) = record { return (id, size) }
            return nil
        }
        #expect(try await GitService.buildBlobs(objects, in: repository) == [Data("hello\n".utf8), binary])
    }

    @Test func liveCountsOnlyAddACacheEntryForTheEditedSideAndSkipImages() async throws {
        let fixture = try await Fixture()
        try fixture.write("a.swift", "let a = 1\n")
        try fixture.write("b.swift", "let b = 1\n")
        try await fixture.commit()
        try fixture.write("a.swift", "let a = 1\nlet c = 2\n")
        try fixture.write("b.swift", "let b = 2\n")
        try fixture.write("image.png", "Not a real image. Build must not inspect it.")
        let counter = BuildLineCounter()
        let repository = try await fixture.repository()
        let sections = ChangeSection.sections(for: repository.changes, comparison: .unstaged)
        let first = try await counter.liveCounts(in: repository, sections: sections, baseline: nil, includeUncommitted: false)
        #expect(first[.unstaged]?["a.swift"]?.delta == 1)
        #expect(first[.unstaged]?["b.swift"]?.delta == 0)
        #expect(first[.unstaged]?["image.png"]?.isBinary == true)
        #expect(await counter.cachedSourceCount == 4)
        #expect(try await counter.liveCounts(in: repository, sections: sections, baseline: nil, includeUncommitted: false) == first)
        #expect(await counter.cachedSourceCount == 4)
        try fixture.write("a.swift", "let a = 1\nlet c = 2\nlet d = 3\n")
        let second = try await counter.liveCounts(in: repository, sections: sections, baseline: nil, includeUncommitted: false)
        #expect(second[.unstaged]?["a.swift"]?.delta == 2)
        #expect(second[.unstaged]?["b.swift"] == first[.unstaged]?["b.swift"])
        #expect(await counter.cachedSourceCount == 5)
        #expect(await counter.cacheBytes < BuildLineCounter.maximumCacheBytes)
        await counter.release()
        #expect(await counter.cachedSourceCount == 0)
    }

    @Test @MainActor func branchCountsPublishTheSelectedFileBeforeTheFullComparison() async throws {
        let fixture = try await Fixture()
        try fixture.write("base.txt", "base\n")
        try await fixture.commit()
        let base = try #require(try await fixture.repository().head)
        for index in 0..<12 { try fixture.write("file-\(index).txt", "added\n") }
        try fixture.write("theme.scss", "// comment\n$surface: #fff;\n")
        try fixture.write("invalid.ts", "const value: = ;")
        try await fixture.commit()
        let repository = try await fixture.repository()
        let files = try await GitService.files(in: repository, comparison: .branch, baseline: base, includeUncommitted: false)
        let sections = ChangeSection.sections(for: files, comparison: .branch)
        let selected = FileChange.ID(path: "theme.scss", comparison: .branch)
        var progress = [Int]()
        let counts = try await BuildLineCounter().liveCounts(in: repository, sections: sections, baseline: base,
                                                            includeUncommitted: false, prioritizing: selected) { batch, completed in
            progress.append(completed)
            #expect(batch[.branch]?["theme.scss"]?.delta == 1)
            #expect(batch[.branch]?.count == completed)
        }
        #expect(progress.count == 1 && progress[0] < files.count)
        #expect(counts[.branch]?.count == files.count)
        #expect(counts[.branch]?["invalid.ts"]?.isUnavailable == true)
        #expect(counts[.branch]?["file-9.txt"]?.delta == 1)
    }

    @Test @MainActor func committedComparisonKeepsItsRequestAcrossWorkingTreeRefreshes() async throws {
        let fixture = try await Fixture()
        try fixture.write("app.swift", "let a = 1\n")
        try await fixture.commit()
        try fixture.write("app.swift", "let a = 1\nlet b = 2\n")
        try await fixture.commit()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        await store.selectComparison(.baseline, baseline: "HEAD~1", includeUncommitted: false)
        store.buildMode = true
        #expect(store.buildCountProgress?.total == 1)
        await store.buildCountsTask?.value
        #expect(store.buildCountProgress == nil)
        let key = try #require(store.buildCountsRequestKey)
        #expect(key.hasPrefix("committed|"))
        #expect(store.buildLineStatistics[.baseline]?["app.swift"]?.delta == 1)
        try fixture.write("app.swift", "let a = 0\n")
        await store.refresh()
        await store.buildCountsTask?.value
        #expect(store.buildCountsRequestKey == key)
        #expect(store.buildLineStatistics[.baseline]?["app.swift"]?.delta == 1)
        let originalCounter = store.buildCounter
        store.buildMode = false
        #expect(store.buildCounter !== originalCounter)
        #expect(store.buildLineStatistics.isEmpty)
    }

    @Test @MainActor func stagedAndWorkingEstimatesExcludeTestsWithoutChangingThePreferenceOrIndex() async throws {
        let fixture = try await Fixture()
        try fixture.write("app.ts", "export const value: number = 1;\n")
        try fixture.write("tests/app.test.ts", "const value = 1;\n"); try await fixture.commit()
        try fixture.write("app.ts", "// explanation\nexport const value: unknown = 1;\n")
        try fixture.write("tests/app.test.ts", "const value = 2;\nconst another = 3;\n")
        try await fixture.git(["add", "--", "app.ts", "tests/app.test.ts"])
        try fixture.write("app.ts", "// explanation changed\nexport const value: unknown = 2;\n")
        let index = try await fixture.git(["diff", "--cached"]), status = try await fixture.git(["status", "--porcelain=v1"])
        let data = fixture.root.appendingPathComponent("Data")
        let store = WorkspaceStore(dataDirectory: data)
        try await store.openPath(fixture.workspace.path)
        store.excludeTestFilesFromLineCounts = false
        let control = AppControl(store: store, startServer: false)
        let request = try CLIArguments.parse(["view", "set", "--build", "true"])
        let response = await control.respond(request)
        #expect(response.ok && response.result?["build"] == .bool(true) && response.result?["excludesTestsFromTotals"] == .bool(true))
        for _ in 0..<200 {
            if store.buildLineStatistics[.unstaged]?["app.ts"] != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.changeStatistics(for: .staged) == LineChangeStats(additions: 2, deletions: 1, buildEstimate: BuildLineEstimate()))
        #expect(store.changeStatistics(for: .unstaged) == LineChangeStats(additions: 2, deletions: 2, buildEstimate: BuildLineEstimate()))
        let selected = try #require(store.changeSections.first { $0.comparison == .staged }?.changes.first { $0.file.path == "app.ts" })
        store.selectedChangeID = selected.id
        #expect(store.selectedFileStatistics == store.liveLineStatistics[.staged]?["app.ts"])
        #expect(store.selectedFileStatistics?.additions == 2 && store.selectedFileStatistics?.buildEstimate?.delta == 0)
        #expect(store.files.count == 2 && !store.excludeTestFilesFromLineCounts)
        let reopened = WorkspaceStore(dataDirectory: data)
        #expect(reopened.buildMode && !reopened.excludeTestFilesFromLineCounts)
        #expect(try await fixture.git(["diff", "--cached"]) == index)
        #expect(try await fixture.git(["status", "--porcelain=v1"]) == status)
        store.buildMode = false
        #expect(!store.excludesTestsFromTotals)
        #expect(store.selectedFileStatistics?.buildEstimate == nil && store.selectedFileStatistics?.additions == 2)
        await store.buildCountsTask?.value
        #expect(throws: (any Error).self) { try CLIArguments.parse(["view", "set", "--build", "yes"]) }
    }

    @Test @MainActor func capturedProposalsUseTheirOwnCumulativeStatesAndSurviveWorkspaceEdits() async throws {
        let fixture = try await Fixture()
        let original = "export const first: number = 1;\n" + String(repeating: "// context\n", count: 20) + "export const second: number = 1;\n"
        try fixture.write("app.ts", original); try await fixture.commit()
        try fixture.write("app.ts", original.replacingOccurrences(of: "first: number", with: "first: unknown").replacingOccurrences(of: "second: number = 1", with: "second: number = 2"))
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let repository = try await fixture.repository()
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        var review = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Build counts", paths: nil, mutationID: UUID().uuidString)
        let file = try #require(review.files.first)
        #expect(file.blocks.count == 2)
        review = try await store.reviewLibrary.submit(ReviewSubmission(version: 1, reviewID: review.id, expectedRevision: 1, mutationID: UUID().uuidString,
            proposals: [ProposedCommit(id: "types", message: "refactor: change the declared type", purpose: "Types only.", blockIDs: [file.blocks[0].id], dependsOn: []),
                        ProposedCommit(id: "runtime", message: "fix: change the runtime value", purpose: "Runtime code.", blockIDs: [file.blocks[1].id], dependsOn: [])], explanations: []))
        await store.reloadReviews(); try await store.showReview(review.id, proposalID: "runtime", fileID: file.id, validate: false)
        let document = store.reviewDocument, selection = store.selectedReviewBlockID, focus = store.reviewFocusRequest
        try fixture.write("app.ts", "export const completelyDifferent = 200;\n")
        store.buildMode = true
        await store.buildCountsTask?.value
        #expect(store.reviewStatistics(proposalID: "types") == LineChangeStats(additions: 1, deletions: 1, buildEstimate: BuildLineEstimate()))
        #expect(store.reviewStatistics(proposalID: "runtime") == LineChangeStats(additions: 1, deletions: 1, buildEstimate: BuildLineEstimate()))
        #expect(store.reviewStatistics() == LineChangeStats(additions: 2, deletions: 2, buildEstimate: BuildLineEstimate()))
        #expect(store.selectedReviewFileStatistics == LineChangeStats(additions: 1, deletions: 1, buildEstimate: BuildLineEstimate()))
        #expect(store.reviewDocument == document && store.selectedReviewBlockID == selection && store.reviewFocusRequest == focus)
        let key = store.buildCountsRequestKey
        review = try await store.reviewLibrary.submit(ReviewSubmission(version: 1, reviewID: review.id, expectedRevision: review.revision, mutationID: UUID().uuidString, proposals: [], explanations: [BlockExplanation(blockID: file.blocks[0].id, kind: "refactor", what: "Widen the type.", why: "Keep runtime behavior intact.")], merge: true))
        await store.reviewChanged(review)
        #expect(store.buildCountsRequestKey == key, "Note batches must not restart code measurements")
        store.buildMode = false; await store.buildCountsTask?.value
    }
}
