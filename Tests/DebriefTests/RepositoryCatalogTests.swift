import Foundation
import Testing
import DebriefControl
@testable import Debrief

@Suite(.serialized) @MainActor struct RepositoryCatalogTests {
    @Test func worktreesUseLatestReviewOrCommitRegardlessOfRepositorySorting() async throws {
        let fixture = try await Fixture()
        let older = fixture.root.appendingPathComponent("older"), newer = fixture.root.appendingPathComponent("newer")
        try fixture.write("file.ts", "main\n")
        try await fixture.git(["add", "file.ts"])
        let initial = try await CommandRunner.run("/usr/bin/env", ["GIT_AUTHOR_DATE=2000-01-01T00:00:00Z", "GIT_COMMITTER_DATE=2000-01-01T00:00:00Z", "/usr/bin/git", "-C", fixture.workspace.path, "commit", "-m", "Fixture"])
        #expect(initial.status == 0)
        for (tree, date) in [(older, "2010-01-01T00:00:00Z"), (newer, "2020-01-01T00:00:00Z")] {
            try await fixture.git(["worktree", "add", "-b", tree.lastPathComponent, tree.path])
            try Data((tree.lastPathComponent + "\n").utf8).write(to: tree.appendingPathComponent("file.ts"))
            try await fixture.git(["-C", tree.path, "add", "file.ts"])
            let commit = try await CommandRunner.run("/usr/bin/env", ["GIT_AUTHOR_DATE=" + date, "GIT_COMMITTER_DATE=" + date, "/usr/bin/git", "-C", tree.path, "commit", "-m", "Fixture"])
            #expect(commit.status == 0)
        }
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        let family = try #require(store.repositoryCatalog.first)
        #expect(store.projectOrganization.sorting == "manual")
        #expect(store.recentWorktrees(in: family).map(\.directory) == [newer.path, older.path, fixture.workspace.path])
        #expect(family.directory == fixture.workspace.path && family.worktrees.first?.isMain == true)
        try Data("reviewed\n".utf8).write(to: older.appendingPathComponent("file.ts"))
        let review = try await store.reviewLibrary.capture(repository: Repository(name: "older", directory: older.path), comparison: .combined, baseline: nil, title: "Worktree review", paths: nil, mutationID: UUID().uuidString)
        await store.reloadReviews()
        #expect(store.recentWorktrees(in: family).first?.directory == older.path)
        #expect(store.worktreeActivityDates[older.path] == ISO8601DateFormatter().date(from: review.createdAt))
        try Data("new commit\n".utf8).write(to: newer.appendingPathComponent("file.ts"))
        try await fixture.git(["-C", newer.path, "add", "file.ts"])
        let commit = try await CommandRunner.run("/usr/bin/env", ["GIT_AUTHOR_DATE=2090-01-01T00:00:00Z", "GIT_COMMITTER_DATE=2090-01-01T00:00:00Z", "/usr/bin/git", "-C", newer.path, "commit", "-m", "Fixture"])
        #expect(commit.status == 0)
        await store.refreshProjectActivity(force: true)
        #expect(store.recentWorktrees(in: family).first?.directory == newer.path)
        #expect(store.repository?.directory == fixture.workspace.path, "Sorting must preserve the selected checkout")
        store.worktreeActivityDates = [:]
        #expect(store.recentWorktrees(in: family).map(\.directory) == family.worktrees.map(\.directory).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }

    @Test func containedRepositoriesStayInTheirParentWorktreeContext() async throws {
        let main = try await Fixture(name: "main"), docs = try await Fixture(name: "docs"), plugin = try await Fixture(name: "plugin")
        for fixture in [main, docs, plugin] { try fixture.write("file.ts", "before\n"); try await fixture.commit() }
        try FileManager.default.createSymbolicLink(at: main.workspace.appendingPathComponent("docs"), withDestinationURL: docs.workspace)
        try FileManager.default.createSymbolicLink(at: main.workspace.appendingPathComponent("plugin"), withDestinationURL: plugin.workspace)
        try main.write("invalid.code-workspace", "malformed workspace")
        try docs.write("file.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: main.root.appendingPathComponent("Data"))
        try await store.openPath(main.workspace.path)
        let parent = try #require(store.selectedCatalogRepository)
        #expect(Set(store.repositories.map(\.id)) == Set([main.workspace.path, docs.workspace.path, plugin.workspace.path]))
        #expect(store.selectedRepositoryID == main.workspace.path)
        await store.selectRepository(docs.workspace.path)
        #expect(store.repository?.name == "docs" && store.files.map(\.path) == ["file.ts"])
        #expect(store.selectedCatalogRepository?.id == parent.id && store.repositoryTitle == "main")
        #expect(store.selectedCatalogWorktree?.id == main.workspace.path)
        let sync = await AppControl(store: store, startServer: false).respond(try CLIArguments.parse(["sync", "status"]))
        #expect(sync.ok && sync.result?["repositoryID"] == .string(docs.workspace.path))
        await store.refreshRepositoryCatalog(force: true)
        #expect(store.selectedCatalogRepository?.id == parent.id)
        let feature = main.root.appendingPathComponent("feature")
        try await main.git(["worktree", "add", "-b", "feature", feature.path])
        await store.refreshRepositoryCatalog(force: true)
        try await store.selectWorktree(feature.path)
        #expect(store.repositories.map(\.id) == [feature.path])
        #expect(store.selectedCatalogWorktree?.id == feature.path)
        try FileManager.default.createSymbolicLink(at: feature.appendingPathComponent("docs"), withDestinationURL: docs.workspace)
        await store.refresh(discoverRepositories: true)
        #expect(store.repositories.contains(where: { $0.id == docs.workspace.path }))
    }

    @Test func porcelainPreservesPathsAndWorktreeFlags() {
        let data = Data("worktree /example/main\0HEAD abc\0branch refs/heads/main\0\0worktree /example/feature with\nnewline\0HEAD def\0detached\0locked inspection\0\0worktree /example/removed\0prunable missing\0\0".utf8)
        let trees = GitParsing.worktrees(data)
        #expect(trees.count == 3 && trees[0].isMain && trees[0].branch == "main")
        #expect(trees[1].directory == "/example/feature with\nnewline" && trees[1].branch == "detached" && trees[1].isLocked)
        #expect(trees[2].isPrunable)
    }

    @Test func groupingUsesSharedMetadataAndRemembersTheSelectedWorktree() async throws {
        let first = try await Fixture(), independent = try await Fixture()
        for fixture in [first, independent] { try fixture.write("file.ts", "before\n"); try await fixture.commit() }
        let feature = first.root.appendingPathComponent("feature")
        try await first.git(["worktree", "add", "-b", "feature", feature.path])
        let data = first.root.appendingPathComponent("Data")
        let store = WorkspaceStore(dataDirectory: data)
        try store.importProjects([
            WorkspaceProject(id: "main", name: "Old alias", directory: first.workspace.path),
            WorkspaceProject(id: "feature", name: "Same repository", directory: feature.path),
            WorkspaceProject(id: "independent", name: "Independent", directory: independent.workspace.path)
        ])
        store.saveProjectGroup(name: "Work")
        let group = try #require(store.projectOrganization.groups.first)
        store.assignProject(first.workspace.path, groupID: group.id)
        await store.loadProjects()
        #expect(store.repositoryCatalog.count == 2 && store.projects.count == 2)
        let family = try #require(store.repositoryCatalog.first { $0.worktrees.contains { $0.directory == feature.path } })
        #expect(family.name == "workspace" && family.worktrees.count == 2)
        #expect(Set(store.repositoryCatalog.map(\.id)).count == 2, "Separate repositories with the same basename must stay separate")
        #expect(store.projectOrganization.assignments[family.directory] == group.id)
        try await store.selectWorktree(feature.path)
        #expect(store.repository?.directory == feature.path && store.repository?.branch == "feature")
        #expect(store.repositoryTitle == "workspace" && store.selectedCatalogRepository?.id == family.id)
        let reopened = WorkspaceStore(dataDirectory: data)
        await reopened.startup()
        #expect(reopened.repository?.directory == feature.path && reopened.selectedCatalogRepository?.id == family.id)
        let preferences = try JSONSerialization.jsonObject(with: Data(contentsOf: data.appendingPathComponent("preferences.json"))) as? [String: Any]
        #expect(preferences?["repositories"] != nil && preferences?["projects"] == nil)
    }

    @Test func listLabelsPersistAndClearingRestoresTheRepositoryName() async throws {
        let fixture = try await Fixture(name: "sample")
        try fixture.write("file.ts", "before\n")
        try await fixture.commit()
        let feature = fixture.root.appendingPathComponent("feature")
        try await fixture.git(["worktree", "add", "-b", "feature", feature.path])
        let data = fixture.root.appendingPathComponent("Data")
        let store = WorkspaceStore(dataDirectory: data)
        try await store.openPath(feature.path)
        let entry = try #require(store.selectedCatalogRepository)
        #expect(entry.label == nil && entry.displayName == "sample")

        try await store.updateProject(entry.registrationID, name: entry.name, directory: entry.directory, label: "  Release work  ")
        await store.refreshRepositoryCatalog(force: true)
        #expect(store.selectedCatalogRepository?.displayName == "Release work")
        #expect(store.repositoryTitle == "sample" && store.selectedCatalogWorktree?.id == feature.path)

        let reopened = WorkspaceStore(dataDirectory: data)
        await reopened.startup()
        #expect(reopened.selectedCatalogRepository?.label == "Release work" && reopened.repository?.directory == feature.path)
        // Location edits do not supply a label and preserve the existing value.
        let control = AppControl(store: reopened, startServer: false)
        let edit = await control.respond(try CLIArguments.parse(["repositories", "update", entry.id, "--directory", entry.directory]))
        #expect(edit.ok && reopened.selectedCatalogRepository?.label == "Release work")

        try await reopened.updateProject(entry.registrationID, name: entry.name, directory: entry.directory, label: " \n")
        await reopened.refreshRepositoryCatalog(force: true)
        #expect(reopened.selectedCatalogRepository?.label == nil && reopened.selectedCatalogRepository?.displayName == "sample")
        let reset = WorkspaceStore(dataDirectory: data)
        await reset.loadProjects()
        #expect(reset.repositoryCatalog.first?.displayName == "sample")
    }

    @Test func cliSelectsExactWorktreesAndUnregistersWithoutDeletingData() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n"); try await fixture.commit()
        let feature = fixture.root.appendingPathComponent("feature")
        try await fixture.git(["worktree", "add", "-b", "feature", feature.path])
        try Data("after\n".utf8).write(to: feature.appendingPathComponent("file.ts"))
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        let family = try #require(store.repositoryCatalog.first)
        let control = AppControl(store: store, startServer: false)
        let listing = await control.respond(try CLIArguments.parse(["repositories", "list"]))
        #expect(listing.ok)
        let trees = await control.respond(try CLIArguments.parse(["worktrees", "list", "--repository", family.id]))
        #expect(trees.ok && trees.result?["total"] == .number(2))
        let selection = await control.respond(try CLIArguments.parse(["worktrees", "select", feature.path]))
        #expect(selection.ok && selection.result?["worktreeID"] == .string(feature.path))
        #expect(store.repository?.directory == feature.path && store.files.map(\.path) == ["file.ts"])
        let review = try await store.reviewLibrary.capture(repository: #require(store.repository), comparison: .combined, baseline: nil, title: "Retained review", paths: nil, mutationID: UUID().uuidString)
        let removal = await control.respond(try CLIArguments.parse(["repositories", "remove", family.id]))
        #expect(removal.ok && store.repositoryCatalog.isEmpty && store.projects.isEmpty)
        #expect(try String(contentsOf: feature.appendingPathComponent("file.ts"), encoding: .utf8) == "after\n")
        #expect(FileManager.default.fileExists(atPath: fixture.workspace.appendingPathComponent("file.ts").path))
        #expect(try await store.reviewLibrary.load(review.id).id == review.id)
        #expect(throws: (any Error).self) { try CLIArguments.parse(["projects", "list"]) }
        #expect(throws: (any Error).self) { try CLIArguments.parse(["repositories", "list", "--project", "old"]) }
        #expect(try CLIArguments.parse(["navigate", "repositories"]).operation == "navigate.repositories")
    }

    @Test func linkedWorktreeWatcherFocusRefreshAndSnapshotRevalidationStayFresh() async throws {
        let fixture = try await Fixture()
        try fixture.write("a.ts", "export const a = 1;\n")
        try fixture.write("b.ts", "export const b = 1;\n")
        try await fixture.commit()
        let feature = fixture.root.appendingPathComponent("feature")
        try await fixture.git(["worktree", "add", "-b", "feature", feature.path])
        try Data("export const a = 2;\n".utf8).write(to: feature.appendingPathComponent("a.ts"))
        try Data("export const b = 2;\n".utf8).write(to: feature.appendingPathComponent("b.ts"))

        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        store.ready = true
        store.buildMode = true
        let initialCounter = store.buildCounter

        // Switch to linked worktree: BuildLineCounter must stay warm across worktree switches.
        try await store.selectWorktree(feature.path)
        #expect(store.selectedRepositoryID == feature.path)
        #expect(store.buildCounter === initialCounter)
        #expect(store.changeSections.first(where: { $0.comparison == .staged }) == nil)

        // External `git add` in linked worktree is detected promptly via kqueue watcher.
        try await fixture.git(["-C", feature.path, "add", "a.ts"])
        for _ in 0..<100 {
            if store.changeSections.first(where: { $0.comparison == .staged })?.changes.contains(where: { $0.file.path == "a.ts" }) == true { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(store.changeSections.first(where: { $0.comparison == .staged })?.changes.map(\.file.path) == ["a.ts"])

        // App activation immediately picks up newly staged files without waiting for watcher debounce.
        try await fixture.git(["-C", feature.path, "add", "b.ts"])
        store.handleApplicationDidBecomeActive()
        for _ in 0..<100 {
            let staged = store.changeSections.first(where: { $0.comparison == .staged })?.changes.map(\.file.path) ?? []
            if staged == ["a.ts", "b.ts"] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.changeSections.first(where: { $0.comparison == .staged })?.changes.map(\.file.path) == ["a.ts", "b.ts"])

        // External `git commit` in linked worktree updates HEAD via common git dir ref watcher.
        let headBeforeCommit = store.repository?.head
        try await fixture.git(["-C", feature.path, "commit", "-m", "Linked worktree commit"])
        for _ in 0..<100 {
            if store.repository?.head != headBeforeCommit && store.files.isEmpty { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(store.repository?.head != headBeforeCommit)
        #expect(store.files.isEmpty)

        // Switching away and back revalidates cached worktree snapshots against external edits.
        try await store.selectWorktree(fixture.workspace.path)
        try Data("export const a = 3;\n".utf8).write(to: feature.appendingPathComponent("a.ts"))
        try await store.selectWorktree(feature.path)
        #expect(store.files.map(\.path) == ["a.ts"])
        #expect(store.document?.modified == "export const a = 3;\n")
    }
}
