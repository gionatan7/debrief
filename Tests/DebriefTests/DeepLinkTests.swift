import Foundation
import Testing
@testable import Debrief

@Suite(.serialized) @MainActor struct DeepLinkTests {
    @Test func encodedPathsRoundTripAndMalformedURLsAreRejected() throws {
        let path = "folder/a #&+é.swift"
        let url = try #require(DebriefLink.url(worktree: "/example/work tree+é", file: path, comparison: .unstaged))
        let link = try DebriefLink(url)
        #expect(link.worktree == "/example/work tree+é" && link.file == path && link.comparison == .unstaged)
        let invalid = [
            "https://open?worktree=/example", "debrief://delete?worktree=/example",
            "debrief://user@open?worktree=/example", "debrief://open:80?worktree=/example",
            "debrief://open/other?worktree=/example", "debrief://open?file=test.swift",
            "debrief://open?worktree=relative", "debrief://open?worktree=/a&worktree=/b",
            "debrief://open?worktree=/a&file=../outside", "debrief://open?worktree=/a&file=/absolute",
            "debrief://open?worktree=/a&file=.git/config", "debrief://open?worktree=/a&file=a%00b",
            "debrief://open?worktree=/a&comparison=wrong", "debrief://open?worktree=/a&comparison=baseline",
            "debrief://open?worktree=/a&baseline=HEAD", "debrief://open?worktree=/a&execute=delete"
        ]
        for value in invalid {
            #expect(throws: (any Error).self) { try DebriefLink(#require(URL(string: value))) }
        }
    }

    @Test func unregisteredRepositoryIsAddedAndExactFileIsSelected() async throws {
        let fixture = try await Fixture()
        try fixture.write("other.ts", "before\n")
        try fixture.write("folder/a #&+é.ts", "before\n")
        try await fixture.commit()
        try fixture.write("other.ts", "after\n")
        try fixture.write("folder/a #&+é.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        let url = try #require(DebriefLink.url(worktree: fixture.workspace.path, file: "folder/a #&+é.ts", comparison: .unstaged))
        try await store.openDeepLink(url)
        #expect(store.repositoryCatalog.count == 1 && store.selectedRepositoryID == fixture.workspace.path)
        #expect(store.selectedFile?.path == "folder/a #&+é.ts" && store.document?.modified == "after\n")
        #expect(!store.reviewMode && !store.browsingProjects)
        try await store.openDeepLink(url)
        #expect(store.repositoryCatalog.count == 1 && store.projects.count == 1)
        #expect(try await fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
    }

    @Test func nestedRepositoryReusesItsParentAndExplicitWorktreeIsExact() async throws {
        let parent = try await Fixture(name: "parent"), nested = try await Fixture(name: "docs")
        for fixture in [parent, nested] { try fixture.write("file.ts", "before\n"); try await fixture.commit() }
        try nested.write("file.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: parent.root.appendingPathComponent("Data"))
        try await store.openPath(parent.workspace.path)
        let context = try #require(store.selectedCatalogRepository?.id)
        try FileManager.default.createSymbolicLink(at: parent.workspace.appendingPathComponent("docs"), withDestinationURL: nested.workspace)
        try await store.openDeepLink(#require(URL(string: "debrief://open?repository=docs&file=file.ts&comparison=unstaged")))
        #expect(store.selectedRepositoryID == nested.workspace.path && store.selectedCatalogRepository?.id == context)
        #expect(store.repositoryCatalog.count == 1 && store.projects.count == 1)
        let exactNested = try #require(DebriefLink.url(worktree: nested.workspace.path, file: "file.ts", comparison: .unstaged))
        try await store.openDeepLink(exactNested)
        #expect(store.selectedRepositoryID == nested.workspace.path && store.repositoryCatalog.count == 1)
        let feature = parent.root.appendingPathComponent("feature")
        try await parent.git(["worktree", "add", "-b", "feature", feature.path])
        try Data("feature\n".utf8).write(to: feature.appendingPathComponent("file.ts"))
        let exactFeature = try #require(DebriefLink.url(worktree: feature.path, file: "file.ts", comparison: .unstaged))
        var featureLink = try #require(URLComponents(url: exactFeature, resolvingAgainstBaseURL: false))
        featureLink.queryItems?.append(URLQueryItem(name: "repository", value: "parent"))
        try await store.openDeepLink(#require(featureLink.url))
        #expect(store.selectedRepositoryID == feature.path && store.document?.modified == "feature\n")
        #expect(store.repositoryCatalog.count == 1 && store.selectedCatalogRepository?.id == context)
    }

    @Test func firstMatchingContainedRepositoryWinsWithoutAWorktree() async throws {
        let first = try await Fixture(name: "first"), second = try await Fixture(name: "second")
        let docsA = try await Fixture(name: "docs"), docsB = try await Fixture(name: "docs")
        for fixture in [first, second, docsA, docsB] { try fixture.write("file.ts", "before\n"); try await fixture.commit() }
        try docsA.write("file.ts", "first\n"); try docsB.write("file.ts", "second\n")
        try FileManager.default.createSymbolicLink(at: first.workspace.appendingPathComponent("docs"), withDestinationURL: docsA.workspace)
        try FileManager.default.createSymbolicLink(at: second.workspace.appendingPathComponent("docs"), withDestinationURL: docsB.workspace)
        let store = WorkspaceStore(dataDirectory: first.root.appendingPathComponent("Data"))
        try await store.openPath(first.workspace.path); try await store.openPath(second.workspace.path)
        let registrations = store.repositoryCatalog.count
        try await store.openDeepLink(#require(URL(string: "debrief://open?repository=docs&file=file.ts&comparison=unstaged")))
        #expect(store.selectedRepositoryID == docsA.workspace.path && store.document?.modified == "first\n")
        var explicit = URLComponents(string: "debrief://open")!
        explicit.queryItems = [URLQueryItem(name: "repository", value: "docs"), URLQueryItem(name: "worktree", value: second.workspace.path), URLQueryItem(name: "file", value: "file.ts"), URLQueryItem(name: "comparison", value: "unstaged")]
        try await store.openDeepLink(#require(explicit.url))
        #expect(store.selectedRepositoryID == docsB.workspace.path && store.document?.modified == "second\n")
        #expect(store.repositoryCatalog.count == registrations)
    }

    @Test func coldLaunchQueuesLinksAndMissingFilesDoNotSelectUnrelatedChanges() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n"); try await fixture.commit()
        try fixture.write("file.ts", "staged\n"); try await fixture.git(["add", "file.ts"])
        try fixture.write("file.ts", "working\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        store.receiveDeepLink(try #require(DebriefLink.url(worktree: fixture.workspace.path, file: "file.ts", comparison: .staged)))
        #expect(store.deepLinkTask == nil && store.pendingDeepLinks.count == 1)
        await store.startup()
        await store.deepLinkTask?.value
        #expect(store.deepLinkError == nil && store.selectedChange?.comparison == .staged)
        #expect(store.document?.modified == "staged\n")
        store.receiveDeepLink(try #require(DebriefLink.url(worktree: fixture.workspace.path, file: "missing.ts", comparison: .unstaged)))
        await store.deepLinkTask?.value
        #expect(store.deepLinkError?.contains("missing.ts") == true)
        #expect(store.selectedChange == nil && store.document == nil)
    }
}
