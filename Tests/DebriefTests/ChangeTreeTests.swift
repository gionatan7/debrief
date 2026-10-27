import Testing
@testable import Debrief

struct ChangeTreeTests {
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
}
