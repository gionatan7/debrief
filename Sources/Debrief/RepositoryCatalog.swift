import Foundation
import DebriefControl

struct RepositoryWorktree: Encodable, Equatable, Identifiable, Sendable {
    var id: String { directory }
    var directory: String
    var branch = ""
    var head: String?
    var isMain = false
    var isBare = false
    var isLocked = false
    var isPrunable = false

    private enum CodingKeys: String, CodingKey { case id, directory, branch, head, isMain, isBare, isLocked, isPrunable }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(directory, forKey: .directory)
        try values.encode(branch, forKey: .branch); try values.encodeIfPresent(head, forKey: .head)
        try values.encode(isMain, forKey: .isMain); try values.encode(isBare, forKey: .isBare)
        try values.encode(isLocked, forKey: .isLocked); try values.encode(isPrunable, forKey: .isPrunable)
    }
}

struct RepositoryCatalogEntry: Encodable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let directory: String
    var worktrees: [RepositoryWorktree]
    var registrationID: String
    var label: String? = nil
    var displayName: String { label ?? name }
    private enum CodingKeys: String, CodingKey { case id, name, directory, worktrees }
}

extension GitParsing {
    /// Porcelain -z preserves spaces, quotes, and newlines in worktree paths.
    static func worktrees(_ data: Data) -> [RepositoryWorktree] {
        var result: [RepositoryWorktree] = []
        var current: RepositoryWorktree?
        for bytes in data.split(separator: 0, omittingEmptySubsequences: false) {
            let field = String(decoding: bytes, as: UTF8.self)
            if field.hasPrefix("worktree ") {
                if let current { result.append(current) }
                let path = URL(fileURLWithPath: String(field.dropFirst(9))).resolvingSymlinksInPath().path
                current = RepositoryWorktree(directory: path, isMain: result.isEmpty)
            } else if field.hasPrefix("HEAD ") { current?.head = String(field.dropFirst(5)) }
            else if field.hasPrefix("branch ") { current?.branch = String(field.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "") }
            else if field == "detached" { current?.branch = "detached" }
            else if field == "bare" { current?.isBare = true }
            else if field == "locked" || field.hasPrefix("locked ") { current?.isLocked = true }
            else if field == "prunable" || field.hasPrefix("prunable ") { current?.isPrunable = true }
        }
        if let current { result.append(current) }
        return result
    }
}

extension GitService {
    static func catalogEntry(at directory: String) async throws -> RepositoryCatalogEntry {
        let gitPath: String
        let common: URL
        if let fast = fastGitPaths(for: directory) {
            gitPath = fast.gitDirectory
            common = URL(fileURLWithPath: fast.commonDirectory)
        } else {
            let metadata = try await checked(directory, ["rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir"])
            let paths = String(decoding: metadata, as: UTF8.self).trimmingCharacters(in: .newlines).split(separator: "\n", maxSplits: 1).map(String.init)
            guard paths.count == 2 else { throw ControlError("Git repository metadata is unavailable.") }
            gitPath = URL(fileURLWithPath: paths[0]).resolvingSymlinksInPath().path
            common = URL(fileURLWithPath: paths[1]).resolvingSymlinksInPath()
        }
        let listing = try await checked(directory, ["worktree", "list", "--porcelain", "-z"])
        var listed = GitParsing.worktrees(listing)
        // Git can report the metadata directory as the main checkout when --separate-git-dir is used.
        if let first = listed.first, !first.isBare, first.directory == common.path {
            var actualMain: String?
            if gitPath == common.path { actualMain = try await root(at: directory) }
            else {
                let setting = try await command(directory, ["--git-dir=" + common.path, "config", "--worktree", "--get", "core.worktree"])
                if setting.status == 0 {
                    actualMain = URL(fileURLWithPath: setting.text.trimmingCharacters(in: .newlines), relativeTo: common).standardizedFileURL.resolvingSymlinksInPath().path
                }
            }
            if let actualMain { listed[0].directory = actualMain }
            else { listed.removeFirst() }
        }
        let trees = listed.filter {
            !$0.isBare && !$0.isPrunable && FileManager.default.fileExists(atPath: $0.directory)
        }
        guard let main = trees.first else { throw ControlError("No available worktrees in this repository.") }
        let name: String
        if common.lastPathComponent == ".git" { name = common.deletingLastPathComponent().lastPathComponent }
        else if common.pathExtension == "git" { name = common.deletingPathExtension().lastPathComponent }
        else { name = URL(fileURLWithPath: main.directory).lastPathComponent }
        return RepositoryCatalogEntry(id: common.path, name: name, directory: main.directory, worktrees: trees, registrationID: common.path)
    }
}

extension WorkspaceStore {
    var selectedCatalogRepository: RepositoryCatalogEntry? {
        if let context = repositoryCatalog.first(where: { $0.registrationID == selectedProjectID }),
           selectedRepositoryID == nil || repositories.contains(where: { $0.id == selectedRepositoryID }) {
            return context
        }
        if let selectedRepositoryID { return repositoryCatalog.first { $0.worktrees.contains { $0.id == selectedRepositoryID } } }
        return repositoryCatalog.first { $0.registrationID == selectedProjectID }
    }
    var repositoryTitle: String { selectedCatalogRepository?.name ?? repository?.name ?? "Repositories" }
    var selectedCatalogWorktree: RepositoryWorktree? {
        guard let entry = selectedCatalogRepository else { return nil }
        return entry.worktrees.first { $0.directory == selectedRepositoryID }
            ?? entry.worktrees.first { $0.directory == selectedWorktrees[entry.id] }
            ?? entry.worktrees.first
    }

    func organizedRepositoryCatalog(groupID: String? = nil, all: Bool = false) -> [RepositoryCatalogEntry] {
        let registrations = organizedProjects(groupID: groupID, all: all)
        return registrations.compactMap { registration in repositoryCatalog.first { $0.registrationID == registration.id } }
    }

    func refreshRepositoryCatalog(force: Bool = false) async {
        if let task = repositoryCatalogTask {
            await task.value
            if repositoryCatalogSources != manualProjects { await refreshRepositoryCatalog(force: true) }
            return
        }
        if !force, repositoryCatalogSources == manualProjects, let loaded = repositoryCatalogLoaded, Date().timeIntervalSince(loaded) < 30 { return }
        let sources = manualProjects
        let previousDirectory = selectedRepositoryID ?? project?.directory ?? preferredProjectDirectory
        let previousID = selectedProjectID
        let organization = projectOrganization
        isLoadingProjects = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.repositoryCatalogTask = nil; self.isLoadingProjects = false }
            let selectedMap = self.selectedWorktrees
            // Inspect registered repositories concurrently with bounded fan-out, then merge in source order.
            struct SourceOutcome: Sendable {
                let index: Int
                let source: WorkspaceProject
                let entries: [RepositoryCatalogEntry]
                let failed: Bool
            }
            var outcomes: [SourceOutcome] = []
            outcomes.reserveCapacity(sources.count)
            await withTaskGroup(of: SourceOutcome?.self) { group in
                let maxConcurrency = 6
                var nextIndex = 0
                func enqueue() {
                    guard nextIndex < sources.count else { return }
                    let idx = nextIndex
                    let source = sources[idx]
                    nextIndex += 1
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        do {
                            let candidates: [Repository]
                            if let common = source.commonDirectory {
                                let path = FileManager.default.fileExists(atPath: source.directory) ? source.directory : selectedMap[common] ?? source.directory
                                candidates = [Repository(name: source.name, directory: path)]
                            } else {
                                candidates = try await ProjectDiscovery.repositories(in: source)
                            }
                            var found: [RepositoryCatalogEntry] = []
                            var localSeen = Set<String>()
                            for candidate in candidates {
                                guard !Task.isCancelled else { return nil }
                                if localSeen.insert(candidate.directory).inserted {
                                    let entry = try await GitService.catalogEntry(at: candidate.directory)
                                    found.append(entry)
                                    for tree in entry.worktrees { localSeen.insert(tree.directory) }
                                }
                            }
                            return SourceOutcome(index: idx, source: source, entries: found, failed: false)
                        } catch is CancellationError { return nil }
                        catch { return SourceOutcome(index: idx, source: source, entries: [], failed: true) }
                    }
                }
                for _ in 0..<min(maxConcurrency, sources.count) { enqueue() }
                for await outcome in group {
                    if let outcome { outcomes.append(outcome) }
                    if !Task.isCancelled { enqueue() }
                }
            }
            guard !Task.isCancelled else { return }
            outcomes.sort { $0.index < $1.index }
            var entries: [RepositoryCatalogEntry] = []
            var origins: [String: [WorkspaceProject]] = [:]
            var entryIndexByID: [String: Int] = [:]
            var failed: [WorkspaceProject] = []
            for outcome in outcomes {
                if outcome.failed {
                    failed.append(outcome.source)
                    continue
                }
                for entry in outcome.entries {
                    if entryIndexByID[entry.id] == nil {
                        entryIndexByID[entry.id] = entries.count
                        entries.append(entry)
                    }
                    origins[entry.id, default: []].append(outcome.source)
                }
            }
            guard !Task.isCancelled, self.manualProjects == sources else { return }
            var registrations: [WorkspaceProject] = []
            var usedIDs = Set<String>()
            var assignments = organization.assignments
            var order: [String] = []
            for index in entries.indices {
                let entry = entries[index]
                let source = origins[entry.id]?.first { item in entry.worktrees.contains { $0.directory == item.directory } }
                let registrationID = source.flatMap { usedIDs.contains($0.id) ? nil : $0.id } ?? entry.id
                usedIDs.insert(registrationID)
                entries[index].registrationID = registrationID
                entries[index].label = source?.label
                registrations.append(WorkspaceProject(id: registrationID, name: entry.name, directory: entry.directory,
                                                      commonDirectory: entry.id, label: source?.label))
                if assignments[entry.directory] == nil {
                    assignments[entry.directory] = origins[entry.id]?.compactMap { organization.assignments[$0.directory] }.first
                }
            }
            for path in organization.order + sources.map(\.directory) {
                for entry in entries where origins[entry.id]?.contains(where: { $0.directory == path }) == true && !order.contains(entry.directory) {
                    order.append(entry.directory)
                }
            }
            let retained = Set(registrations.map(\.directory) + failed.map(\.directory))
            self.projectOrganization.assignments = assignments.filter { retained.contains($0.key) }
            self.projectOrganization.order = order + failed.map(\.directory).filter { !order.contains($0) }
            let normalized = registrations + failed
            self.manualProjects = normalized
            self.projects = normalized
            let catalogChanged = self.repositoryCatalog != entries
            self.repositoryCatalog = entries
            self.repositoryCatalogSources = normalized
            self.repositoryCatalogLoaded = Date()
            self.projectError = failed.isEmpty ? nil : "\(failed.count) repositories could not be loaded. Their saved locations are retained."
            let activeDirectory = self.selectedRepositoryID ?? previousDirectory
            let activeID = self.selectedProjectID ?? previousID
            let context = entries.first { origins[$0.id]?.contains(where: { $0.id == activeID }) == true }
            let selected = context
                ?? entries.first { entry in entry.worktrees.contains { $0.directory == activeDirectory } }
                ?? entries.first
            self.selectedProjectID = selected?.registrationID
            self.preferredProjectDirectory = selected?.directory
            if let selected, let activeDirectory, selected.worktrees.contains(where: { $0.directory == activeDirectory }),
               self.selectedRepositoryID != nil || self.selectedWorktrees[selected.id] == nil {
                self.selectedWorktrees[selected.id] = activeDirectory
            }
            if catalogChanged { self.invalidateProjectActivity() }
            if normalized != sources || self.projectOrganization != organization { self.savePreferences() }
        }
        repositoryCatalogTask = task
        await task.value
        await refreshProjectActivity()
    }

    func selectCatalogRepository(_ id: String) async throws {
        guard let entry = repositoryCatalog.first(where: { $0.id == id }) else { throw ControlError("Repository not found. Read repositories list.") }
        await selectProject(entry.registrationID, preserveReviewMode: true)
    }

    func selectWorktree(_ id: String) async throws {
        guard let entry = repositoryCatalog.first(where: { $0.worktrees.contains { $0.id == id } }) else { throw ControlError("Worktree not found. Read worktrees list.") }
        selectedWorktrees[entry.id] = id
        await selectProject(entry.registrationID, preserveReviewMode: true)
    }

    func removeCatalogRepository(_ id: String) async throws {
        guard let entry = repositoryCatalog.first(where: { $0.id == id }) else { throw ControlError("Repository not found.") }
        let wasSelected = selectedCatalogRepository?.id == id
        selectedWorktrees.removeValue(forKey: id)
        try await removeProject(entry.registrationID)
        await refreshRepositoryCatalog(force: true)
        if wasSelected {
            selectedProjectID = nil
            preferredProjectDirectory = nil
            browsingProjects = true
            savePreferences()
        }
    }
}
