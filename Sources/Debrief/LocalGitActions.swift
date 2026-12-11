import Foundation
import DebriefControl

struct GitCheckout: Equatable, Hashable, Sendable {
    let directory: String
    let branch: String
    let head: String?
    let isDetached: Bool

    init(_ repository: Repository) {
        directory = repository.directory
        branch = repository.branch
        head = repository.head
        isDetached = repository.isDetached
    }

    var draftKey: String { directory + "\0" + branch }
}

struct LocalBranch: Identifiable, Sendable {
    let name: String
    let worktree: String?
    var id: String { name }
}

struct CommitSelection: Identifiable, Sendable {
    let id = UUID()
    let checkout: GitCheckout
    let files: [ChangedFile]
    fileprivate let tree: String
}

struct CommitDraft {
    var summary = ""
    var body = ""
}

struct UndoCommitRequest {
    let repository: Repository
    let commit: GitCommit
}

extension GitService {
    static func localBranches(in repository: Repository) async throws -> [LocalBranch] {
        let output = try await checked(repository.directory, [
            "for-each-ref", "--sort=refname", "--format=%(refname:strip=2)", "refs/heads/"
        ])
        let worktrees = try await catalogEntry(at: repository.directory).worktrees
        var directories: [String: String] = [:]
        for worktree in worktrees {
            directories[worktree.branch] = worktree.directory
        }
        return String(decoding: output, as: UTF8.self).split(separator: "\n").map {
            LocalBranch(name: String($0), worktree: directories[String($0)])
        }
    }

    static func switchBranch(_ branch: String, from repository: Repository) async throws {
        let current = try await currentCheckout(for: repository)
        try ensureIdle(current)
        guard let target = try await localBranches(in: current).first(where: { $0.name == branch }) else {
            throw ControlError("That local branch no longer exists.")
        }
        if let worktree = target.worktree, worktree != current.directory {
            throw ControlError("That branch is already checked out in \(worktree).")
        }
        _ = try await checked(current.directory, ["switch", "--no-guess", "--no-overwrite-ignore",
                                                  "--no-recurse-submodules", "--", target.name])
    }

    static func setStaged(_ paths: Set<String>, staged: Bool, in repository: Repository) async throws {
        let current = try await currentCheckout(for: repository)
        try ensureIdle(current)
        let candidates = current.changes.filter { file in
            !file.isConflicted && (staged ? file.worktreeStatus != "." : file.indexStatus != "." && !file.isUntracked)
        }
        let selected = candidates.filter { paths.contains($0.path) }
        guard !selected.isEmpty, selected.count == paths.count else {
            throw ControlError("The selected changes moved. Refresh and try again.")
        }
        let operands = Set(selected.flatMap { file in
            let status = staged ? file.worktreeStatus : file.indexStatus
            if status == "R", let original = file.originalPath { return [file.path, original] }
            return [file.path]
        })
        let unselected = Set(candidates.lazy.map(\.path)).subtracting(operands)
        for (paths, otherPaths) in [(operands, unselected), (unselected, operands)] {
            for path in paths {
                var parent = (path as NSString).deletingLastPathComponent
                while !parent.isEmpty {
                    if otherPaths.contains(parent) {
                        throw ControlError("This file and its replacement folder must be staged or unstaged together.")
                    }
                    parent = (parent as NSString).deletingLastPathComponent
                }
            }
        }
        let input = Data((operands.sorted().joined(separator: "\0") + "\0").utf8)
        let pathspecs = ["--pathspec-from-file=-", "--pathspec-file-nul"]
        if staged {
            _ = try await checked(current.directory, ["add", "-A"] + pathspecs, input: input)
        } else if current.head != nil {
            _ = try await checked(current.directory, ["restore", "--staged"] + pathspecs, input: input)
        } else {
            _ = try await checked(current.directory, ["update-index", "--force-remove", "-z", "--stdin"], input: input)
        }
    }

    static func commitSelection(in repository: Repository) async throws -> CommitSelection {
        let current = try await currentCheckout(for: repository)
        try ensureIdle(current)
        guard !current.isDetached else { throw ControlError("Switch to a branch before committing.") }
        let tree = try await stagedTree(in: current.directory)
        let base: String
        if let head = current.head {
            base = head
        } else {
            base = String(decoding: try await checked(current.directory, ["hash-object", "-t", "tree", "--stdin"], input: Data()), as: UTF8.self)
                .trimmingCharacters(in: .newlines)
        }
        let files = GitParsing.changedPaths(try await checked(current.directory, [
            "diff", "--name-status", "-z", "--no-ext-diff", "--no-textconv", "-M", base, tree, "--"
        ])).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        guard !files.isEmpty else { throw ControlError("Stage files before committing.") }
        return CommitSelection(checkout: GitCheckout(current), files: files, tree: tree)
    }

    static func commit(_ selection: CommitSelection, message: CommitDraft, in repository: Repository) async throws {
        let summary = message.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty, !summary.contains(where: \.isNewline), !summary.contains("\0"), !body.contains("\0") else {
            throw ControlError("Enter a one-line commit summary and a valid message.")
        }
        let current = try await currentCheckout(for: repository)
        try ensureIdle(current)
        guard GitCheckout(current) == selection.checkout,
              try await stagedTree(in: current.directory) == selection.tree else {
            throw ControlError("The branch or staged contents changed. Reopen the commit to review the new selection.")
        }
        var arguments = ["commit", "--message", summary]
        if !body.isEmpty { arguments += ["--message", body] }
        try await commitReviewedTree(selection, in: current, arguments: arguments)
    }

    static func undoLastCommit(_ commit: GitCommit, in repository: Repository) async throws -> CommitDraft {
        let current = try await currentCheckout(for: repository)
        try ensureIdle(current)
        guard !current.isDetached, current.head == commit.id, commit.parents.count == 1, let parent = commit.parents.first else {
            throw ControlError("Undo is available for the latest ordinary commit on the current branch.")
        }
        try await ensureUnpublished(commit.id, in: current)
        let rawMessage = try await checked(current.directory, ["show", "-s", "--no-notes", "--no-show-signature",
                                                               "--encoding=UTF-8", "--format=%B", commit.id, "--"])
        let message = String(decoding: rawMessage, as: UTF8.self).trimmingCharacters(in: .newlines)
        let lines = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let draft = CommitDraft(summary: lines.first.map(String.init) ?? commit.subject,
                                body: lines.dropFirst().first.map { $0.trimmingCharacters(in: .newlines) } ?? "")
        let latest = try await currentCheckout(for: current)
        try ensureIdle(latest)
        // Name the branch explicitly so a concurrent same-tip checkout can never rewind another branch.
        _ = try await checked(latest.directory, ["update-ref", "-m", "Debrief: undo last commit",
                                                 "refs/heads/" + latest.branch, parent, commit.id])
        return draft
    }

    static func currentCheckout(for expected: Repository) async throws -> Repository {
        let current = try await status(expected)
        let directories = try await gitPaths(for: expected.directory)
        guard GitCheckout(current) == GitCheckout(expected),
              directories.gitDirectory == current.gitDirectory, directories.commonDirectory == current.gitCommonDirectory,
              expected.gitDirectory.isEmpty || current.gitDirectory == expected.gitDirectory,
              expected.gitCommonDirectory.isEmpty || current.gitCommonDirectory == expected.gitCommonDirectory else {
            throw ControlError("The checkout changed. Refresh and try again.")
        }
        return current
    }

    private static func ensureIdle(_ repository: Repository) throws {
        let workInProgress = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer", "BISECT_START"]
        guard !repository.changes.contains(where: \.isConflicted),
              !workInProgress.contains(where: { FileManager.default.fileExists(atPath: repository.gitDirectory + "/" + $0) }) else {
            throw ControlError("Finish the Git operation or resolve conflicts first.")
        }
    }

    private static func stagedTree(in directory: String) async throws -> String {
        String(decoding: try await checked(directory, ["write-tree"]), as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    /// Validate the commit at the point where Git has locked the refs, with its normal signing and commit hooks.
    private static func commitReviewedTree(_ selection: CommitSelection, in repository: Repository, arguments: [String]) async throws {
        let directory = repository.directory
        let enabled = try await command(directory, ["config", "--type=bool", "--get", "hook.reference-transaction.enabled"])
        if enabled.status == 0 && enabled.text.trimmingCharacters(in: .newlines) == "false" {
            throw ControlError("Git has disabled reference transaction hooks. Commit in Git or enable them to commit in Debrief.")
        }
        let path = try await checked(directory, ["rev-parse", "--path-format=absolute", "--git-path", "hooks"])
        let originalHooks = URL(fileURLWithPath: String(decoding: path, as: UTF8.self).trimmingCharacters(in: .newlines))
        let hookName = "reference-transaction"
        let temporaryHooks = FileManager.default.temporaryDirectory.appendingPathComponent("DebriefCommit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporaryHooks, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporaryHooks) }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: originalHooks.path, isDirectory: &isDirectory), isDirectory.boolValue {
            for name in try FileManager.default.contentsOfDirectory(atPath: originalHooks.path) where name != hookName {
                try FileManager.default.createSymbolicLink(at: temporaryHooks.appendingPathComponent(name),
                                                           withDestinationURL: originalHooks.appendingPathComponent(name))
            }
        }

        func shellLiteral(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let target = shellLiteral("refs/heads/" + selection.checkout.branch)
        let git = shellLiteral(resolvedExecutable)
        let expectedHead = shellLiteral(selection.checkout.head ?? String(repeating: "0", count: selection.tree.count))
        let expectedTree = shellLiteral(selection.tree)
        let originalHook = shellLiteral(originalHooks.appendingPathComponent(hookName).path)
        // The prepared phase lists the resolved branch while Git owns the reference locks.
        // Forward the unmodified transaction to any existing hook.
        let script = """
        #!/bin/sh
        original=\(originalHook)
        if [ "$1" != prepared ]; then
            if [ -x "$original" ]; then exec "$original" "$@"; fi
            exit 0
        fi
        transaction=$(/bin/cat)
        reject() {
            printf '%s\\n' 'The branch or staged contents changed. Reopen the commit to review the new selection.' >&2
            exit 1
        }
        while IFS=' ' read -r old new ref; do
            case "$ref" in
                HEAD|refs/heads/*)
                    [ "$ref" = \(target) ] || { [ "$ref" = HEAD ] && [ "$(\(git) symbolic-ref -q HEAD)" = \(target) ]; } || reject
                    [ "$old" = \(expectedHead) ] || reject
                    [ "$(\(git) rev-parse --verify "$new^{tree}")" = \(expectedTree) ] || reject
                    ;;
            esac
        done <<DEBRIEF_TRANSACTION
        $transaction
        DEBRIEF_TRANSACTION
        if [ -x "$original" ]; then
            printf '%s\\n' "$transaction" | "$original" "$@"
        fi
        """
        let hook = temporaryHooks.appendingPathComponent(hookName)
        try Data(script.utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        _ = try await checked(directory, ["--git-dir=" + repository.gitDirectory, "--work-tree=" + directory,
                                          "-c", "hook.reference-transaction.enabled=true",
                                          "-c", "core.hooksPath=" + temporaryHooks.path] + arguments)
    }

    private static func ensureUnpublished(_ oid: String, in repository: Repository) async throws {
        let directory = repository.directory
        let remotes = String(decoding: try await checked(directory, ["remote"]), as: UTF8.self).split(separator: "\n")
        guard !remotes.isEmpty else { return }
        let shallow = try await checked(directory, ["rev-parse", "--is-shallow-repository"])
        let partial = try await command(directory, ["config", "--get", "extensions.partialClone"])
        let promisors = try await command(directory, ["config", "--type=bool", "--get-regexp", "^remote\\..*\\.promisor$"])
        guard String(decoding: shallow, as: UTF8.self).trimmingCharacters(in: .newlines) == "false",
              partial.status == 1, [0, 1].contains(promisors.status),
              !promisors.text.split(separator: "\n").contains(where: { $0.hasSuffix(" true") }) else {
            throw ControlError("Remote history cannot be verified from a shallow or partial checkout.")
        }
        let known = try await checked(directory, ["--no-replace-objects", "for-each-ref", "--contains", oid, "--count=1", "refs/remotes/"])
        guard known.isEmpty else { throw ControlError("The commit is already recorded on a remote branch.") }
        var endpoints: [String: Set<String>] = [:]
        for remote in remotes {
            let specs = try await command(directory, ["config", "--get-all", "remote.\(remote).push"])
            guard [0, 1].contains(specs.status) else { throw ControlError("The remote push configuration could not be verified.") }
            var destinations = specs.text.split(separator: "\n").compactMap { spec -> String? in
                guard let separator = spec.lastIndex(of: ":") else { return nil }
                let destination = spec[spec.index(after: separator)...]
                return destination.hasPrefix("refs/") ? String(destination) : nil
            }
            let mirror = try await command(directory, ["config", "--type=bool", "--get", "remote.\(remote).mirror"])
            guard [0, 1].contains(mirror.status) else { throw ControlError("The remote push configuration could not be verified.") }
            if mirror.text.trimmingCharacters(in: .newlines) == "true" { destinations.append("refs/*") }
            for kind in [[], ["--push"]] {
                let urls = try await checked(directory, ["remote", "get-url", "--all"] + kind + [String(remote)])
                for url in String(decoding: urls, as: UTF8.self).split(separator: "\n") {
                    endpoints[String(url), default: []].formUnion(destinations)
                }
            }
        }
        var tips: Set<String> = []
        for (endpoint, destinations) in endpoints.sorted(by: { $0.key < $1.key }) {
            let patterns = ["refs/heads/*", "refs/tags/*"] + destinations.sorted()
            let output = try await withThrowingTaskGroup(of: CommandOutput.self) { group in
                group.addTask {
                    try await command(directory, ["-c", "protocol.allow=never", "-c", "protocol.file.allow=always",
                        "-c", "protocol.http.allow=always", "-c", "protocol.https.allow=always", "-c", "protocol.ssh.allow=always",
                        "-c", "protocol.git.allow=always", "-c", "protocol.ext.allow=never",
                        "ls-remote", "--refs", "--", endpoint] + patterns, maximumOutputSize: 4 * 1024 * 1024)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(15))
                    throw ControlError("A remote took too long to respond. Undo is unavailable.")
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw CancellationError() }
                return first
            }
            guard output.status == 0, !output.truncated else {
                throw ControlError("A configured remote could not be verified. Undo is unavailable.")
            }
            for line in output.text.split(separator: "\n") {
                let fields = line.split(separator: "\t", maxSplits: 1)
                guard fields.count == 2, fields[0].utf8.count == oid.utf8.count,
                      fields[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw ControlError("A remote returned invalid references. Undo is unavailable.")
                }
                tips.insert(String(fields[0]))
            }
        }
        guard !tips.contains(oid) else { throw ControlError("The commit is already published on a configured remote.") }
        if tips.isEmpty { return }
        // Unknown tips make reachability inconclusive. The check never downloads objects or updates tracking refs.
        let input = Data((tips.sorted().joined(separator: "\n") + "\n").utf8)
        let descendants = try await command(directory, ["--no-replace-objects", "rev-list",
            "--ancestry-path", "--max-count=1", "^" + oid, "--stdin"], input: input, maximumOutputSize: 1024)
        guard descendants.status == 0, !descendants.truncated else {
            throw ControlError("Some remote history is missing locally. Fetch the configured remotes and try again.")
        }
        guard descendants.data.isEmpty else { throw ControlError("The commit is already published on a configured remote.") }
    }
}

extension WorkspaceStore {
    func performLocalGitChange<T>(_ repository: Repository, action: () async throws -> T) async throws -> T {
        guard !fileActionsDisabled, pendingRepositoryID == nil, !browsingProjects,
              selectedRepositoryID == repository.id else {
            throw ControlError("Wait for the current operation or select the repository again.")
        }
        fileActionInProgress = true
        defer { fileActionInProgress = false }
        do {
            let result = try await action()
            if selectedRepositoryID == repository.id { await refresh() }
            return result
        } catch {
            if selectedRepositoryID == repository.id { await refresh() }
            throw error
        }
    }

    func setStaged(_ paths: Set<String>, staged: Bool, directory: String) async {
        guard let repository, repository.directory == directory else { return }
        do {
            try await performLocalGitChange(repository) {
                try await GitService.setStaged(paths, staged: staged, in: repository)
            }
        } catch { fileActionError = error.localizedDescription }
    }

    func selectLocalBranch(_ branch: LocalBranch, in repository: Repository) async {
        do {
            if let directory = branch.worktree, directory != repository.directory {
                guard !fileActionsDisabled, pendingRepositoryID == nil, selectedRepositoryID == repository.id else { return }
                if repositoryCatalog.contains(where: { $0.worktrees.contains { $0.directory == directory } }) {
                    try await selectWorktree(directory)
                } else {
                    try await openPath(directory)
                }
            } else {
                try await performLocalGitChange(repository) {
                    try await GitService.switchBranch(branch.name, from: repository)
                }
            }
        } catch { fileActionError = error.localizedDescription }
    }

    func undoLastCommit(_ commit: GitCommit, in repository: Repository) async {
        guard !checkingUndo else { return }
        checkingUndo = true
        defer { checkingUndo = false }
        do {
            let draft = try await performLocalGitChange(repository) {
                try await GitService.undoLastCommit(commit, in: repository)
            }
            let key = GitCheckout(repository).draftKey
            let previous = commitDrafts[key]
            if previous == nil || (previous?.summary.isEmpty == true && previous?.body.isEmpty == true) {
                commitDrafts[key] = draft
            }
            if selectedRepositoryID == repository.id, !browsingProjects, browsingCommits {
                await selectComparison(.combined)
            }
        } catch { fileActionError = error.localizedDescription }
    }
}
