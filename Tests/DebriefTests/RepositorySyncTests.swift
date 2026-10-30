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
        #expect(state.unavailableReason(for: .pull) != nil && state.unavailableReason(for: .push) != nil)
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

    @Test func dirtyDivergedAndStaleBranchesArePreserved() async throws {
        let local = try await Fixture(), peer = try await Fixture()
        try local.write("file.txt", "initial\n"); try await local.commit()
        let remote = local.root.appendingPathComponent("remote.git")
        let cloned = try await CommandRunner.run("/usr/bin/git", ["clone", "--bare", local.workspace.path, remote.path])
        #expect(cloned.status == 0)
        for fixture in [local, peer] {
            try await fixture.git(["remote", "add", "origin", remote.path]); try await fixture.git(["fetch", "origin"])
        }
        try await local.git(["branch", "--set-upstream-to=origin/main"])
        try await peer.git(["checkout", "-B", "main", "origin/main"])
        try peer.write("remote.txt", "incoming\n"); try await peer.commit(); try await peer.git(["push", "origin", "main"])
        var state = try await GitService.syncState(in: local.repository())
        state = try await GitService.synchronize(.fetch, in: local.repository(), expected: state)
        try local.write("file.txt", "uncommitted\n")
        state = try await GitService.syncState(in: local.repository())
        await #expect(throws: (any Error).self) { try await GitService.synchronize(.pull, in: local.repository(), expected: state) }
        #expect(try String(contentsOf: local.workspace.appendingPathComponent("file.txt"), encoding: .utf8) == "uncommitted\n")
        try await local.commit()
        state = try await GitService.syncState(in: local.repository())
        #expect(state.ahead == 1 && state.behind == 1)
        let head = state.head
        await #expect(throws: (any Error).self) { try await GitService.synchronize(.pull, in: local.repository(), expected: state) }
        await #expect(throws: (any Error).self) { try await GitService.synchronize(.push, in: local.repository(), expected: state) }
        #expect(try await local.repository().head == head)
        try await local.git(["checkout", "-b", "other"])
        await #expect(throws: (any Error).self) { try await GitService.synchronize(.push, in: local.repository(), expected: state) }
    }
}
