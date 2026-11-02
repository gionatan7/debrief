import Foundation
import DebriefControl

/// A navigation-only URL. Worktree paths are exact; repository names follow catalog order.
struct DebriefLink: Equatable, Sendable {
    let repository: String?
    let worktree: String?
    let file: String?
    let comparison: Comparison
    let baseline: String?
    let includeUncommitted: Bool?

    init(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "debrief", components.host == "open",
              components.path.isEmpty || components.path == "/",
              components.user == nil, components.password == nil, components.port == nil,
              components.fragment == nil else { throw ControlError("Expected a debrief://open URL.") }
        var values: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard ["repository", "worktree", "file", "comparison", "baseline", "include-uncommitted"].contains(item.name),
                  values[item.name] == nil, let value = item.value, !value.isEmpty, !value.contains("\0") else {
                throw ControlError("The link contains an invalid or repeated parameter.")
            }
            values[item.name] = value
        }
        guard values["repository"] != nil || values["worktree"] != nil else {
            throw ControlError("The link needs a repository or an absolute worktree path.")
        }
        if let worktree = values["worktree"], !(worktree as NSString).isAbsolutePath {
            throw ControlError("Worktree paths must be absolute.")
        }
        if let file = values["file"] {
            let parts = file.split(separator: "/", omittingEmptySubsequences: false)
            guard !(file as NSString).isAbsolutePath, !parts.contains(".."), !parts.contains("."),
                  !parts.contains(".git"), !parts.contains("") else {
                throw ControlError("File paths must be relative to the repository, without parent or Git metadata components.")
            }
        }
        let scope = values["comparison"] ?? "combined"
        guard let comparison = Comparison.allCases.first(where: { $0.controlName == scope }) else {
            throw ControlError("Unknown comparison in link.")
        }
        guard (comparison.usesBase || values["baseline"] == nil), comparison != .baseline || values["baseline"] != nil else {
            throw ControlError("A baseline comparison requires a baseline reference; other comparisons do not use one.")
        }
        if let value = values["include-uncommitted"], !["true", "false"].contains(value) { throw ControlError("include-uncommitted must be true or false.") }
        includeUncommitted = values["include-uncommitted"].map { $0 == "true" }
        repository = values["repository"]
        worktree = values["worktree"]
        file = values["file"]
        self.comparison = comparison
        baseline = values["baseline"]
    }

    static func url(worktree: String, file: String? = nil, comparison: Comparison = .combined, baseline: String? = nil, includeUncommitted: Bool = false) -> URL? {
        var components = URLComponents()
        components.scheme = "debrief"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "worktree", value: worktree)]
        if let file { components.queryItems?.append(URLQueryItem(name: "file", value: file)) }
        components.queryItems?.append(URLQueryItem(name: "comparison", value: comparison.controlName))
        if comparison.usesBase, let baseline { components.queryItems?.append(URLQueryItem(name: "baseline", value: baseline)) }
        if comparison.usesBase { components.queryItems?.append(URLQueryItem(name: "include-uncommitted", value: includeUncommitted ? "true" : "false")) }
        return components.url
    }
}

extension WorkspaceStore {
    /// Queues cold-launch URLs until startup has finished and keeps navigation requests in order.
    func receiveDeepLink(_ url: URL) {
        pendingDeepLinks.append(url)
        processPendingDeepLinks()
    }

    func processPendingDeepLinks() {
        guard ready, deepLinkTask == nil, !pendingDeepLinks.isEmpty else { return }
        deepLinkTask = Task { [weak self] in
            guard let self else { return }
            defer { self.deepLinkTask = nil }
            while !self.pendingDeepLinks.isEmpty {
                let url = self.pendingDeepLinks.removeFirst()
                do { try await self.openDeepLink(url) }
                catch is CancellationError { return }
                catch { self.deepLinkError = error.localizedDescription }
            }
        }
    }

    func openDeepLink(_ url: URL) async throws {
        let link = try DebriefLink(url)
        deepLinkError = nil
        if repositoryCatalog.isEmpty { await refreshRepositoryCatalog() }
        let worktree = link.worktree.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let selector = link.repository.map { value in
            (value as NSString).isAbsolutePath ? URL(fileURLWithPath: value).resolvingSymlinksInPath().path : value
        }
        if let worktree {
            guard (try? URL(fileURLWithPath: worktree).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  try await GitService.root(at: worktree) == worktree else {
                throw ControlError("The worktree is not an existing Git checkout.")
            }
            if !repositoryCatalog.contains(where: { $0.worktrees.contains { $0.directory == worktree } }) {
                let latest = try await GitService.catalogEntry(at: worktree)
                if let index = repositoryCatalog.firstIndex(where: { $0.id == latest.id }) {
                    repositoryCatalog[index].worktrees = latest.worktrees
                }
            }
        }

        if let destination = try await registeredLinkDestination(repository: selector, worktree: worktree) {
            selectedWorktrees[destination.entry.id] = destination.worktree
            await selectProject(destination.entry.registrationID)
            if selectedRepositoryID != destination.repository { await selectRepository(destination.repository, activateReview: false) }
            guard selectedRepositoryID == destination.repository else { throw ControlError("The linked repository could not be opened.") }
        } else {
            guard let directory = worktree ?? selector, (directory as NSString).isAbsolutePath else {
                throw ControlError("Repository not found. Use an absolute directory to add a repository.")
            }
            let discovered = try await ProjectDiscovery.repositories(in: WorkspaceProject(id: directory, name: "", directory: directory))
            let target: Repository?
            if worktree != nil, let selector {
                target = discovered.first { $0.directory == selector || $0.name == selector || URL(fileURLWithPath: $0.directory).lastPathComponent == selector }
            } else { target = discovered.first }
            guard let target else { throw ControlError("No matching Git repository was found in the linked directory.") }
            try await openPath(directory)
            if selectedRepositoryID != target.id { await selectRepository(target.id, activateReview: false) }
            guard selectedRepositoryID == target.id else { throw ControlError("The linked repository could not be opened.") }
        }

        await selectComparison(link.comparison, baseline: link.baseline, includeUncommitted: link.includeUncommitted ?? false)
        reviewMode = false
        filter = ""
        if let error = fileError { throw ControlError(error) }
        guard let path = link.file else { return }
        guard let change = changeSections.flatMap(\.changes).first(where: { $0.file.path == path || $0.file.originalPath == path }) else {
            await selectChange(nil)
            throw ControlError("No \(link.comparison.controlName) changes for “\(path)” in this repository.")
        }
        await selectChange(change.id)
        if let error = diffError { throw ControlError(error) }
    }

    private func registeredLinkDestination(repository selector: String?, worktree: String?) async throws -> (entry: RepositoryCatalogEntry, worktree: String, repository: String)? {
        // An exact checkout already in the catalog needs no discovery across other repositories.
        if let worktree, selector == nil,
           let entry = repositoryCatalog.first(where: { $0.worktrees.contains { $0.directory == worktree } }) {
            return (entry, worktree, worktree)
        }
        for entry in repositoryCatalog {
            for tree in entry.worktrees {
                try Task.checkCancellation()
                let familyMatches = selector == entry.id || selector == entry.name || selector == entry.directory
                if (worktree == nil || worktree == tree.directory), familyMatches || selector == tree.directory {
                    return (entry, tree.directory, tree.directory)
                }
                let discovered: [Repository]
                do { discovered = try await ProjectDiscovery.repositories(in: WorkspaceProject(id: tree.id, name: entry.name, directory: tree.directory)) }
                catch is CancellationError { throw CancellationError() }
                catch { continue }
                for candidate in discovered {
                    guard worktree == nil || tree.directory == worktree || candidate.directory == worktree else { continue }
                    if selector == nil || selector == candidate.directory || selector == candidate.name || selector == URL(fileURLWithPath: candidate.directory).lastPathComponent {
                        return (entry, tree.directory, candidate.directory)
                    }
                }
            }
        }
        return nil
    }
}
