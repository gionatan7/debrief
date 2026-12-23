import Foundation
import CoreGraphics
import ImageIO
import Testing
import DebriefControl
@testable import Debrief

struct StatisticsAndImagesTests {
    private func png(_ red: UInt8) throws -> Data {
        let pixels = Data([red, 40, 80, 255, red, 80, 40, 255])
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let image = try #require(CGImage(width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func imagePanKeepsThePointerAnchoredDuringZoomAndClampsToImageEdges() {
        let viewport = ImageViewport(size: CGSize(width: 200, height: 100),
                                     imageSize: CGSize(width: 400, height: 200), scale: 2)
        let point = CGPoint(x: 150, y: 35)
        let pan = CGSize(width: 30, height: -20)
        let initial = viewport.imageRect(pan: pan)
        let next = ImageViewport(size: viewport.size, imageSize: viewport.imageSize, scale: 4)
        let zoomed = next.imageRect(pan: viewport.panRetaining(point, pan: pan, at: next.scale))
        #expect((point.x - initial.minX) / viewport.scale == (point.x - zoomed.minX) / next.scale)
        #expect((point.y - initial.minY) / viewport.scale == (point.y - zoomed.minY) / next.scale)
        #expect(viewport.clampedPan(CGSize(width: 1_000, height: -1_000)) == CGSize(width: 150, height: -75))
        let fit = ImageViewport(size: viewport.size, imageSize: viewport.imageSize, scale: 0.5)
        #expect(fit.clampedPan(pan) == .zero)
    }

    @Test func numstatPreservesTabsNewlinesRenamesAndBinaryFlags() {
        let data = Data("2\t3\tname\twith\nnewline.ts\0-\t-\timage.png\0".utf8) + Data("4\t1\t\0old.ts\0new.ts\0".utf8)
        let values = GitParsing.lineStatistics(data)
        #expect(values["name\twith\nnewline.ts"] == LineChangeStats(additions: 2, deletions: 3))
        #expect(values["new.ts"] == LineChangeStats(additions: 4, deletions: 1))
        #expect(values["image.png"]?.isBinary == true)
        #expect(LineChangeStats.total(values.values) == LineChangeStats(additions: 6, deletions: 4))
        #expect(values["name\twith\nnewline.ts"]?.delta == -1)
        #expect(values["new.ts"]?.delta == 3)
        #expect(LineChangeStats(additions: 4, deletions: 4).delta == 0)
    }

    @Test func recognizesConventionalTestPathsWithoutHidingProductionNames() {
        for path in ["Tests/DebriefTests/RendererTests.swift", "packages/widget/__tests__/render.tsx", "src/test/java/Server.java",
                     "spec/requests/login.rb", "MyApp.Tests/Helpers.cs", "e2e/login.ts", "src/foo.test.ts", "src/foo.spec.tsx",
                     "src/foo.test.ts.snap", "tests/helpers/input.json", "src/test_parser.py", "src/parser_test.go",
                     "src/parser_unittest.cc", "src/ParserTest.java", "src/ParserTests.swift", "src/ParserSpec.kt"] {
            #expect(TestFilePath.matches(path), "Expected test path: \(path)")
        }
        for path in ["src/Contest.swift", "src/Latest.ts", "src/TestSupport.swift", "Sources/TestingLibrary.swift",
                     "src/contests/router.ts", "src/specification.ts", "src/testimonials.ts", "test-results.json", "README.md", ""] {
            #expect(!TestFilePath.matches(path), "Expected production path: \(path)")
        }
    }

    @Test @MainActor func testExclusionDefaultsOnAndPersistsThroughControlAndRestart() async throws {
        let fixture = try await Fixture()
        let data = fixture.root.appendingPathComponent("Data")
        let store = WorkspaceStore(dataDirectory: data)
        #expect(store.excludeTestFilesFromLineCounts)
        try ControlPaths.preparePrivateDirectory(data)
        try Data(#"{"theme":"light","projects":[]}"#.utf8).write(to: data.appendingPathComponent("preferences.json"))
        let upgraded = WorkspaceStore(dataDirectory: data)
        #expect(upgraded.excludeTestFilesFromLineCounts && upgraded.theme == .light)
        let control = AppControl(store: upgraded, startServer: false)
        let response = await control.respond(ControlRequest("view.set", ["exclude-tests": "false"]))
        #expect(response.ok && response.result?["excludeTests"] == .bool(false))
        #expect(upgraded.controlError == nil)
        let reopened = WorkspaceStore(dataDirectory: data)
        #expect(!reopened.excludeTestFilesFromLineCounts && reopened.theme == .light)
        reopened.excludeTestFilesFromLineCounts = true
        #expect(WorkspaceStore(dataDirectory: data).excludeTestFilesFromLineCounts)
    }

    @Test @MainActor func testExclusionAppliesToComparisonAndProposalTotalsButKeepsFiles() async throws {
        let fixture = try await Fixture()
        let paths = ["src/app.swift", "Tests/AppTests.swift", "__tests__/Other.swift"]
        for path in paths { try fixture.write(path, "before\n") }
        try await fixture.commit()
        for (index, path) in paths.enumerated() { try fixture.write(path, String(repeating: "after\n", count: index + 2)) }
        let repository = try await fixture.repository()
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        store.files = repository.changes
        let statistics: [String: LineChangeStats] = [
            paths[0]: LineChangeStats(additions: 2, deletions: 1),
            paths[1]: LineChangeStats(additions: 3, deletions: 1),
            paths[2]: LineChangeStats(additions: 4, deletions: 1)
        ]
        for scope in Comparison.allCases { store.lineStatistics[scope] = statistics }
        store.selectedChangeID = FileChange.ID(path: paths[1], comparison: .unstaged)
        var review = try await store.reviewLibrary.capture(repository: repository, comparison: .combined, baseline: nil, title: "Counts fixture", paths: nil, mutationID: UUID().uuidString)
        let testFile = try #require(review.files.first { $0.path == paths[1] })
        review.proposals = [
            ProposedCommit(id: "mixed", message: "feat: update app", purpose: "App and tests", blockIDs: review.files.filter { $0.path != paths[2] }.flatMap(\.blocks).map(\.id), dependsOn: []),
            ProposedCommit(id: "tests", message: "test: extend coverage", purpose: "Tests only", blockIDs: review.files.filter { $0.path == paths[2] }.flatMap(\.blocks).map(\.id), dependsOn: [])
        ]
        store.activeReview = review
        store.selectedReviewFileID = testFile.id
        store.filter = "Tests"
        for scope in Comparison.allCases { #expect(store.changeStatistics(for: scope) == LineChangeStats(additions: 2, deletions: 1)) }
        #expect(store.reviewStatistics() == LineChangeStats(additions: 2, deletions: 1))
        #expect(store.reviewStatistics(proposalID: "mixed") == LineChangeStats(additions: 2, deletions: 1))
        #expect(store.reviewStatistics(proposalID: "tests") == LineChangeStats())
        #expect(store.files.count == 3 && store.reviewFiles.count == 3)
        #expect(store.selectedFileStatistics == statistics[paths[1]])
        #expect(store.selectedReviewFileStatistics == statistics[paths[1]])
        #expect(store.fileBrowserStatistics[.staged]?[paths[1]]?.delta == 2)
        store.reviewMode = true
        store.selectedProposalID = "mixed"
        #expect(store.fileBrowserStatistics[.combined]?[paths[0]]?.delta == 1)
        #expect(store.fileBrowserStatistics[.combined]?[paths[1]]?.delta == 2, "Test file rows retain their own counts")
        #expect(store.fileBrowserStatistics[.combined]?[paths[2]] == nil, "Only files in the selected proposal are counted")
        store.selectedProposalID = "tests"
        #expect(store.fileBrowserStatistics[.combined]?[paths[2]]?.delta == 3)
        store.selectedProposalID = nil
        #expect(store.fileBrowserStatistics[.combined]?.count == 3)
        store.excludeTestFilesFromLineCounts = false
        for scope in Comparison.allCases { #expect(store.changeStatistics(for: scope) == LineChangeStats(additions: 9, deletions: 3)) }
        #expect(store.reviewStatistics() == LineChangeStats(additions: 9, deletions: 3))
        #expect(store.reviewStatistics(proposalID: "mixed") == LineChangeStats(additions: 5, deletions: 2))
        #expect(store.reviewStatistics(proposalID: "tests") == LineChangeStats(additions: 4, deletions: 1))
    }

    @Test func countsSeparateStagedWorkingRenamedAndUntrackedContent() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "one\ntwo\nthree\n")
        try fixture.write("old\nname.ts", "rename\n")
        try await fixture.commit()
        try fixture.write("file.ts", "one\nchanged\nthree\nextra\n")
        try await fixture.git(["add", "file.ts"])
        try await fixture.git(["mv", "old\nname.ts", "renamed\tfile.ts"])
        try fixture.write("file.ts", "one\nchanged\nextra\nlast\n")
        try fixture.write("new.ts", "first\nlast")
        let repository = try await fixture.repository()
        let staged = try await GitService.lineStatistics(in: repository, comparison: .staged, baseline: nil, files: repository.changes)
        let working = try await GitService.lineStatistics(in: repository, comparison: .unstaged, baseline: nil, files: repository.changes)
        #expect(staged["file.ts"] == LineChangeStats(additions: 2, deletions: 1))
        #expect(staged["renamed\tfile.ts"] == LineChangeStats())
        #expect(staged["new.ts"] == nil)
        #expect(working["file.ts"] == LineChangeStats(additions: 1, deletions: 1))
        #expect(working["new.ts"] == LineChangeStats(additions: 2, deletions: 0))
        #expect(LineChangeStats.total(staged.values) == LineChangeStats(additions: 2, deletions: 1))
    }

    @Test @MainActor func refreshRetainsCountsUntilTheReplacementIsReady() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n"); try await fixture.commit()
        try fixture.write("file.ts", "staged\n"); try await fixture.git(["add", "file.ts"])
        try fixture.write("file.ts", "working\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let repository = try await fixture.repository()
        store.repositories = [repository]
        store.selectedRepositoryID = repository.id
        await store.loadFiles()
        let initial: [Comparison: [String: LineChangeStats]] = [
            .staged: ["file.ts": LineChangeStats(additions: 1, deletions: 1)],
            .unstaged: ["file.ts": LineChangeStats(additions: 1, deletions: 1)]
        ]
        for _ in 0..<100 {
            if store.lineStatistics == initial { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(store.lineStatistics == initial)
        await store.loadFiles()
        #expect(store.lineStatistics == initial, "An unchanged refresh must not remove the badges")
        #expect(store.selectedFileStatistics == initial[.staged]?["file.ts"])
        try fixture.write("file.ts", "working\nextra\n")
        await store.loadFiles()
        #expect(store.lineStatistics == initial, "Keep both scopes visible while the new counts load")
        var updated = initial
        updated[.unstaged]?["file.ts"] = LineChangeStats(additions: 2, deletions: 1)
        for _ in 0..<100 {
            if store.lineStatistics == updated { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(store.lineStatistics == updated)
        store.comparison = .unstaged
        #expect(store.lineStatistics.isEmpty, "Counts from another comparison must not be retained")
    }

    @Test @MainActor func svgPreviewUsesBothRevisionsAndRetainsTheSourceDiff() async throws {
        let fixture = try await Fixture()
        let path = "art.SVG"
        let before = "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='20'><rect width='40' height='20' fill='red'/></svg>"
        let after = "<svg xmlns='http://www.w3.org/2000/svg' width='60' height='30'><rect width='60' height='30' fill='blue'/></svg>"
        try fixture.write(path, before)
        try await fixture.commit()
        try fixture.write(path, after)
        let repository = try await fixture.repository()
        let document = try await GitService.document(ChangedFile(path: path), in: repository,
                                                      comparison: .combined, baseline: nil)
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        #expect(document.original == before && document.modified == after)
        #expect(document.notice == nil && document.images == nil)
        #expect(document.showsImagePreview(svgPreview: store.svgPreview))
        #expect(!document.showsImagePreview(svgPreview: false))

        let frames = await SVGPreviewRenderer.frames(before: document.original, after: document.modified)
        #expect(frames.before?.width == 40 && frames.before?.height == 20)
        #expect(frames.after?.width == 60 && frames.after?.height == 30)

        let oneSided = await SVGPreviewRenderer.frames(before: "Invalid SVG", after: document.modified)
        #expect(oneSided.before == nil && oneSided.after?.width == 60)
    }

    @Test func imageVersionsUseTheIndexAndCapturedDigests() async throws {
        let fixture = try await Fixture()
        let first = try png(20), second = try png(100), third = try png(220)
        let url = fixture.workspace.appendingPathComponent("picture.png")
        try first.write(to: url)
        try await fixture.commit()
        try second.write(to: url)
        try await fixture.git(["add", "picture.png"])
        try third.write(to: url)
        let repository = try await fixture.repository()
        let file = try #require(repository.changes.first)
        let staged = try await GitService.document(file, in: repository, comparison: .staged, baseline: nil)
        let working = try await GitService.document(file, in: repository, comparison: .unstaged, baseline: nil)
        #expect(staged.images?.original?.data == first && staged.images?.modified?.data == second)
        #expect(working.images?.original?.data == second && working.images?.modified?.data == third)
        #expect(working.images?.modified?.width == 2 && working.images?.modified?.height == 1)
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let record = try await library.capture(repository: repository, comparison: .combined, baseline: nil, title: "Image fixture", paths: nil, mutationID: UUID().uuidString)
        let captured = try await library.document(reviewID: record.id, fileID: #require(record.files.first).id)
        #expect(captured.images?.modified?.data == third)
        try second.write(to: url)
        let changed = try await library.document(reviewID: record.id, fileID: #require(record.files.first).id)
        #expect(changed.images?.original?.data == first && changed.images?.modified == nil)
        try await fixture.git(["rm", "--cached", "picture.png"])
        let deleted = try await GitService.document(ChangedFile(path: "picture.png", indexStatus: "D"), in: repository, comparison: .staged, baseline: nil)
        #expect(deleted.images?.original?.data == first && deleted.images?.modified == nil)
        #expect(ImageContent(data: Data(repeating: 0, count: ImageContent.maximumBytes + 1)) == nil)
    }
}
