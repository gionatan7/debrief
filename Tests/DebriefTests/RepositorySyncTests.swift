import Foundation
import Testing
import DebriefControl
@testable import Debrief

@Suite(.serialized) struct RepositorySyncTests {
    @Test func trackingMetadataAndUnavailableActions() throws {
        let parsed = GitParsing.status(Data("# branch.oid abc\0# branch.head main\0# branch.upstream origin/main\0# branch.ab +2 -3\0".utf8), repository: Repository(name: "Test", directory: "/example"))
        #expect(parsed.upstream == "origin/main" && parsed.ahead == 2 && parsed.behind == 3)
        let state = RepositorySyncState(repositoryID: parsed.id, branch: parsed.branch, head: parsed.head, remote: "origin", remoteBranch: "refs/heads/main", ahead: parsed.ahead, behind: parsed.behind, isDetached: false, hasChanges: false, hasConflicts: false)
        #expect(state.primaryAction == .pull && state.title(for: .pull) == "Pull origin (3)")
        #expect(state.unavailableReason(for: .pull) == nil && state.unavailableReason(for: .push) != nil)
        #expect(state.unavailableReason(for: .fetch) == nil)
        let detached = GitParsing.status(Data("# branch.oid abc\0# branch.head (detached)\0".utf8), repository: parsed)
        #expect(detached.isDetached && detached.upstream == nil && detached.ahead == 0 && detached.behind == 0)
        #expect(try CLIArguments.parse(["sync", "fetch"]).operation == "sync.fetch")
    }

    @Test func fetchPullPushAndPublishUseOnlyTheSelectedBranch() async throws {
        let local = try await Fixture(), peer = try await Fixture()
        let noRemote = try await GitService.syncState(in: peer.repository())
        #expect(noRemote.remote == nil && noRemote.unavailableReason(for: .fetch) != nil)
        try local.write("file.txt", "initial\n"); try await local.commit()
        let remote = local.root.appendingPathComponent("remote.git")
        let cloned = try await CommandRunner.run("/usr/bin/git", ["clone", "--bare", local.workspace.path, remote.path])
        #expect(cloned.status == 0)
        for fixture in [local, peer] {
            try await fixture.git(["remote", "add", "origin", remote.path])
            try await fixture.git(["fetch", "origin"])
        }
        try await local.git(["branch", "--set-upstream-to=origin/main"])
        try await peer.git(["checkout", "-B", "main", "origin/main"])
        try peer.write("incoming.txt", "remote commit\n"); try await peer.commit()
        try await peer.git(["push", "origin", "main"])
        var state = try await GitService.syncState(in: local.repository())
        #expect(state.primaryAction == .fetch && state.behind == 0)
        state = try await GitService.synchronize(.fetch, in: local.repository(), expected: state)
        #expect(state.primaryAction == .pull && state.behind == 1)
        state = try await GitService.synchronize(.pull, in: local.repository(), expected: state)
        #expect(state.behind == 0 && FileManager.default.fileExists(atPath: local.workspace.appendingPathComponent("incoming.txt").path))
        try local.write("outgoing.txt", "local commit\n"); try await local.commit()
        state = try await GitService.syncState(in: local.repository())
        #expect(state.primaryAction == .push && state.ahead == 1)
        state = try await GitService.synchronize(.push, in: local.repository(), expected: state)
        #expect(state.ahead == 0 && state.primaryAction == .fetch)
        try await local.git(["checkout", "-b", "feature"])
        state = try await GitService.syncState(in: local.repository())
        #expect(state.remoteBranch == nil && state.title(for: .push) == "Publish branch")
        state = try await GitService.synchronize(.push, in: local.repository(), expected: state)
        #expect(state.remoteBranch == "refs/heads/feature")
        try await local.git(["checkout", "--detach"])
        state = try await GitService.syncState(in: local.repository())
        #expect(state.primaryAction == .fetch && state.unavailableReason(for: .push) != nil)
    }

    @Test func divergentPullMergesAndOffersPushWhileProtectingDirtyAndStaleCheckouts() async throws {
        let (local, peer) = try await trackedPair()
        try await local.git(["config", "pull.ff", "only"])
        try await local.git(["config", "pull.rebase", "true"])
        try peer.write("remote.txt", "incoming\n"); try await peer.commit(); try await peer.git(["push", "origin", "main"])
        let incoming = try #require(try await peer.repository().head)
        var state = try await GitService.syncState(in: local.repository())
        state = try await GitService.synchronize(.fetch, in: local.repository(), expected: state)
        try local.write("file.txt", "uncommitted\n")
        state = try await GitService.syncState(in: local.repository())
        await #expect(throws: (any Error).self) { try await GitService.synchronize(.pull, in: local.repository(), expected: state) }
        #expect(try String(contentsOf: local.workspace.appendingPathComponent("file.txt"), encoding: .utf8) == "uncommitted\n")
        try await local.commit()
        try local.write("local.txt", "outgoing\n"); try await local.commit()
        state = try await GitService.syncState(in: local.repository())
        #expect(state.ahead == 2 && state.behind == 1 && state.primaryAction == .pull)
        let head = try #require(state.head)
        await #expect(throws: (any Error).self) { try await GitService.synchronize(.push, in: local.repository(), expected: state) }
        #expect(try await local.repository().head == head)

        state = try await GitService.synchronize(.pull, in: local.repository(), expected: state)
        let parents = String(decoding: try await local.git(["show", "-s", "--format=%P", "HEAD"]), as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).map(String.init)
        #expect(parents == [head, incoming])
        #expect(state.ahead == 3 && state.behind == 0 && state.primaryAction == .push)
        #expect(state.title(for: .push) == "Push origin (3)")
        #expect(String(decoding: try await local.git(["ls-remote", "origin", "refs/heads/main"]), as: UTF8.self).hasPrefix(incoming))
        state = try await GitService.synchronize(.push, in: local.repository(), expected: state)
        #expect(state.ahead == 0 && state.behind == 0 && state.primaryAction == .fetch)
        try await local.git(["checkout", "-b", "other"])
        await #expect(throws: (any Error).self) { try await GitService.synchronize(.push, in: local.repository(), expected: state) }
    }

    @Test func conflictingPullLeavesTheMergeForResolutionAndBlocksPush() async throws {
        let (local, peer) = try await trackedPair()
        try local.write("file.txt", "local\n"); try await local.commit()
        try peer.write("file.txt", "incoming\n"); try await peer.commit(); try await peer.git(["push", "origin", "main"])
        var state = try await GitService.syncState(in: local.repository())
        state = try await GitService.synchronize(.fetch, in: local.repository(), expected: state)
        let outgoing = state.head
        let error = await #expect(throws: ControlError.self) {
            try await GitService.synchronize(.pull, in: local.repository(), expected: state)
        }
        #expect(error?.localizedDescription.contains("Pull stopped at a merge conflict") == true)
        let conflicted = try await local.repository()
        #expect(conflicted.head == outgoing)
        #expect(conflicted.changes.first(where: { $0.path == "file.txt" })?.isConflicted == true)
        #expect(FileManager.default.fileExists(atPath: conflicted.gitDirectory + "/MERGE_HEAD"))
        state = try await GitService.syncState(in: conflicted)
        #expect(state.unavailableReason(for: .push) == "Resolve the repository's conflicts first.")
        try await local.git(["merge", "--abort"])
        #expect(try String(contentsOf: local.workspace.appendingPathComponent("file.txt"), encoding: .utf8) == "local\n")
    }

    private func trackedPair() async throws -> (Fixture, Fixture) {
        let local = try await Fixture(), peer = try await Fixture()
        try local.write("file.txt", "initial\n"); try await local.commit()
        let remote = local.root.appendingPathComponent("remote.git")
        try await local.git(["clone", "--bare", local.workspace.path, remote.path])
        for fixture in [local, peer] {
            try await fixture.git(["remote", "add", "origin", remote.path]); try await fixture.git(["fetch", "origin"])
        }
        try await local.git(["config", "commit.gpgsign", "false"])
        try await local.git(["config", "core.hooksPath", "/dev/null"])
        try await local.git(["branch", "--set-upstream-to=origin/main"])
        try await peer.git(["checkout", "-B", "main", "origin/main"])
        return (local, peer)
    }
}
