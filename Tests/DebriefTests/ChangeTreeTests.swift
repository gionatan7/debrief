import Testing
@testable import Debrief

struct ChangeTreeTests {
    @Test func newStagedFilesRevealTheirFoldersWithoutChangingSectionChoices() {
        var state = FileBrowserDisclosureState()
        state.collapsedSections = [.staged, .unstaged]
        state.observeStagedFiles(["src/old.ts"], repositoryID: "repo", reveal: true)
        let source = ChangeTreeNode.ID.directory(FileChange.ID(path: "src", comparison: .staged))
        let nested = ChangeTreeNode.ID.directory(FileChange.ID(path: "src/nested", comparison: .staged))
        #expect(state.expandedFolders == [source])
        state.expandedFolders.removeAll()
        state.observeStagedFiles(["src/old.ts"], repositoryID: "repo", reveal: true)
        #expect(state.expandedFolders.isEmpty, "An unchanged refresh must respect manually collapsed folders")
        state.observeStagedFiles(["src/old.ts", "src/nested/new.ts"], repositoryID: "repo", reveal: true)
        #expect(state.expandedFolders == [source, nested])
        #expect(state.collapsedSections == [.staged, .unstaged])
        state.observeStagedFiles([], repositoryID: "repo", reveal: true)
        #expect(state.collapsedSections == [.staged, .unstaged], "Empty sections must retain their collapse choices")
        state.expandedFolders.removeAll()
        state.observeStagedFiles(["src/nested/new.ts"], repositoryID: "repo", reveal: true)
        #expect(state.expandedFolders == [source, nested])
        #expect(state.collapsedSections == [.staged, .unstaged], "A section reappearing must not expand it")
        state.resetFolders()
        #expect(state.expandedFolders.isEmpty && state.collapsedSections == [.staged, .unstaged])
    }

    @Test func stagingDetectionIsScopedToTheRepositoryAndDoesNotRevealInListMode() {
        var state = FileBrowserDisclosureState()
        state.observeStagedFiles(["src/file.ts"], repositoryID: "first", reveal: false)
        #expect(state.expandedFolders.isEmpty)
        state.observeStagedFiles(["src/file.ts"], repositoryID: "second", reveal: true)
        #expect(state.expandedFolders == [.directory(FileChange.ID(path: "src", comparison: .staged))])
    }

    @Test func groupsRepositoryPathsAndSortsFoldersFirst() throws {
        let paths = ["README.md", "src/Feature10.ts", "src/Feature2.ts", "src/nested/same.ts", "docs/same.ts", "odd space/é\n.ts"]
        let changes = paths.map { FileChange(file: ChangedFile(path: $0, worktreeStatus: "M"), comparison: .unstaged) }
        let nodes = ChangeTreeNode.nodes(for: changes)
        #expect(nodes.map(\.name) == ["docs", "odd space", "src", "README.md"])
        let source = try #require(nodes.first { $0.name == "src" })
        #expect(source.children.map(\.name) == ["nested", "Feature2.ts", "Feature10.ts"])
        #expect(source.children[0].children[0].change?.file.path == "src/nested/same.ts")
        #expect(source.children[0].children[0].id != nodes[0].children[0].id)
        #expect(nodes[1].children[0].change?.file.path == "odd space/é\n.ts")
        #expect(ChangeTreeNode.nodes(for: []).isEmpty)
    }

    @Test func stagedAndUnstagedTreesRetainIndependentSelections() throws {
        let file = ChangedFile(path: "src/nested/file.ts", indexStatus: "M", worktreeStatus: "M")
        let sections = ChangeSection.sections(for: [file], comparison: .combined)
        let staged = ChangeTreeNode.nodes(for: sections[0].changes)
        let unstaged = ChangeTreeNode.nodes(for: sections[1].changes)
        #expect(staged[0].id != unstaged[0].id)
        let stagedFile = try #require(staged[0].children[0].children[0].change)
        let unstagedFile = try #require(unstaged[0].children[0].children[0].change)
        #expect(stagedFile.id == sections[0].changes[0].id)
        #expect(unstagedFile.id == sections[1].changes[0].id)
        #expect(stagedFile.id != unstagedFile.id)
    }

    @Test func replacingAFileWithADirectoryKeepsBothChanges() {
        let changes = [
            FileChange(file: ChangedFile(path: "src", worktreeStatus: "D"), comparison: .unstaged),
            FileChange(file: ChangedFile(path: "src/new.ts", worktreeStatus: "?"), comparison: .unstaged)
        ]
        let nodes = ChangeTreeNode.nodes(for: changes)
        #expect(nodes.count == 2)
        #expect(nodes[0].change == nil)
        #expect(nodes[0].children[0].change == changes[1])
        #expect(nodes[1].change == changes[0])
        #expect(nodes[0].id != nodes[1].id)
    }

    @Test func collapsedRowsExcludeNestedFilesAndKeepIndependentScopeIdentities() throws {
        let file = ChangedFile(path: "dictionary/nested/_common.xml", indexStatus: "M", worktreeStatus: "M")
        let sections = ChangeSection.sections(for: [file], comparison: .combined)
        let staged = ChangeTreeNode.nodes(for: sections[0].changes)
        let working = ChangeTreeNode.nodes(for: sections[1].changes)
        let parent = try #require(staged.first), nested = try #require(parent.children.first)
        let expanded = Set([parent.id, nested.id])
        let shown = ChangeTreeNode.visibleRows(in: staged, expanded: expanded)
        #expect(shown.map(\.path) == ["dictionary", "dictionary/nested", "dictionary/nested/_common.xml"])
        #expect(shown.map(\.depth) == [0, 1, 2])
        #expect(shown.last?.change?.id == sections[0].changes[0].id)
        #expect(ChangeTreeNode.visibleRows(in: staged, expanded: [parent.id]).map(\.path) == ["dictionary", "dictionary/nested"])
        #expect(ChangeTreeNode.visibleRows(in: staged, expanded: []).map(\.path) == ["dictionary"])
        #expect(ChangeTreeNode.visibleRows(in: working, expanded: expanded).map(\.path) == ["dictionary"])
        #expect(ChangeTreeNode.visibleRows(in: [], expanded: expanded).isEmpty)
        let workingIDs = Set(ChangeTreeNode.visibleRows(in: working, expanded: [working[0].id, working[0].children[0].id]).map(\.id))
        #expect(workingIDs.isDisjoint(with: shown.map(\.id)))
    }
}
