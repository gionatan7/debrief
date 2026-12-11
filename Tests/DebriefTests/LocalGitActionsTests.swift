import Foundation
import Testing
@testable import Debrief

struct LocalGitActionsTests {
    @Test func commitPreservesUnstagedBytesAndRejectsChangedSelection() async throws {
        let fixture = try await Fixture()
        try await fixture.git(["config", "commit.gpgsign", "false"])
        try await fixture.git(["config", "core.hooksPath", "/dev/null"])
        try fixture.write("partial.txt", "base\n")
        try await fixture.commit()
        try fixture.write("partial.txt", "staged\n")
        let unusualName = "new [literal]\nfile.txt"
        try fixture.write(unusualName, "added\n")
        try await GitService.setStaged(["partial.txt", unusualName], staged: true, in: fixture.repository())
        try fixture.write("partial.txt", "later change\n")
        let selection = try await GitService.commitSelection(in: fixture.repository())
        #expect(Set(selection.files.map(\.path)) == ["partial.txt", unusualName])
        try fixture.write("previously-hidden.txt", "other change\n")
        try await GitService.setStaged(["previously-hidden.txt"], staged: true, in: fixture.repository())
        await #expect(throws: (any Error).self) {
            try await GitService.commit(selection, message: CommitDraft(summary: "Should not commit"), in: fixture.repository())
        }
        try await GitService.setStaged(["previously-hidden.txt"], staged: false, in: fixture.repository())
        try await GitService.commit(selection, message: CommitDraft(summary: "Expected", body: "Full message"), in: fixture.repository())
        #expect(try await fixture.git(["show", "HEAD:partial.txt"]) == Data("staged\n".utf8))
        #expect(try String(contentsOf: fixture.workspace.appendingPathComponent("partial.txt"), encoding: .utf8) == "later change\n")
        #expect(try await fixture.repository().changes.map(\.path) == ["partial.txt", "previously-hidden.txt"])
    }

    @Test func initialUnstagePreservesWorkingFileAndCommitHonorsHooks() async throws {
        let fixture = try await Fixture()
        try await fixture.git(["config", "commit.gpgsign", "false"])
        try fixture.write("new.txt", "staged\n")
        try await GitService.setStaged(["new.txt"], staged: true, in: fixture.repository())
        try fixture.write("new.txt", "later\n")
        try await GitService.setStaged(["new.txt"], staged: false, in: fixture.repository())
        #expect(try await fixture.repository().changes.first?.isUntracked == true)
        #expect(try String(contentsOf: fixture.workspace.appendingPathComponent("new.txt"), encoding: .utf8) == "later\n")
        try await GitService.setStaged(["new.txt"], staged: true, in: fixture.repository())
        let hooks = fixture.root.appendingPathComponent("test-hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: false)
        let hook = hooks.appendingPathComponent("pre-commit")
        try Data("#!/bin/sh\necho 'test hook rejects commit' >&2\nexit 1\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        try await fixture.git(["config", "core.hooksPath", hooks.path])
        let selection = try await GitService.commitSelection(in: fixture.repository())
        await #expect(throws: RepositoryError.self) {
            try await GitService.commit(selection, message: CommitDraft(summary: "Initial"), in: fixture.repository())
        }
        #expect(try await fixture.repository().head == nil)
        try await fixture.git(["config", "core.hooksPath", "/dev/null"])
        try await GitService.commit(selection, message: CommitDraft(summary: "Initial"), in: fixture.repository())
        #expect(try await fixture.repository().head != nil)
    }

    @Test func commitRejectsIndexChangesMadeAfterPreflight() async throws {
        let fixture = try await Fixture()
        try fixture.write("reviewed.txt", "base\n")
        try await fixture.commit()
        let head = try await fixture.repository().head
        try fixture.write("reviewed.txt", "reviewed\n")
        try fixture.write("other.txt", "staged during commit\n")
        try await fixture.git(["add", "--", "reviewed.txt"])
        let hooks = fixture.root.appendingPathComponent("test hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: false)
        let hook = hooks.appendingPathComponent("pre-commit")
        try Data("#!/bin/sh\ngit add -- other.txt\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        try await fixture.git(["config", "core.hooksPath", hooks.path])
        let repository = try await fixture.repository()
        let selection = try await GitService.commitSelection(in: repository)

        await #expect(throws: RepositoryError.self) {
            try await GitService.commit(selection, message: CommitDraft(summary: "Reviewed only"), in: repository)
        }
        #expect(try await fixture.repository().head == head)
        #expect(try await fixture.git(["show", ":other.txt"]) == Data("staged during commit\n".utf8))
    }

    @Test func branchSwitchProtectsIgnoredFilesAndRecognizesSiblingWorktrees() async throws {
        let fixture = try await Fixture()
        try fixture.write(".gitignore", "local.txt\n")
        try fixture.write("tracked", "contents\n")
        try await fixture.commit()
        try await fixture.git(["branch", "same-tip"])
        try await fixture.git(["switch", "-c", "with-local"])
        try fixture.write("local.txt", "tracked by target\n")
        try await fixture.git(["add", "-f", "--", "local.txt"])
        try await fixture.git(["commit", "-m", "Track local.txt"])
        try await fixture.git(["switch", "main"])
        try fixture.write("local.txt", "ignored local contents\n")
        await #expect(throws: (any Error).self) {
            try await GitService.switchBranch("with-local", from: fixture.repository())
        }
        #expect(try String(contentsOf: fixture.workspace.appendingPathComponent("local.txt"), encoding: .utf8) == "ignored local contents\n")
        let before = try await fixture.repository()
        try await GitService.switchBranch("same-tip", from: before)
        let after = try await fixture.repository()
        #expect(after.branch == "same-tip" && after.head == before.head)
        let sibling = fixture.root.appendingPathComponent("sibling worktree")
        try await fixture.git(["worktree", "add", sibling.path, "main"])
        let branches = try await GitService.localBranches(in: after)
        #expect(branches.first(where: { $0.name == "main" })?.worktree == sibling.path)
        await #expect(throws: (any Error).self) { try await GitService.switchBranch("main", from: after) }
    }

    @Test func writePreflightRejectsRepointedWorktreeWithSameBranchAndTip() async throws {
        let fixture = try await Fixture()
        try fixture.write("file", "base\n")
        try await fixture.commit()
        let linked = fixture.root.appendingPathComponent("linked worktree")
        try await fixture.git(["worktree", "add", "-b", "linked", linked.path])
        let expected = try await GitService.status(Repository(name: "linked", directory: linked.path))
        let other = fixture.root.appendingPathComponent("other repository")
        try await fixture.git(["clone", "--branch", "linked", fixture.workspace.path, other.path])
        try Data("gitdir: \(other.path)/.git\n".utf8).write(to: linked.appendingPathComponent(".git"), options: .atomic)

        let current = try await GitService.status(expected)
        #expect(GitCheckout(current) == GitCheckout(expected))
        #expect(current.gitDirectory != expected.gitDirectory)
        await #expect(throws: (any Error).self) { try await GitService.currentCheckout(for: expected) }
    }

    @Test func undoKeepsIndexAndWorktreeAndChecksCheckoutIdentity() async throws {
        let fixture = try await Fixture()
        try fixture.write("file", "base\n")
        try await fixture.commit()
        let base = try await fixture.repository().head
        try fixture.write("file", "local commit\n")
        try await fixture.git(["add", "file"])
        try await fixture.git(["commit", "-m", "Undo this", "-m", "Detailed message"])
        let repository = try await fixture.repository()
        let commit = try #require(try await GitService.commitPage(in: repository, offset: 0).commits.first)
        try fixture.write("later", "later staged\n")
        try await fixture.git(["add", "later"])
        try fixture.write("file", "later unstaged\n")
        try await fixture.git(["switch", "-c", "same-tip"])
        await #expect(throws: (any Error).self) { try await GitService.undoLastCommit(commit, in: repository) }
        #expect(try await fixture.repository().head == commit.id)
        try await fixture.git(["switch", "main"])
        let draft = try await GitService.undoLastCommit(commit, in: repository)
        #expect(draft.summary == "Undo this" && draft.body == "Detailed message")
        #expect(try await fixture.repository().head == base)
        #expect(try await fixture.git(["show", ":file"]) == Data("local commit\n".utf8))
        #expect(try await fixture.git(["show", ":later"]) == Data("later staged\n".utf8))
        #expect(try String(contentsOf: fixture.workspace.appendingPathComponent("file"), encoding: .utf8) == "later unstaged\n")
    }

    @Test func undoChecksSeparatePushDestinationAndPublishedAncestors() async throws {
        let fixture = try await Fixture()
        try fixture.write("file", "base\n")
        try await fixture.commit()
        let origin = fixture.root.appendingPathComponent("origin")
        let push = fixture.root.appendingPathComponent("push")
        try await fixture.git(["clone", "--bare", fixture.workspace.path, origin.path])
        try await fixture.git(["clone", "--bare", fixture.workspace.path, push.path])
        try await fixture.git(["remote", "add", "origin", origin.path])
        try await fixture.git(["remote", "set-url", "--push", "origin", push.path])
        try fixture.write("file", "candidate\n")
        try await fixture.commit()
        let repository = try await fixture.repository()
        let candidate = try #require(try await GitService.commitPage(in: repository, offset: 0).commits.first)
        try await fixture.git(["switch", "-c", "descendant"])
        try fixture.write("second", "descendant\n")
        try await fixture.commit()
        try await fixture.git(["push", push.path, "descendant:refs/heads/published"])
        try await fixture.git(["switch", "main"])
        await #expect(throws: (any Error).self) { try await GitService.undoLastCommit(candidate, in: repository) }
        #expect(try await fixture.repository().head == candidate.id)
        try await fixture.git(["push", push.path, ":refs/heads/published"])
        try await fixture.git(["remote", "set-url", "--push", "origin", fixture.root.appendingPathComponent("absent").path])
        await #expect(throws: (any Error).self) { try await GitService.undoLastCommit(candidate, in: repository) }
        #expect(try await fixture.repository().head == candidate.id)
        try await fixture.git(["remote", "set-url", "--push", "origin", push.path])
        _ = try await GitService.undoLastCommit(candidate, in: repository)
        #expect(try await fixture.repository().head == candidate.firstParent)
    }
}
