import Foundation
import DebriefControl

enum RepositorySyncAction: String, CaseIterable, Encodable, Sendable {
    case fetch, pull, push
    var title: String { switch self { case .fetch: "Fetch"; case .pull: "Pull"; case .push: "Push" } }
    var symbol: String { switch self { case .fetch: "arrow.triangle.2.circlepath"; case .pull: "arrow.down"; case .push: "arrow.up" } }
    var progress: String { switch self { case .fetch: "Fetching…"; case .pull: "Pulling…"; case .push: "Pushing…" } }
}

struct RepositorySyncState: Equatable, Encodable, Sendable {
    let repositoryID: String
    let branch: String
    let head: String?
    let remote: String?
    let remoteBranch: String?
    let ahead: Int
    let behind: Int
    let isDetached: Bool
    let hasChanges: Bool
    let hasConflicts: Bool

    var primaryAction: RepositorySyncAction {
        if remoteBranch != nil, behind > 0 { return .pull }
        if !isDetached, head != nil, remoteBranch == nil || ahead > 0 { return .push }
        return .fetch
    }

    func title(for action: RepositorySyncAction) -> String {
        let title = action == .push && remoteBranch == nil ? "Publish branch" : action.title + " " + (remote ?? "remote")
        let count = action == .pull ? behind : action == .push ? ahead : 0
        return title + (count > 0 ? " (\(count))" : "")
    }

    func unavailableReason(for action: RepositorySyncAction) -> String? {
        if remote == nil { return "This repository has no remote." }
        if action == .fetch { return nil }
        if isDetached { return "Check out a branch before pulling or pushing." }
        if head == nil { return "Create a commit before publishing this branch." }
        if hasConflicts { return "Resolve the repository's conflicts first." }
        if action == .pull {
            if remoteBranch == nil { return "This branch has no upstream. Publish it first." }
            if hasChanges { return "Commit or stash your changes before pulling." }
        }
        if action == .push && remoteBranch != nil && behind > 0 { return "Pull the incoming commits before pushing." }
        return nil
    }
}

extension GitService {
    /// Reads local tracking metadata only. Opening or refreshing a view never contacts a remote.
    static func syncState(in repository: Repository) async throws -> RepositorySyncState {
        let remotes = try await checked(repository.directory, ["remote"])
        let names = String(decoding: remotes, as: UTF8.self).split(separator: "\n").map(String.init)
        var remote: String?
        var remoteBranch: String?
        if !repository.isDetached, repository.head != nil {
            let tracking = try await checked(repository.directory, ["for-each-ref", "--format=%(upstream:remotename)%00%(upstream:remoteref)", "refs/heads/" + repository.branch])
            let fields = String(decoding: tracking, as: UTF8.self).trimmingCharacters(in: .newlines).split(separator: "\0", omittingEmptySubsequences: false)
            if fields.count == 2, names.contains(String(fields[0])), fields[1].hasPrefix("refs/heads/") {
                remote = String(fields[0]); remoteBranch = String(fields[1])
            }
        }
        if remote == nil { remote = names.contains("origin") ? "origin" : names.sorted().first }
        return RepositorySyncState(repositoryID: repository.id, branch: repository.branch, head: repository.head, remote: remote,
                                   remoteBranch: remoteBranch, ahead: repository.ahead, behind: repository.behind,
                                   isDetached: repository.isDetached, hasChanges: !repository.changes.isEmpty,
                                   hasConflicts: repository.changes.contains(where: \.isConflicted))
    }

    /// Performs one explicit remote operation. Pulls fast-forward when possible and merge when needed.
    static func synchronize(_ action: RepositorySyncAction, in repository: Repository, expected: RepositorySyncState) async throws -> RepositorySyncState {
        let current = try await status(repository)
        let state = try await syncState(in: current)
        guard state.repositoryID == expected.repositoryID, state.remote == expected.remote,
              state.remoteBranch == expected.remoteBranch,
              action == .fetch || (state.branch == expected.branch && state.head == expected.head) else {
            throw ControlError("The branch or remote changed. Refresh and try again.")
        }
        if let reason = state.unavailableReason(for: action) { throw ControlError(reason) }
        guard let remote = state.remote else { throw ControlError("This repository has no remote.") }
        let arguments: [String]
        switch action {
        case .fetch:
            arguments = ["fetch", "--no-recurse-submodules", "--", remote]
        case .pull:
            guard let branch = state.remoteBranch else { throw ControlError("This branch has no upstream.") }
            arguments = ["-c", "merge.autostash=false", "pull", "--ff", "--no-rebase", "--no-squash", "--no-edit",
                         "--no-autostash", "--no-recurse-submodules", "--", remote, branch]
        case .push:
            let destination = state.remoteBranch ?? "refs/heads/" + state.branch
            arguments = ["push", "--porcelain", "--no-force", "--no-follow-tags", "--recurse-submodules=no"]
                + (state.remoteBranch == nil ? ["--set-upstream"] : []) + ["--", remote, "refs/heads/" + state.branch + ":" + destination]
        }
        let output = try await command(repository.directory, arguments)
        guard output.status == 0 else {
            if action == .pull, let interrupted = try? await status(repository),
               interrupted.changes.contains(where: \.isConflicted) {
                throw ControlError("Pull stopped at a merge conflict. Resolve and stage the conflicting files, then run git merge --continue. To cancel the merge, run git merge --abort.")
            }
            let message = String(decoding: output.error.isEmpty ? output.data : output.error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RepositoryError(message: String((message.isEmpty ? "Git \(action.rawValue) failed." : message).prefix(4096)))
        }
        return try await syncState(in: status(repository))
    }
}

extension WorkspaceStore {
    var repositorySyncConfigurationStamps: [FileMetadataStamp?] {
        guard let repository else { return [] }
        return [FileMetadataStamp(repository.gitCommonDirectory + "/config"),
                FileMetadataStamp(repository.gitDirectory + "/config.worktree")]
    }

    func loadRepositorySyncState(force: Bool = false) async {
        let request = UUID()
        repositorySyncRequest = request
        guard let repository else { repositorySyncState = nil; repositorySyncStatusError = nil; return }
        let configuration = repositorySyncConfigurationStamps
        if configuration != syncConfigurationStamps {
            syncRemoteCache.removeAll()
            syncConfigurationStamps = configuration
        }
        let cacheKey = "\(repository.id)\0\(repository.branch)\0\(repository.upstream ?? "")"
        if !force, let cached = syncRemoteCache[cacheKey] {
            repositorySyncState = RepositorySyncState(
                repositoryID: repository.id, branch: repository.branch, head: repository.head,
                remote: cached.remote, remoteBranch: cached.remoteBranch,
                ahead: repository.ahead, behind: repository.behind,
                isDetached: repository.isDetached, hasChanges: !repository.changes.isEmpty,
                hasConflicts: repository.changes.contains(where: \.isConflicted)
            )
            repositorySyncStatusError = nil
            return
        }
        do {
            let state = try await GitService.syncState(in: repository)
            guard repositorySyncRequest == request, selectedRepositoryID == repository.id else { return }
            syncRemoteCache[cacheKey] = (state.remote, state.remoteBranch)
            repositorySyncState = state
            repositorySyncStatusError = nil
        } catch is CancellationError { }
        catch {
            guard repositorySyncRequest == request, selectedRepositoryID == repository.id else { return }
            repositorySyncState = nil
            repositorySyncStatusError = error.localizedDescription
        }
    }

    @discardableResult func synchronizeRepository(_ action: RepositorySyncAction, repository target: Repository? = nil) async throws -> RepositorySyncState {
        guard syncingRepositoryID == nil else { throw ControlError("A Git remote operation is already in progress.") }
        guard !fileActionInProgress else { throw ControlError("A file operation is already in progress.") }
        guard let repository = target ?? repository else { throw ControlError("Select a repository first.") }
        let expected = repositorySyncState.flatMap { $0.repositoryID == repository.id ? $0 : nil }
        syncingRepositoryID = repository.id
        syncAction = action
        defer { syncingRepositoryID = nil; syncAction = nil }
        do {
            syncRemoteCache.removeAll()
            let state: RepositorySyncState
            if let expected { state = expected }
            else { state = try await GitService.syncState(in: GitService.status(repository)) }
            let updated = try await GitService.synchronize(action, in: repository, expected: state)
            if selectedRepositoryID == repository.id {
                repositorySyncState = updated
                await refresh()
            }
            return updated
        } catch {
            if selectedRepositoryID == repository.id {
                await refresh()
                await loadRepositorySyncState(force: true)
                if action == .pull, selectedRepositoryID == repository.id, repositorySyncState?.hasConflicts == true, !browsingProjects {
                    await selectComparison(.combined)
                }
            }
            throw error
        }
    }
}
