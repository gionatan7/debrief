import Foundation

struct ProjectGroup: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
}

struct ProjectOrganization: Codable, Equatable, Sendable {
    var groups: [ProjectGroup] = []
    var assignments: [String: String] = [:]
    var order: [String] = []
    var sorting = "manual"
    var grouped = true
}

extension WorkspaceStore {
    func recentWorktrees(in entry: RepositoryCatalogEntry) -> [RepositoryWorktree] {
        entry.worktrees.sorted { left, right in
            let lhs = worktreeActivityDates[left.directory] ?? .distantPast
            let rhs = worktreeActivityDates[right.directory] ?? .distantPast
            if lhs != rhs { return lhs > rhs }
            let order = left.directory.localizedStandardCompare(right.directory)
            return order == .orderedSame ? left.directory < right.directory : order == .orderedAscending
        }
    }

    func organizedProjects(groupID: String? = nil, all: Bool = false) -> [WorkspaceProject] {
        let names = Dictionary(uniqueKeysWithValues: repositoryCatalog.map { ($0.registrationID, $0.displayName) })
        let ranks = projectOrganization.order.enumerated().reduce(into: [String: Int]()) { $0[$1.element] = $1.offset }
        let knownGroups = Set(projectOrganization.groups.map(\.id))
        return projects.filter { project in
            if all || !projectOrganization.grouped { return true }
            let assigned = projectOrganization.assignments[project.directory].flatMap { knownGroups.contains($0) ? $0 : nil }
            return assigned == groupID
        }.sorted { left, right in
            if projectOrganization.sorting == "recent" {
                let lhs = projectActivityDates[left.directory] ?? .distantPast
                let rhs = projectActivityDates[right.directory] ?? .distantPast
                if lhs != rhs { return lhs > rhs }
            } else if projectOrganization.sorting == "manual" {
                let lhs = ranks[left.directory] ?? Int.max, rhs = ranks[right.directory] ?? Int.max
                if lhs != rhs { return lhs < rhs }
            }
            let leftName = names[left.id] ?? left.name
            let rightName = names[right.id] ?? right.name
            let order = leftName.localizedStandardCompare(rightName)
            return order == .orderedSame ? left.directory < right.directory : order == .orderedAscending
        }
    }

    func setProjectSorting(_ value: String) {
        guard ["manual", "name", "recent"].contains(value) else { return }
        if value != projectOrganization.sorting {
            projectOrganization.sorting = value
            savePreferences()
        }
        if value == "recent" { Task { await refreshProjectActivity() } }
    }

    func setProjectsGrouped(_ value: Bool) {
        guard value != projectOrganization.grouped else { return }
        projectOrganization.grouped = value
        savePreferences()
    }

    func saveProjectGroup(id: String? = nil, name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80,
              !projectOrganization.groups.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else { return }
        if let index = projectOrganization.groups.firstIndex(where: { $0.id == id }) { projectOrganization.groups[index].name = name }
        else { projectOrganization.groups.append(ProjectGroup(id: UUID().uuidString, name: name)) }
        savePreferences()
    }

    func removeProjectGroup(_ id: String) {
        projectOrganization.groups.removeAll { $0.id == id }
        projectOrganization.assignments = projectOrganization.assignments.filter { $0.value != id }
        savePreferences()
    }

    func assignProject(_ directory: String, groupID: String?) {
        guard groupID == nil || projectOrganization.groups.contains(where: { $0.id == groupID }) else { return }
        projectOrganization.assignments[directory] = groupID
        savePreferences()
    }

    func moveProjects(_ members: [WorkspaceProject], from offsets: IndexSet, to destination: Int) {
        guard projectOrganization.sorting == "manual", offsets.allSatisfy({ members.indices.contains($0) }), (0...members.count).contains(destination) else { return }
        var paths = members.enumerated().filter { !offsets.contains($0.offset) }.map { $0.element.directory }
        paths.insert(contentsOf: offsets.sorted().map { members[$0].directory }, at: destination - offsets.filter { $0 < destination }.count)
        let moved = Set(paths)
        var order = organizedProjects(all: true).map(\.directory).filter { !moved.contains($0) }
        order += paths
        projectOrganization.order = order
        savePreferences()
    }

    func showProjects() {
        browsingProjects = true
        Task { await refreshRepositoryCatalog(force: false); await refreshProjectActivity() }
    }

    func invalidateProjectActivity() {
        projectActivityTask?.cancel()
        projectActivityTask = nil
        projectActivityRequest = UUID()
        projectActivityLoaded = nil
        isLoadingProjectActivity = false
    }

    /// Reads repository and worktree activity in one cached scan, then publishes both orderings together.
    func refreshProjectActivity(force: Bool = false) async {
        guard projectOrganization.sorting == "recent" || repositoryCatalog.contains(where: { $0.worktrees.count > 1 }) else { return }
        if let task = projectActivityTask { await task.value; return }
        let catalog = projects
        let families = repositoryCatalog
        if !force, projectActivityCatalog == catalog, let loaded = projectActivityLoaded, Date().timeIntervalSince(loaded) < 30 { return }
        let request = UUID()
        projectActivityRequest = request
        isLoadingProjectActivity = true
        let library = reviewLibrary
        let task = Task { [weak self] in
            defer {
                if let self, self.projectActivityRequest == request {
                    self.projectActivityTask = nil
                    self.isLoadingProjectActivity = false
                }
            }
            let reviews = (try? await library.list()) ?? []
            let formatter = ISO8601DateFormatter()
            let reviewDates = reviews.compactMap { review in formatter.date(from: review.createdAt).map { (review.repository, $0) } }

            // Build the project -> worktrees map first, then fetch commit dates concurrently.
            var projectRepos: [(project: WorkspaceProject, repositories: [Repository])] = []
            var pendingQueries: [String: Repository] = [:]
            for project in catalog {
                guard !Task.isCancelled else { return }
                let repositories: [Repository]
                if let family = families.first(where: { $0.registrationID == project.id }) {
                    repositories = family.worktrees.map { Repository(name: family.name, directory: $0.directory, head: $0.head) }
                } else {
                    repositories = (try? await ProjectDiscovery.repositories(in: project)) ?? []
                }
                projectRepos.append((project, repositories))
                for repo in repositories {
                    pendingQueries[repo.directory] = repo
                }
            }

            // Concurrently query lastCommitDate across unique worktree directories (bounded to 8).
            let queryList = Array(pendingQueries.values)
            var fetchedDates: [String: Date?] = [:]
            if !queryList.isEmpty {
                await withTaskGroup(of: (String, Date?).self) { group in
                    let maxConcurrency = 8
                    var nextIndex = 0
                    func enqueue() {
                        guard nextIndex < queryList.count else { return }
                        let repo = queryList[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            guard !Task.isCancelled else { return (repo.directory, nil) }
                            let date = try? await GitService.lastCommitDate(in: repo)
                            return (repo.directory, date)
                        }
                    }
                    for _ in 0..<min(maxConcurrency, queryList.count) { enqueue() }
                    for await (directory, date) in group {
                        fetchedDates[directory] = date
                        if !Task.isCancelled { enqueue() }
                    }
                }
            }
            guard !Task.isCancelled else { return }

            var dates: [String: Date] = [:]
            var treeDates: [String: Date] = [:]
            for (project, repositories) in projectRepos {
                let roots = Set(repositories.map(\.directory))
                var newest = reviewDates.filter { roots.contains($0.0) || $0.0 == project.directory || $0.0.hasPrefix(project.directory + "/") }.map(\.1).max()
                var treeReviews: [String: Date] = [:]
                for (path, date) in reviewDates {
                    // A review in a nested worktree belongs to the most specific checkout.
                    if let root = roots.filter({ path == $0 || path.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) {
                        treeReviews[root] = max(treeReviews[root] ?? .distantPast, date)
                    }
                }
                for repository in repositories {
                    var activity = treeReviews[repository.directory]
                    if let commit = fetchedDates[repository.directory] ?? nil, activity == nil || commit > activity! { activity = commit }
                    treeDates[repository.directory] = activity
                    if let activity, newest == nil || activity > newest! { newest = activity }
                }
                dates[project.directory] = newest
            }
            guard !Task.isCancelled, let self, self.projectActivityRequest == request, self.projects == catalog else { return }
            self.projectActivityDates = dates
            self.worktreeActivityDates = treeDates
            self.projectActivityCatalog = catalog
            self.projectActivityLoaded = Date()
        }
        projectActivityTask = task
        await task.value
    }
}
