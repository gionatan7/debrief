import Foundation
import Testing
import DebriefControl
@testable import Debrief

@Suite(.serialized) @MainActor struct FileDiscardTests {
    private func service(_ fixture: Fixture) -> FileDiscardService {
        let trash = fixture.root.appendingPathComponent("Trash")
        return FileDiscardService(moveToTrash: { file in
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            let destination = trash.appendingPathComponent(UUID().uuidString + "-" + file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: destination)
            return destination
        })
    }

    @Test func discardRestoresCommittedContentsAndUndoRestoresWorkingContentsAndStaging() async throws {
        let fixture = try await Fixture()
        try fixture.write("src/file.txt", "original\n"); try await fixture.commit()
        try fixture.write("src/file.txt", "staged\n"); try await fixture.git(["add", "src/file.txt"])
        try fixture.write("src/file.txt", "working\n")
        let index = try await fixture.git(["ls-files", "--stage", "-z"])
        let trash = service(fixture)
        let file = try await trash.discard(path: "src/file.txt", repositoryDirectory: fixture.workspace.path)
        #expect(try String(contentsOf: file.original, encoding: .utf8) == "original\n")
        #expect(try String(contentsOf: #require(file.trashed), encoding: .utf8) == "working\n")
        #expect(try await fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        try await trash.restore(file)
        #expect(try String(contentsOf: file.original, encoding: .utf8) == "working\n")
        #expect(try await fixture.git(["ls-files", "--stage", "-z"]) == index)
    }

    @Test func symlinksAreMovedWithoutTouchingTheirTargets() async throws {
        let fixture = try await Fixture()
        let target = fixture.root.appendingPathComponent("outside.txt")
        try Data("kept\n".utf8).write(to: target)
        let link = fixture.workspace.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let trash = service(fixture)
        let file = try await trash.discard(path: "link.txt", repositoryDirectory: fixture.workspace.path)
        #expect(try String(contentsOf: target, encoding: .utf8) == "kept\n")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: #require(file.trashed).path) == target.path)
        try await trash.restore(file)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        try FileManager.default.createSymbolicLink(atPath: fixture.workspace.appendingPathComponent("broken.txt").path, withDestinationPath: "missing.txt")
        let broken = try await trash.discard(path: "broken.txt", repositoryDirectory: fixture.workspace.path)
        try await trash.restore(broken)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: broken.original.path) == "missing.txt")
    }

    @Test func addedAndDeletedFilesRestoreTheirCommittedPresenceAndCanBeUndone() async throws {
        let fixture = try await Fixture()
        try fixture.write("deleted.txt", "committed\n"); try await fixture.commit()
        try await fixture.git(["rm", "deleted.txt"])
        try fixture.write("added.txt", "staged\n"); try await fixture.git(["add", "added.txt"])
        try fixture.write("added.txt", "working\n")
        let index = try await fixture.git(["ls-files", "--stage", "-z"])
        let trash = service(fixture)
        let deleted = try await trash.discard(path: "deleted.txt", repositoryDirectory: fixture.workspace.path)
        #expect(deleted.trashed == nil)
        #expect(try String(contentsOf: deleted.original, encoding: .utf8) == "committed\n")
        let added = try await trash.discard(path: "added.txt", repositoryDirectory: fixture.workspace.path)
        #expect(!FileManager.default.fileExists(atPath: added.original.path))
        #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
        try await trash.restore(added)
        try await trash.restore(deleted)
        #expect(!FileManager.default.fileExists(atPath: deleted.original.path))
        #expect(try String(contentsOf: added.original, encoding: .utf8) == "working\n")
        #expect(try await fixture.git(["ls-files", "--stage", "-z"]) == index)
    }

    @Test func renamedLiteralPathsAndUnrelatedStagingSurviveUndo() async throws {
        let fixture = try await Fixture()
        let old = "old file\n.txt", new = ":(glob)new[*].txt"
        try fixture.write(old, "committed\n")
        try fixture.write("other.txt", "before\n"); try await fixture.commit()
        try await fixture.git(["--literal-pathspecs", "mv", "--", old, new])
        try fixture.write(new, "working\n")
        let trash = service(fixture)
        let renamed = try await trash.discard(path: new, originalPath: old, repositoryDirectory: fixture.workspace.path)
        #expect(try String(contentsOf: fixture.workspace.appendingPathComponent(old), encoding: .utf8) == "committed\n")
        #expect(!FileManager.default.fileExists(atPath: renamed.original.path))
        #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
        try fixture.write("other.txt", "unrelated staged\n"); try await fixture.git(["add", "other.txt"])
        let unrelated = try await fixture.git(["ls-files", "--stage", "-z", "--", "other.txt"])
        try await trash.restore(renamed)
        #expect(!FileManager.default.fileExists(atPath: fixture.workspace.appendingPathComponent(old).path))
        #expect(try String(contentsOf: renamed.original, encoding: .utf8) == "working\n")
        #expect(try await fixture.git(["--literal-pathspecs", "show", ":" + new]) == Data("committed\n".utf8))
        #expect(try await fixture.git(["ls-files", "--stage", "-z", "--", "other.txt"]) == unrelated)
    }

    @Test func undoProtectsNewWorkingAndStagedChanges() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "committed\n"); try await fixture.commit()
        try fixture.write("file.txt", "discarded\n")
        let trash = service(fixture)
        let file = try await trash.discard(path: "file.txt", repositoryDirectory: fixture.workspace.path)
        try fixture.write("file.txt", "new work\n")
        await #expect(throws: (any Error).self) { try await trash.restore(file) }
        #expect(try String(contentsOf: file.original, encoding: .utf8) == "new work\n")
        try await fixture.git(["add", "file.txt"])
        try fixture.write("file.txt", "committed\n")
        await #expect(throws: (any Error).self) { try await trash.restore(file) }
        #expect(try await fixture.git(["show", ":file.txt"]) == Data("new work\n".utf8))
        #expect(try String(contentsOf: #require(file.trashed), encoding: .utf8) == "discarded\n")
    }

    @Test func aLockedIndexKeepsTheSavedVersionUndoable() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "committed\n"); try await fixture.commit()
        try fixture.write("file.txt", "staged\n"); try await fixture.git(["add", "file.txt"])
        try fixture.write("file.txt", "working\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"), fileDiscardService: service(fixture))
        try await store.openPath(fixture.workspace.path)
        let lock = fixture.root.appendingPathComponent("metadata/index.lock")
        try Data().write(to: lock)
        await store.discardFile(path: "file.txt", repositoryDirectory: fixture.workspace.path)
        #expect(store.fileActionError != nil && store.canUndoDiscard)
        try FileManager.default.removeItem(at: lock)
        await store.undoFileDiscard()
        #expect(store.fileActionError == nil && !store.canUndoDiscard)
        #expect(try String(contentsOf: fixture.workspace.appendingPathComponent("file.txt"), encoding: .utf8) == "working\n")
        #expect(try await fixture.git(["show", ":file.txt"]) == Data("staged\n".utf8))
    }

    @Test func directoriesMetadataAndEscapingPathsAreRejected() async throws {
        let fixture = try await Fixture()
        try fixture.write("folder/file.txt", "inside\n")
        let target = fixture.root.appendingPathComponent("outside.txt")
        try Data("kept\n".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: fixture.workspace.appendingPathComponent("escape"), withDestinationURL: fixture.root)
        let trash = service(fixture)
        for path in ["", "../outside.txt", target.path, ".git", "folder", "escape/outside.txt"] {
            await #expect(throws: (any Error).self) { try await trash.discard(path: path, repositoryDirectory: fixture.workspace.path) }
        }
        #expect(try String(contentsOf: target, encoding: .utf8) == "kept\n")
    }

    @Test func restorationKeepsReplacementsAndRejectsChangedParentSymlinks() async throws {
        let fixture = try await Fixture()
        try fixture.write("folder/file.txt", "original\n")
        let trash = service(fixture)
        let file = try await trash.discard(path: "folder/file.txt", repositoryDirectory: fixture.workspace.path)
        try fixture.write("folder/file.txt", "replacement\n")
        await #expect(throws: (any Error).self) { try await trash.restore(file) }
        #expect(try String(contentsOf: file.original, encoding: .utf8) == "replacement\n")
        #expect(try String(contentsOf: #require(file.trashed), encoding: .utf8) == "original\n")
        try FileManager.default.removeItem(at: file.original.deletingLastPathComponent())
        try await trash.restore(file)
        #expect(try String(contentsOf: file.original, encoding: .utf8) == "original\n")
        let again = try await trash.discard(path: "folder/file.txt", repositoryDirectory: fixture.workspace.path)
        try FileManager.default.removeItem(at: again.original.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: again.original.deletingLastPathComponent(), withDestinationURL: fixture.root)
        await #expect(throws: (any Error).self) { try await trash.restore(again) }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("file.txt").path))
        #expect(FileManager.default.fileExists(atPath: try #require(again.trashed).path))
    }

    @Test func undoHistorySurvivesRepositorySwitchesAndFailedRestoration() async throws {
        let first = try await Fixture(), second = try await Fixture()
        try first.write("one.txt", "one\n"); try second.write("two.txt", "two\n")
        let store = WorkspaceStore(dataDirectory: first.root.appendingPathComponent("Data"), fileDiscardService: service(first))
        try await store.openPath(first.workspace.path)
        await store.discardFile(path: "one.txt", repositoryDirectory: first.workspace.path)
        #expect(store.discardedFiles.count == 1 && store.undoDiscardTitle.contains("one.txt"))
        try await store.openPath(second.workspace.path)
        await store.discardFile(path: "two.txt", repositoryDirectory: second.workspace.path)
        #expect(store.discardedFiles.count == 2 && store.undoDiscardTitle.contains("two.txt"))
        await store.undoFileDiscard()
        #expect(try String(contentsOf: second.workspace.appendingPathComponent("two.txt"), encoding: .utf8) == "two\n")
        try first.write("one.txt", "replacement\n")
        await store.undoFileDiscard()
        #expect(store.fileActionError != nil && store.discardedFiles.count == 1)
        try FileManager.default.removeItem(at: first.workspace.appendingPathComponent("one.txt"))
        await store.undoFileDiscard()
        #expect(store.discardedFiles.isEmpty && store.fileActionError == nil && !store.fileActionInProgress)
        #expect(try String(contentsOf: first.workspace.appendingPathComponent("one.txt"), encoding: .utf8) == "one\n")
    }

    @Test func failedTrashLeavesTheFileAndHistoryUntouched() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "kept\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"), fileDiscardService: FileDiscardService(moveToTrash: { _ in throw ControlError("Trash unavailable") }))
        await store.discardFile(path: "file.txt", repositoryDirectory: fixture.workspace.path)
        #expect(store.discardedFiles.isEmpty && !store.fileActionInProgress && store.fileActionError != nil)
        #expect(try String(contentsOf: fixture.workspace.appendingPathComponent("file.txt"), encoding: .utf8) == "kept\n")
    }
}
