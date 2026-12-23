// Main-actor selection state; Git and process work is performed asynchronously.
import AppKit
import Darwin
import Observation
import DebriefControl

@MainActor @Observable
final class WorkspaceStore {
    var projects: [WorkspaceProject] = []
    var repositoryCatalog: [RepositoryCatalogEntry] = []
    var selectedWorktrees: [String: String] = [:]
    @ObservationIgnored var repositoryCatalogTask: Task<Void, Never>?
    @ObservationIgnored var repositoryCatalogSources: [WorkspaceProject] = []
    @ObservationIgnored var repositoryCatalogLoaded: Date?
    @ObservationIgnored var presentMainWindow: (() -> Void)?
    @ObservationIgnored private var projectLoadRequest = UUID()
    @ObservationIgnored private var projectLoadTask: Task<Void, Never>?
    @ObservationIgnored private var activeWorktreeDirectory: String?
    @ObservationIgnored private var suppressSelectionClear = false
    @ObservationIgnored private var lastFocusRefreshAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastActiveWorkingStamps: [String: SourceStamp] = [:]
    @ObservationIgnored private var lastActiveIndexStamp: SourceStamp?
    @ObservationIgnored private var pendingRefreshImmediate = false
    @ObservationIgnored private var refreshTaskImmediate = false
    @ObservationIgnored private var worktreeSnapshots: [String: WorktreeSnapshot] = [:]
    @ObservationIgnored private var worktreeSnapshotOrder: [String] = []
    private var cachedLiveLineStatistics: [Comparison: [String: LineChangeStats]] = [:]
    @ObservationIgnored var syncRemoteCache: [String: (remote: String?, remoteBranch: String?)] = [:]
    @ObservationIgnored var syncConfigurationStamps: [FileMetadataStamp?] = []
    var projectOrganization = ProjectOrganization()
    var projectActivityDates: [String: Date] = [:]
    var worktreeActivityDates: [String: Date] = [:]
    var isLoadingProjectActivity = false
    @ObservationIgnored var projectActivityTask: Task<Void, Never>?
    @ObservationIgnored var projectActivityRequest = UUID()
    @ObservationIgnored var projectActivityCatalog: [WorkspaceProject] = []
    @ObservationIgnored var projectActivityLoaded: Date?
    var browsingProjects = true
    var selectedProjectID: String?
    var repositories: [Repository] = []
    var repositorySyncState: RepositorySyncState?
    var repositorySyncStatusError: String? { didSet { recordDiagnosticError("sync.status_failed", previous: oldValue, current: repositorySyncStatusError) } }
    var repositorySyncError: String? { didSet { recordDiagnosticError("sync.failed", previous: oldValue, current: repositorySyncError) } }
    var syncingRepositoryID: String?
    var syncAction: RepositorySyncAction?
    var discardedFiles: [DiscardedFile] = []
    var fileActionInProgress = false
    var commitDrafts: [String: CommitDraft] = [:]
    var pendingCommitUndo: UndoCommitRequest?
    var checkingUndo = false
    var showingPullRequest = false
    var fileActionError: String? { didSet { recordDiagnosticError("file_action.failed", previous: oldValue, current: fileActionError) } }
    @ObservationIgnored let fileDiscardService: FileDiscardService
    @ObservationIgnored var repositorySyncRequest = UUID()
    private(set) var pendingRepositoryID: String?
    @ObservationIgnored private var repositorySelectionTask: Task<Void, Never>?
    @ObservationIgnored private var repositorySelectionRequest = UUID()
    @ObservationIgnored private var fileLoadRequest = UUID()
    @ObservationIgnored private var diffLoadRequest = UUID()
    var selectedRepositoryID: String? {
        didSet {
            if oldValue != selectedRepositoryID {
                if !suppressSelectionClear {
                    clearSelection()
                    reviewBuildCounts = [:]
                }
                if activeReview?.repository != selectedRepositoryID {
                    clearReviewSelection()
                    isLoadingReview = reviewMode && currentRepositoryReview != nil
                }
            }
        }
    }
    var files: [ChangedFile] = [] {
        didSet { if oldValue != files { updateFileSections() } }
    }
    var lineStatistics: [Comparison: [String: LineChangeStats]] = [:] {
        didSet { updateCachedLiveLineStatistics() }
    }
    var markdownPreview = false
    var svgPreview = true
    var buildLineStatistics: BuildFileCounts = [:] {
        didSet { updateCachedLiveLineStatistics() }
    }
    var buildCountProgress: (completed: Int, total: Int)?
    var reviewBuildCounts: [String: ReviewBuildLineCounts] = [:]
    @ObservationIgnored var buildCounter = BuildLineCounter()
    @ObservationIgnored var buildCountsTask: Task<Void, Never>?
    @ObservationIgnored var buildCountsRequestKey: String?
    @ObservationIgnored var buildLineStatisticsScope: String?
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    var selectedChangeID: FileChange.ID? {
        didSet {
            if oldValue != selectedChangeID, !suppressSelectionClear {
                document = nil
                diffError = nil
            }
        }
    }
    var document: DiffDocument?
    var comparison: Comparison = .combined {
        didSet {
            guard oldValue != comparison else { return }
            if !suppressSelectionClear { clearSelection() }
            updateFileSections()
        }
    }
    var baselineInput = "HEAD~1"
    var baselineReference = "HEAD~1" {
        didSet { if oldValue != baselineReference, !suppressSelectionClear { clearSelection() } }
    }
    var includeUncommitted = false
    var comparisonPreferences: [String: ComparisonPreference] = [:]
    @ObservationIgnored var loadedComparisonPreference: String?
    var resolvedBaseline: String?
    var filter = "" {
        didSet { if oldValue != filter { updateVisibleSections() } }
    }
    var theme: ReviewTheme = .cobalt2 {
        didSet { savePreferences() }
    }
    var excludeTestFilesFromLineCounts = true {
        didSet { if oldValue != excludeTestFilesFromLineCounts { savePreferences() } }
    }
    var buildMode = false {
        didSet { if oldValue != buildMode { updateCachedLiveLineStatistics(); savePreferences(); scheduleBuildCounts() } }
    }
    var fileTree = false
    var unified = false
    var wrap = false
    var collapseUnchanged = true
    var isLoadingProjects = false
    var isLoadingRepositories = false
    var isLoadingFiles = false
    var isLoadingDiff = false
    var projectError: String? { didSet { recordDiagnosticError("repositories.failed", previous: oldValue, current: projectError) } }
    private(set) var gitUnavailable: GitUnavailableError?
    var fileError: String? { didSet { recordDiagnosticError("files.failed", previous: oldValue, current: fileError) } }
    var diffError: String? { didSet { recordDiagnosticError("diff.failed", previous: oldValue, current: diffError) } }
    var refreshVersion = 0
    var navigationRequest = 0
    var navigationDirection = 1
    var browsingCommits = false
    var reviewMode = false {
        didSet {
            if reviewMode { browsingCommits = false }
            if oldValue != reviewMode { scheduleBuildCounts() }
        }
    }
    var reviewTab = "diff"
    var settingsTab = "appearance"
    var reviewCommentsExpanded = true
    var selectedReviewEvidenceID: String?
    var reviewSummaries: [ReviewSummary] = []
    var reviewGroups: [ReviewRecord] = []
    var isLoadingReview = false
    @ObservationIgnored private var currentReviewLoadRequest = UUID()
    @ObservationIgnored var historicalReviewID: String?
    var activeReview: ReviewRecord?
    var selectedProposalID: String?
    var selectedReviewFileID: String?
    var reviewDocument: DiffDocument?
    var reviewValidation: ReviewValidation?
    var reviewError: String? { didSet { recordDiagnosticError("review.failed", previous: oldValue, current: reviewError) } }
    var selectedReviewBlockID: String?
    var reviewFocusLine: Int?
    var reviewFocusRequest = 0
    @ObservationIgnored var reviewRequest = 0
    var ready = false
    var controlError: String? { didSet { recordDiagnosticError("control.connection_failed", previous: oldValue, current: controlError) } }
    var deepLinkError: String? { didSet { recordDiagnosticError("navigation.failed", previous: oldValue, current: deepLinkError) } }
    @ObservationIgnored var pendingDeepLinks: [URL] = []
    @ObservationIgnored var deepLinkTask: Task<Void, Never>?
    var storageInventory: StorageInventory?
    var storageBusy = false
    var storageError: String? { didSet { recordDiagnosticError("storage.failed", previous: oldValue, current: storageError) } }
    var storageFeedback: String?
    var contextFeedback: String?
    var preparedContext: (id: String, value: CopiedContext)?
    @ObservationIgnored var maintenanceTask: Task<Void, Never>?
    @ObservationIgnored let reviewLibrary: ReviewLibrary
    @ObservationIgnored private let dataDirectory: URL
    @ObservationIgnored private let gitAvailabilityCheck: @Sendable () async throws -> Void
    @ObservationIgnored var preferredProjectDirectory: String?
    @ObservationIgnored private var booting = false

    @ObservationIgnored private var watcher: RepositoryWatcher?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var pendingRefresh = false
    @ObservationIgnored var manualProjects: [WorkspaceProject] = []
    @ObservationIgnored private let initialDirectory: String?
    private(set) var changeSections: [ChangeSection] = []
    private(set) var visibleFiles: [ChangedFile] = []
    private(set) var visibleSections: [ChangeSection] = []
    private var changesByID: [FileChange.ID: FileChange] = [:]
    @ObservationIgnored private var documentCache: [DiffCacheKey: (document: DiffDocument, bytes: Int)] = [:]
    @ObservationIgnored private var documentCacheOrder: [DiffCacheKey] = []
    @ObservationIgnored private var documentCacheBytes = 0

    private typealias SourceStamp = FileMetadataStamp

    private struct WorktreeSnapshot {
        let repositories: [Repository]
        let selectedRepositoryID: String?
        let files: [ChangedFile]
        let lineStatistics: [Comparison: [String: LineChangeStats]]
        let selectedChangeID: FileChange.ID?
        let document: DiffDocument?
        let comparison: Comparison
        let baselineReference: String
        let includeUncommitted: Bool
        let resolvedBaseline: String?
        let loadedComparisonPreference: String?
        let workingStamps: [String: SourceStamp]
        let indexStamp: SourceStamp?
    }

    private struct DiffCacheKey: Hashable {
        let repository: String
        let change: FileChange.ID
        let revision: String?
        let index: SourceStamp?
        let working: SourceStamp?
    }

    init(dataDirectory: URL = ControlPaths.directory, fileDiscardService: FileDiscardService = FileDiscardService(),
         gitAvailabilityCheck: @escaping @Sendable () async throws -> Void = { try await GitService.requireAvailable() }) {
        self.dataDirectory = dataDirectory
        self.fileDiscardService = fileDiscardService
        self.gitAvailabilityCheck = gitAvailabilityCheck
        reviewLibrary = ReviewLibrary(directory: dataDirectory)
        if let data = try? Data(contentsOf: dataDirectory.appendingPathComponent("preferences.json")),
           let preferences = try? JSONDecoder().decode(Preferences.self, from: data) {
            theme = ReviewTheme(rawValue: preferences.theme) ?? .cobalt2
            manualProjects = preferences.repositories ?? preferences.projects ?? []
            projects = manualProjects
            preferredProjectDirectory = preferences.repositoryDirectory ?? preferences.projectDirectory
            selectedWorktrees = preferences.selectedWorktrees ?? [:]
            projectOrganization = preferences.organization ?? ProjectOrganization()
            excludeTestFilesFromLineCounts = preferences.excludeTestFilesFromLineCounts ?? true
            buildMode = preferences.buildMode ?? false
            comparisonPreferences = preferences.comparisonPreferences ?? [:]
        }
        let arguments = ProcessInfo.processInfo.arguments
        if let flag = arguments.firstIndex(of: "--repository"), arguments.indices.contains(flag + 1) {
            initialDirectory = arguments[flag + 1]
        } else { initialDirectory = nil }
    }

    deinit { maintenanceTask?.cancel(); statisticsTask?.cancel(); buildCountsTask?.cancel(); repositorySelectionTask?.cancel(); projectActivityTask?.cancel(); projectLoadTask?.cancel(); refreshTask?.cancel() }

    private func recordDiagnosticError(_ event: String, previous: String?, current: String?) {
        guard let current, current != previous else { return }
        // Group repeated UI errors without storing paths, source text, or review contents.
        DiagnosticLog.shared.error(event, fields: ["fingerprint": String(ControlPaths.digest(Data(current.utf8.prefix(4096))).prefix(16))])
    }

    var project: WorkspaceProject? { projects.first { $0.id == selectedProjectID } }
    var repository: Repository? { repositories.first { $0.id == selectedRepositoryID } }
    var selectedChange: FileChange? { selectedChangeID.flatMap { changesByID[$0] } }
    var selectedFile: ChangedFile? { selectedChange?.file }
    var fileListKey: String { "\(selectedRepositoryID ?? "")|\(comparison.rawValue)|\(baselineReference)|\(includeUncommitted)|\(refreshVersion)" }
    var diffKey: String { "\(fileListKey)|\(selectedChangeID?.comparison.rawValue ?? "")|\(selectedChangeID?.path ?? "")|\(resolvedBaseline ?? "")" }

    private func clearSelection() {
        repositorySelectionTask?.cancel()
        repositorySelectionTask = nil
        repositorySelectionRequest = UUID()
        pendingRepositoryID = nil
        fileLoadRequest = UUID()
        diffLoadRequest = UUID()
        isLoadingFiles = false
        statisticsTask?.cancel()
        lineStatistics = [:]
        buildLineStatistics = [:]
        buildLineStatisticsScope = nil
        buildCountProgress = nil
        buildCountsTask?.cancel(); buildCountsRequestKey = nil
        files = []
        selectedChangeID = nil
        document = nil
        isLoadingDiff = false
        resolvedBaseline = nil
        fileError = nil
        diffError = nil
    }

    func clearReviewSelection() {
        currentReviewLoadRequest = UUID()
        isLoadingReview = false
        historicalReviewID = nil
        selectedReviewEvidenceID = nil
        reviewTab = "diff"
        activeReview = nil; selectedProposalID = nil; selectedReviewFileID = nil
        reviewGroups = []
        selectedReviewBlockID = nil; reviewDocument = nil; reviewValidation = nil
        reviewFocusLine = nil; reviewError = nil
    }

    var repositoryReviews: [ReviewSummary] { reviewSummaries.filter { $0.repository == selectedRepositoryID } }
    var currentRepositoryReviews: [ReviewSummary] {
        let summaries = repositoryReviews
        let replaced = Set(summaries.compactMap(\.previousReviewID))
        let legacyHead = summaries.first { $0.threadID == nil && $0.seriesID == nil }?.id
        var seen = Set<String>()
        return summaries.filter { summary in
            guard !replaced.contains(summary.id) else { return false }
            if summary.threadID == nil && summary.seriesID == nil { return summary.id == legacyHead }
            return seen.insert(summary.groupID).inserted
        }.filter { $0.disposition == .active }
    }
    var currentRepositoryReview: ReviewSummary? { currentRepositoryReviews.first }
    var visibleReviewEvidence: [ReviewEvidence] {
        activeReview?.evidence.filter { selectedProposalID == nil || $0.proposalID == selectedProposalID || $0.id == selectedReviewEvidenceID } ?? []
    }
    var viewingHistoricalReview: Bool { activeReview?.id != nil && activeReview?.id == historicalReviewID && !currentRepositoryReviews.contains { $0.id == activeReview?.id } }
    var selectedReviewFile: ReviewFile? { activeReview?.files.first { $0.id == selectedReviewFileID } }
    var selectedFileStatistics: LineChangeStats? {
        guard let change = selectedChangeID else { return nil }
        let raw = lineStatistics[change.comparison]?[change.path]
        return buildMode ? raw?.withBuildEstimate(buildLineStatistics[change.comparison]?[change.path]) : raw
    }
    var selectedReviewFileStatistics: LineChangeStats {
        if buildMode, let review = activeReview, let file = selectedReviewFile {
            return reviewFileStatistics(review, proposalID: selectedProposalID)[file.path] ?? LineChangeStats()
        }
        return LineChangeStats(additions: reviewBlocks.reduce(0) { $0 + $1.newCount }, deletions: reviewBlocks.reduce(0) { $0 + $1.oldCount })
    }
    var liveLineStatistics: [Comparison: [String: LineChangeStats]] {
        buildMode ? cachedLiveLineStatistics : lineStatistics
    }
    private func updateCachedLiveLineStatistics() {
        guard buildMode else { cachedLiveLineStatistics = [:]; return }
        cachedLiveLineStatistics = Dictionary(uniqueKeysWithValues: lineStatistics.map { comparison, raw in
            (comparison, Dictionary(uniqueKeysWithValues: raw.map { path, stats in
                (path, stats.withBuildEstimate(buildLineStatistics[comparison]?[path]))
            }))
        })
    }
    var fileBrowserStatistics: [Comparison: [String: LineChangeStats]] {
        guard reviewMode else { return liveLineStatistics }
        return [.combined: activeReview.map { reviewFileStatistics($0, proposalID: selectedProposalID) } ?? [:]]
    }
    func changeStatistics(for comparison: Comparison) -> LineChangeStats? {
        guard let statistics = liveLineStatistics[comparison] else { return nil }
        return totalLineStatistics(statistics)
    }
    func reviewStatistics(proposalID: String? = nil) -> LineChangeStats {
        guard let review = activeReview else { return LineChangeStats() }
        return totalLineStatistics(reviewFileStatistics(review, proposalID: proposalID))
    }

    private func updateFileSections() {
        changeSections = ChangeSection.sections(for: files, comparison: comparison)
        changesByID = Dictionary(uniqueKeysWithValues: changeSections.flatMap(\.changes).map { ($0.id, $0) })
        updateVisibleSections()
    }

    private func updateVisibleSections() {
        visibleFiles = filter.isEmpty ? files : files.filter { $0.path.localizedStandardContains(filter) }
        visibleSections = filter.isEmpty ? changeSections : ChangeSection.sections(for: visibleFiles, comparison: comparison)
    }

    /// Reloads Debrief's own project catalog; no external app is consulted.
    func loadProjects() async {
        guard !Task.isCancelled else { return }
        do { try await requireGit() } catch { return }
        if let initialDirectory, !projects.contains(where: { $0.directory == initialDirectory }) {
            appendFolder(URL(fileURLWithPath: initialDirectory))
        }
        await refreshRepositoryCatalog(force: true)
    }

    func reloadRepositories() async {
        await loadProjects()
        guard !Task.isCancelled, gitUnavailable == nil, let selectedProjectID else { return }
        await selectProject(selectedProjectID)
    }

    private func requireGit() async throws {
        do {
            try await gitAvailabilityCheck()
            gitUnavailable = nil
        } catch let error as GitUnavailableError {
            gitUnavailable = error
            throw error
        }
    }

    func addRepository() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { try? await openPath(url.path) }
    }

    func appendFolder(_ url: URL) {
        let path = url.resolvingSymlinksInPath().path
        if let existing = projects.first(where: { $0.directory == path }) {
            selectedProjectID = existing.id
            return
        }
        let project = WorkspaceProject(id: path, name: url.lastPathComponent, directory: path)
        manualProjects.append(project)
        projects.append(project)
        invalidateProjectActivity()
        selectedProjectID = project.id
        projectError = nil
        savePreferences()
    }

    /// Imports a saved local catalog atomically, retaining existing local names and groups.
    func importProjects(_ incoming: [WorkspaceProject]) throws {
        guard incoming.count <= 10000, incoming.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 4096 && !$0.name.isEmpty && $0.name.utf8.count <= 512 && $0.directory.hasPrefix("/") }) else {
            throw ControlError("Use repository locations with unique IDs and absolute paths.")
        }
        var byPath = Dictionary(uniqueKeysWithValues: manualProjects.map { ($0.directory, $0) })
        var order = manualProjects.map(\.directory)
        for project in incoming {
            let path = URL(fileURLWithPath: project.directory).resolvingSymlinksInPath().path
            if byPath[path] == nil {
                byPath[path] = WorkspaceProject(id: project.id, name: project.name, directory: path)
                order.append(path)
            }
        }
        let merged = order.compactMap { byPath[$0] }
        guard Set(merged.map(\.id)).count == merged.count else { throw ControlError("Repository registrations must have unique IDs.") }
        if projects != merged { invalidateProjectActivity() }
        manualProjects = merged; projects = merged
        if projectOrganization.order.isEmpty { projectOrganization.order = merged.map(\.directory) }
        if let preferredProjectDirectory, let preferred = projects.first(where: { $0.directory == preferredProjectDirectory }) { selectedProjectID = preferred.id }
        else if !projects.contains(where: { $0.id == selectedProjectID }) { selectedProjectID = projects.first?.id }
        savePreferences()
    }

    /// Omitting the label preserves it. An empty or whitespace-only label restores the Git name.
    func updateProject(_ id: String, name: String, directory: String, label: String? = nil) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 512 else { throw ControlError("Repository names must contain 1–512 bytes.") }
        guard directory.hasPrefix("/"), (try? URL(fileURLWithPath: directory).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw ControlError("Choose an existing absolute folder path.")
        }
        let path = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        guard try await GitService.root(at: path) == path else { throw ControlError("Choose a Git repository or worktree root.") }
        guard let old = projects.first(where: { $0.id == id }) else { throw ControlError("Repository not found.") }
        guard !projects.contains(where: { $0.id != id && $0.directory == path }) else { throw ControlError("That repository is already registered.") }
        let label = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = WorkspaceProject(id: id, name: name, directory: path,
                                       commonDirectory: path == old.directory ? old.commonDirectory : nil,
                                       label: label == "" ? nil : label ?? old.label)
        manualProjects = manualProjects.map { $0.id == id ? updated : $0 }
        projects = manualProjects
        if old.directory != path {
            worktreeSnapshots.removeAll()
            worktreeSnapshotOrder.removeAll()
            syncRemoteCache.removeAll()
            projectOrganization.assignments[path] = projectOrganization.assignments.removeValue(forKey: old.directory)
            projectOrganization.order = projectOrganization.order.map { $0 == old.directory ? path : $0 }
            projectActivityDates.removeValue(forKey: old.directory)
            invalidateProjectActivity()
            if selectedProjectID == id {
                let browsing = browsingProjects
                await refreshRepositoryCatalog(force: true)
                await selectProject(selectedProjectID)
                browsingProjects = browsing
            }
        }
        if selectedProjectID == id { preferredProjectDirectory = path }
        savePreferences()
        if browsingProjects { Task { await refreshProjectActivity() } }
    }

    /// Unregisters a project; repository files and saved review material are never deleted.
    func removeProject(_ id: String) async throws {
        guard let removed = projects.first(where: { $0.id == id }) else { throw ControlError("Repository not found.") }
        manualProjects.removeAll { $0.id == id }
        projects = manualProjects
        projectOrganization.assignments.removeValue(forKey: removed.directory)
        projectOrganization.order.removeAll { $0 == removed.directory }
        projectActivityDates.removeValue(forKey: removed.directory)
        worktreeSnapshots.removeValue(forKey: removed.directory)
        worktreeSnapshotOrder.removeAll { $0 == removed.directory }
        invalidateProjectActivity()
        if selectedProjectID == id {
            selectedProjectID = nil
            preferredProjectDirectory = nil
            reviewMode = false
            await openProject()
            browsingProjects = true
        }
        savePreferences()
        if browsingProjects { Task { await refreshProjectActivity() } }
    }

    /// GUI bindings and the local control API share these navigation actions.
    func startup() async {
        if ready || booting { return }
        booting = true
        defer { booting = false; ready = true; processPendingDeepLinks() }
        await loadProjects()
        if gitUnavailable == nil {
            await openProject(); await loadFiles(); await loadDiff(); await reloadReviews()
        }
        browsingProjects = gitUnavailable != nil || selectedProjectID == nil
        startRetentionCleanup()
    }

    func selectProject(_ id: String?, preserveReviewMode: Bool = false) async {
        let reviewing = preserveReviewMode && reviewMode
        if preserveReviewMode { reviewRequest += 1 }
        projectLoadTask?.cancel()
        browsingProjects = false
        reviewMode = reviewing
        selectedProjectID = id
        preferredProjectDirectory = project?.directory
        savePreferences()
        let task = Task { [weak self] in
            guard let self else { return }
            let upToDate = await self.openProject()
            guard !Task.isCancelled, self.selectedProjectID == id else { return }
            if !upToDate {
                await self.loadFiles()
                guard !Task.isCancelled, self.selectedProjectID == id else { return }
                await self.loadDiff()
            } else if self.document == nil && self.selectedChangeID != nil {
                await self.loadDiff()
            }
            if reviewing, !Task.isCancelled, self.selectedProjectID == id {
                await self.reloadReviews(selectCurrent: true)
            }
        }
        projectLoadTask = task
        await task.value
    }

    func openPath(_ path: String) async throws {
        guard path.hasPrefix("/"), (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw ControlError("Choose an existing absolute directory.")
        }
        try await requireGit()
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if let entry = repositoryCatalog.first(where: { $0.worktrees.contains { $0.directory == resolved } }) {
            selectedWorktrees[entry.id] = resolved
            await selectProject(entry.registrationID)
            return
        }
        let candidates = try await ProjectDiscovery.repositories(in: WorkspaceProject(id: path, name: URL(fileURLWithPath: path).lastPathComponent, directory: path))
        guard !candidates.isEmpty else { throw ControlError("No Git repositories found at this location.") }
        appendFolder(URL(fileURLWithPath: path))
        await refreshRepositoryCatalog(force: true)
        if let target = candidates.first?.directory, let entry = repositoryCatalog.first(where: { $0.worktrees.contains { $0.directory == target } }) {
            selectedWorktrees[entry.id] = target
            selectedProjectID = entry.registrationID
        }
        await selectProject(selectedProjectID)
    }

    func selectRepository(_ id: String?, activateReview: Bool = true) async {
        if activateReview { reviewRequest += 1 }
        if pendingRepositoryID == id, let task = repositorySelectionTask { await task.value; return }
        repositorySelectionTask?.cancel()
        repositorySelectionTask = nil
        let request = UUID()
        repositorySelectionRequest = request
        pendingRepositoryID = nil
        isLoadingFiles = false
        guard id != selectedRepositoryID else {
            if document == nil { await loadDiff() }
            if activateReview, reviewMode { await activateCurrentReview() }
            return
        }
        guard let target = repositories.first(where: { $0.id == id }) else {
            selectedRepositoryID = id
            return
        }
        // Keep the presented repository coherent until its replacement is ready.
        // A separate pending selection lets the sidebar acknowledge a click immediately.
        pendingRepositoryID = id
        isLoadingFiles = true
        fileLoadRequest = UUID()
        diffLoadRequest = UUID()
        statisticsTask?.cancel()
        let preferenceKey = target.directory + "\0" + target.branch
        let saved = comparisonPreferences[preferenceKey]
        let projectID = selectedProjectID, query = filter
        let scope = Comparison.allCases.first { $0.controlName == saved?.mode } ?? .combined
        let reference = saved?.base ?? "HEAD~1", include = saved?.includeUncommitted ?? false
        let task = Task { [weak self] in
            defer {
                if let self, self.repositorySelectionRequest == request {
                    self.repositorySelectionTask = nil
                    self.pendingRepositoryID = nil
                    self.isLoadingFiles = false
                    if self.pendingRefresh {
                        let immediate = self.pendingRefreshImmediate
                        self.pendingRefresh = false
                        self.pendingRefreshImmediate = false
                        self.scheduleRefresh(immediate: immediate)
                    }
                }
            }
            do {
                let workingStamps = Self.workingStamps(for: target)
                let indexStamp = Self.indexStamp(for: target)
                let baseline = try await GitService.comparisonBase(scope, reference: reference, in: target)
                let loaded = try await GitService.files(in: target, comparison: scope, baseline: baseline, includeUncommitted: include)
                let sections = ChangeSection.sections(for: loaded, comparison: scope)
                let selected = sections.flatMap(\.changes).first { query.isEmpty || $0.file.path.localizedStandardContains(query) }
                async let statsTask = Self.loadAllLineStatistics(in: target, sections: sections, baseline: baseline, includeUncommitted: include)
                var preview: DiffDocument?
                var previewError: String?
                if let selected {
                    preview = self?.cachedDocument(for: selected, in: target, baseline: baseline, includeUncommitted: include)
                    if preview == nil {
                        do {
                            let key = self?.diffCacheKey(for: selected, in: target, baseline: baseline, includeUncommitted: include)
                            let loadedDoc = try await GitService.document(selected.file, in: target, comparison: selected.comparison, baseline: baseline, includeUncommitted: include)
                            preview = loadedDoc
                            if let self, let key, key == self.diffCacheKey(for: selected, in: target, baseline: baseline, includeUncommitted: include) {
                                self.storeCachedDocument(loadedDoc, key: key)
                            }
                        } catch is CancellationError { return }
                        catch { previewError = error.localizedDescription }
                    }
                }
                let statistics = try await statsTask
                try Task.checkCancellation()
                guard let self, self.repositorySelectionRequest == request, self.selectedProjectID == projectID else { return }
                // No suspension between identity, rows, labels, counts, and preview publication.
                self.suppressSelectionClear = true
                defer { self.suppressSelectionClear = false }
                self.repositorySelectionTask = nil
                self.selectedRepositoryID = id
                self.comparison = scope
                self.baselineReference = reference
                self.baselineInput = reference
                self.includeUncommitted = include
                self.loadedComparisonPreference = preferenceKey
                self.resolvedBaseline = baseline
                self.files = loaded
                self.selectedChangeID = selected?.id
                self.document = preview
                self.diffError = previewError
                self.lineStatistics = statistics
                self.buildLineStatistics = [:]
                self.buildLineStatisticsScope = nil
                self.buildCountProgress = nil
                self.buildCountsTask?.cancel()
                self.buildCountsRequestKey = nil
                self.fileError = nil
                self.reviewBuildCounts = [:]
                self.lastActiveWorkingStamps = workingStamps
                self.lastActiveIndexStamp = indexStamp
                self.scheduleBuildCounts()
            } catch is CancellationError { }
            catch {
                guard let self, self.repositorySelectionRequest == request, self.selectedProjectID == projectID else { return }
                self.repositorySelectionTask = nil
                self.selectedRepositoryID = id
                self.fileError = error.localizedDescription
            }
        }
        repositorySelectionTask = task
        await task.value
        if activateReview, reviewMode, selectedRepositoryID == id, pendingRepositoryID == nil { await activateCurrentReview() }
    }

    func selectChange(_ id: FileChange.ID?) async {
        selectedChangeID = id
        await loadDiff()
    }

    func selectComparison(_ value: Comparison, baseline: String? = nil, includeUncommitted include: Bool? = nil) async {
        browsingCommits = false
        reviewMode = false
        var base = baseline
        if base == nil, value == .branch, comparison != .branch, let repository { base = await GitService.defaultComparisonBase(in: repository) }
        comparison = value
        if let base { baselineInput = base; baselineReference = base }
        if let include { includeUncommitted = include }
        rememberComparisonPreference()
        await loadFiles(); await loadDiff()
    }

    func setReviewMode(_ enabled: Bool) async {
        browsingCommits = false
        let preferredPath = reviewMode ? selectedReviewFile?.path : selectedFile?.path
        reviewMode = enabled
        if enabled {
            isLoadingReview = true
            await reloadReviews(selectCurrent: true, preferredPath: preferredPath)
        }
        else {
            reviewRequest += 1
            currentReviewLoadRequest = UUID()
            isLoadingReview = false
            if let preferredPath {
                let candidates = changeSections.flatMap(\.changes).filter { $0.file.path == preferredPath }
                if let change = candidates.first(where: { $0.id == selectedChangeID }) ?? candidates.first,
                   change.id != selectedChangeID || document == nil {
                    await selectChange(change.id)
                }
            }
        }
    }

    func reloadReviews(selectCurrent: Bool = false, preferredPath: String? = nil, activateSelection: Bool = true) async {
        do {
            let repositoryID = selectedRepositoryID
            let previousActivity = reviewSummaries.map { [$0.repository, $0.createdAt] }
            reviewSummaries = try await reviewLibrary.list()
            let summaries = currentRepositoryReviews
            var groups: [ReviewRecord] = []
            for summary in summaries {
                if let cached = reviewGroups.first(where: { $0.id == summary.id && $0.revision == summary.revision }) { groups.append(cached) }
                else { groups.append(try await reviewLibrary.load(summary.id)) }
            }
            guard selectedRepositoryID == repositoryID else { return }
            if viewingHistoricalReview, let activeReview, !groups.contains(where: { $0.id == activeReview.id }) {
                groups.removeAll { $0.groupID == activeReview.groupID }
                groups.insert(activeReview, at: 0)
            }
            reviewGroups = groups
            if reviewMode { scheduleBuildCounts() }
            if !booting, previousActivity != reviewSummaries.map({ [$0.repository, $0.createdAt] }),
               (browsingProjects && projectOrganization.sorting == "recent") || repositoryCatalog.contains(where: { $0.worktrees.count > 1 }) {
                invalidateProjectActivity()
                await refreshProjectActivity()
            }
            if activateSelection, reviewMode, selectCurrent || !viewingHistoricalReview || !repositoryReviews.contains(where: { $0.id == historicalReviewID }) {
                await activateCurrentReview(preferredPath: preferredPath)
            }
        }
        catch { reviewError = error.localizedDescription; isLoadingReview = false }
    }

    /// Keeps the selected live review when another thread publishes; replacements follow their group.
    func activateCurrentReview(preferredPath: String? = nil) async {
        guard reviewMode else { return }
        let current = currentRepositoryReviews
        let selected = activeReview.flatMap { active in current.first { $0.groupID == active.groupID } }
        guard let summary = selected ?? current.first else { clearReviewSelection(); return }
        guard activeReview?.id != summary.id || activeReview?.revision != summary.revision || preferredPath != nil else {
            historicalReviewID = nil
            isLoadingReview = false
            return
        }
        let repositoryID = selectedRepositoryID
        let request = UUID()
        currentReviewLoadRequest = request
        isLoadingReview = true
        defer { if currentReviewLoadRequest == request { isLoadingReview = false } }
        do { try await showReview(summary.id, preferredPath: preferredPath, expectedRepositoryID: repositoryID) }
        catch is CancellationError { }
        catch { if selectedRepositoryID == repositoryID { reviewError = error.localizedDescription } }
    }

    func showReview(_ id: String, proposalID: String? = nil, fileID: String? = nil, preferredPath: String? = nil, expectedRepositoryID: String? = nil, validate: Bool = true) async throws {
        reviewRequest += 1
        let request = reviewRequest
        var record = try await reviewLibrary.load(id)
        guard request == reviewRequest, expectedRepositoryID == nil || (reviewMode && selectedRepositoryID == expectedRepositoryID) else { throw CancellationError() }
        let returningToReview = !reviewMode
        var sourceError: String?
        if repository?.id != record.repository {
            do {
                if repositories.contains(where: { $0.id == record.repository }) { await selectRepository(record.repository, activateReview: false) }
                else { try await openPath(record.repository) }
            } catch {
                sourceError = "Source worktree unavailable. Captured files are still available."
                if !repositories.contains(where: { $0.id == record.repository }) {
                    repositories.append(Repository(name: record.repositoryName, directory: record.repository, error: sourceError))
                }
                selectedRepositoryID = record.repository
            }
            record = try await reviewLibrary.load(id)
        }
        guard request == reviewRequest, expectedRepositoryID == nil || (reviewMode && selectedRepositoryID == expectedRepositoryID) else { throw CancellationError() }
        var proposalID = proposalID
        var fileID = fileID
        if let preferredPath, let file = record.files.first(where: { $0.path == preferredPath }) {
            let blocks = Set(file.blocks.map(\.id))
            let matching = record.proposals.filter { !blocks.isDisjoint(with: $0.blockIDs) }
            proposalID = matching.first(where: { record.id == activeReview?.id && $0.id == selectedProposalID })?.id ?? matching.first?.id
            fileID = file.id
        } else if preferredPath != nil, record.id == activeReview?.id {
            proposalID = record.proposals.first { $0.id == selectedProposalID }?.id
        }
        if let proposalID, !record.proposals.contains(where: { $0.id == proposalID }) { throw ControlError("Proposal not found.") }
        let proposalBlocks = proposalID.flatMap { id in record.proposals.first { $0.id == id } }.map { Set($0.blockIDs) }
        let eligible = record.files.filter { file in proposalBlocks == nil || file.blocks.contains { proposalBlocks!.contains($0.id) } }
        let previous = record.id == activeReview?.id ? eligible.first { $0.id == selectedReviewFileID } : nil
        let selectedFileID = fileID ?? previous?.id ?? eligible.first?.id
        let loaded: DiffDocument?
        if let selectedFileID { loaded = try await reviewLibrary.document(reviewID: id, fileID: selectedFileID, proposalID: proposalID) }
        else { loaded = nil }
        guard request == reviewRequest, expectedRepositoryID == nil || (reviewMode && selectedRepositoryID == expectedRepositoryID) else { throw CancellationError() }
        reviewMode = true
        if activeReview?.id != record.id || selectedProposalID != proposalID {
            selectedReviewEvidenceID = nil
            reviewTab = "diff"
        }
        activeReview = record
        historicalReviewID = currentRepositoryReviews.contains { $0.id == id } ? nil : id
        if !reviewGroups.contains(where: { $0.id == record.id }) {
            reviewGroups.removeAll { $0.repository != record.repository || $0.groupID == record.groupID }
            reviewGroups.insert(record, at: 0)
        }
        selectedProposalID = proposalID
        selectedReviewFileID = selectedFileID
        reviewDocument = loaded
        selectedReviewBlockID = reviewBlocks.first?.id
        reviewFocusLine = nil
        let needsValidation = returningToReview || reviewValidation?.reviewID != record.id || reviewValidation?.revision != record.revision
        if needsValidation { reviewValidation = nil }
        reviewError = sourceError
        if needsValidation && validate { await validateReview() }
        browsingProjects = false
        scheduleBuildCounts()
    }

    var reviewFiles: [ReviewFile] {
        activeReview?.files(in: selectedProposalID) ?? []
    }

    func loadReviewDocument() async throws {
        reviewDocument = nil
        selectedReviewBlockID = nil
        reviewFocusLine = nil
        guard let review = activeReview, let fileID = selectedReviewFileID else { return }
        let proposal = selectedProposalID
        let loaded = try await reviewLibrary.document(reviewID: review.id, fileID: fileID, proposalID: proposal)
        guard activeReview?.id == review.id, selectedReviewFileID == fileID, selectedProposalID == proposal else { return }
        reviewDocument = loaded
        selectedReviewBlockID = reviewBlocks.first?.id
    }

    var reviewBlocks: [ReviewBlock] {
        guard let review = activeReview, let file = review.files.first(where: { $0.id == selectedReviewFileID }) else { return [] }
        guard let proposal = review.proposals.first(where: { $0.id == selectedProposalID }) else { return file.blocks }
        let included = Set(proposal.blockIDs)
        return file.blocks.filter { included.contains($0.id) }
    }

    var reviewHints: [DiffHint] {
        guard let review = activeReview else { return [] }
        let explained = Set(review.explanations.map(\.blockID))
        guard selectedProposalID != nil else {
            return reviewBlocks.map { DiffHint(id: $0.id, line: max(1, $0.newStart), originalLine: max(1, $0.oldStart), hasExplanation: explained.contains($0.id), endLine: max(1, $0.newStart + $0.newCount - 1)) }
        }
        let prior = Set(review.proposals.prefix { $0.id != selectedProposalID }.flatMap(\.blockIDs))
        let current = Set(review.proposals.first { $0.id == selectedProposalID }?.blockIDs ?? [])
        let applied = prior.union(current)
        let all = review.files.first(where: { $0.id == selectedReviewFileID })?.blocks ?? []
        let grouped = Dictionary(grouping: all, by: \.oldStart)
        var priorShift = 0, afterShift = 0
        var offsets: [String: (Int, Int)] = [:]
        for start in grouped.keys.sorted() {
            let group = grouped[start] ?? []
            for block in group { offsets[block.id] = (priorShift, afterShift) }
            for block in group {
                let delta = block.newCount - block.oldCount
                if prior.contains(block.id) { priorShift += delta }
                if applied.contains(block.id) { afterShift += delta }
            }
        }
        return reviewBlocks.map { block in
            let shift = offsets[block.id] ?? (0, 0)
            let start = block.oldCount == 0 ? block.oldStart + 1 : block.oldStart
            return DiffHint(id: block.id, line: max(1, start + shift.1), originalLine: max(1, start + shift.0), hasExplanation: explained.contains(block.id), endLine: max(1, start + shift.1 + block.newCount - 1))
        }
    }

    func selectReviewBlock(_ id: String, reveal: Bool = true) {
        guard reviewBlocks.contains(where: { $0.id == id }) else { return }
        selectedReviewBlockID = id
        if reveal {
            reviewFocusLine = reviewHints.first { $0.id == id }?.line
            reviewFocusRequest += 1
        }
    }

    var currentReviewBlock: ReviewBlock? {
        reviewBlocks.first { $0.id == selectedReviewBlockID } ?? reviewBlocks.first
    }

    var reviewComments: [(fileID: String, block: ReviewBlock)] {
        let included = selectedProposalID.flatMap { id in activeReview?.proposals.first { $0.id == id } }.map { Set($0.blockIDs) }
        return reviewFiles.flatMap { file in
            file.blocks.filter { included == nil || included!.contains($0.id) }.map { (file.id, $0) }
        }
    }

    /// Moves through this review/proposal, opening the next file when necessary.
    func navigateReviewComment(_ direction: Int) async throws {
        let comments = reviewComments
        guard let current = currentReviewBlock, let index = comments.firstIndex(where: { $0.block.id == current.id }),
              comments.indices.contains(index + direction) else { return }
        let target = comments[index + direction]
        if selectedReviewFileID != target.fileID {
            selectedReviewFileID = target.fileID
            try await loadReviewDocument()
        }
        reviewTab = "diff"
        selectReviewBlock(target.block.id)
    }

    func validateReview() async {
        guard let review = activeReview else { return }
        let request = reviewRequest
        do {
            let result = try await reviewLibrary.validate(review.id)
            try Task.checkCancellation()
            guard request == reviewRequest, activeReview?.id == review.id, activeReview?.revision == result.revision else { return }
            reviewValidation = result
            reviewError = nil
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, request == reviewRequest, activeReview?.id == review.id, activeReview?.revision == review.revision else { return }
            reviewError = error.localizedDescription
        }
    }

    func reviewChanged(_ record: ReviewRecord) async {
        if activeReview?.id == record.id {
            let changedProposals = activeReview?.proposals != record.proposals
            activeReview = record
            reviewValidation = nil
            // Publishing proposals does not change the full captured diff being read.
            if changedProposals, selectedProposalID != nil {
                if !record.proposals.contains(where: { $0.id == selectedProposalID }) { selectedProposalID = nil }
                do { try await loadReviewDocument() }
                catch is CancellationError { }
                catch { reviewError = error.localizedDescription }
            }
        }
        await reloadReviews()
    }

    private static func workingStamps(for repository: Repository) -> [String: SourceStamp] {
        var stamps: [String: SourceStamp] = [:]
        for file in repository.changes where file.worktreeStatus != "." {
            if let stamp = SourceStamp(repository.directory + "/" + file.path) {
                stamps[file.path] = stamp
            }
        }
        return stamps
    }

    private static func indexStamp(for repository: Repository) -> SourceStamp? {
        repository.gitDirectory.isEmpty ? nil : SourceStamp(repository.gitDirectory + "/index")
    }

    private func recordActiveStamps(for repository: Repository?) {
        guard let repository else {
            lastActiveWorkingStamps = [:]
            lastActiveIndexStamp = nil
            return
        }
        lastActiveWorkingStamps = Self.workingStamps(for: repository)
        lastActiveIndexStamp = Self.indexStamp(for: repository)
    }

    private func saveCurrentWorktreeSnapshot() {
        guard let directory = activeWorktreeDirectory, !repositories.isEmpty else { return }
        guard !isLoadingRepositories, !isLoadingFiles, !isLoadingDiff, !refreshing,
              pendingRepositoryID == nil, selectedChangeID == nil || document != nil else {
            worktreeSnapshots.removeValue(forKey: directory)
            worktreeSnapshotOrder.removeAll { $0 == directory }
            return
        }
        let snapshot = WorktreeSnapshot(
            repositories: repositories,
            selectedRepositoryID: selectedRepositoryID,
            files: files,
            lineStatistics: lineStatistics,
            selectedChangeID: selectedChangeID,
            document: document,
            comparison: comparison,
            baselineReference: baselineReference,
            includeUncommitted: includeUncommitted,
            resolvedBaseline: resolvedBaseline,
            loadedComparisonPreference: loadedComparisonPreference,
            workingStamps: lastActiveWorkingStamps,
            indexStamp: lastActiveIndexStamp
        )
        worktreeSnapshots[directory] = snapshot
        worktreeSnapshotOrder.removeAll { $0 == directory }
        worktreeSnapshotOrder.append(directory)
        while worktreeSnapshotOrder.count > 10 {
            let oldest = worktreeSnapshotOrder.removeFirst()
            worktreeSnapshots.removeValue(forKey: oldest)
        }
    }

    private func restoreWorktreeSnapshot(_ snapshot: WorktreeSnapshot) {
        suppressSelectionClear = true
        defer { suppressSelectionClear = false }
        repositories = snapshot.repositories
        selectedRepositoryID = snapshot.selectedRepositoryID
        comparison = snapshot.comparison
        baselineReference = snapshot.baselineReference
        baselineInput = snapshot.baselineReference
        includeUncommitted = snapshot.includeUncommitted
        resolvedBaseline = snapshot.resolvedBaseline
        loadedComparisonPreference = snapshot.loadedComparisonPreference
        files = snapshot.files
        selectedChangeID = snapshot.selectedChangeID
        document = snapshot.document
        lineStatistics = snapshot.lineStatistics
        fileError = nil
        diffError = nil
        lastActiveWorkingStamps = snapshot.workingStamps
        lastActiveIndexStamp = snapshot.indexStamp
        scheduleBuildCounts()
    }

    private static func loadAllLineStatistics(in repository: Repository, sections: [ChangeSection], baseline: String?, includeUncommitted: Bool) async throws -> [Comparison: [String: LineChangeStats]] {
        guard !sections.isEmpty else { return [:] }
        if sections.count == 1, let section = sections.first {
            let stats = try await GitService.lineStatistics(in: repository, comparison: section.comparison, baseline: baseline, files: section.changes.map(\.file), includeUncommitted: includeUncommitted)
            return [section.comparison: stats]
        }
        return try await withThrowingTaskGroup(of: (Comparison, [String: LineChangeStats]).self) { group in
            for section in sections {
                let scope = section.comparison
                let files = section.changes.map(\.file)
                group.addTask {
                    let stats = try await GitService.lineStatistics(in: repository, comparison: scope, baseline: baseline, files: files, includeUncommitted: includeUncommitted)
                    return (scope, stats)
                }
            }
            var result: [Comparison: [String: LineChangeStats]] = [:]
            for try await (scope, stats) in group { result[scope] = stats }
            return result
        }
    }

    private func diffCacheKey(for change: FileChange, in repository: Repository, baseline: String?, includeUncommitted: Bool) -> DiffCacheKey {
        let needsIndex = change.comparison == .staged || change.comparison == .unstaged
        return DiffCacheKey(
            repository: repository.directory,
            change: change.id,
            revision: change.comparison.usesBase ? (baseline ?? "") + "|" + (includeUncommitted ? "working" : repository.head ?? "") : repository.head,
            index: needsIndex ? Self.indexStamp(for: repository) : nil,
            working: change.comparison == .staged || (change.comparison.usesBase && !includeUncommitted) ? nil : SourceStamp(repository.directory + "/" + change.file.path)
        )
    }

    private func cachedDocument(for change: FileChange, in repository: Repository, baseline: String?, includeUncommitted: Bool) -> DiffDocument? {
        let key = diffCacheKey(for: change, in: repository, baseline: baseline, includeUncommitted: includeUncommitted)
        guard let cached = documentCache[key] else { return nil }
        documentCacheOrder.removeAll { $0 == key }
        documentCacheOrder.append(key)
        return cached.document
    }

    private func storeCachedDocument(_ loaded: DiffDocument, key cacheKey: DiffCacheKey) {
        let bytes = loaded.original.utf8.count + loaded.modified.utf8.count + (loaded.images?.bytes ?? 0)
        guard bytes <= 16 * 1024 * 1024 else { return }
        documentCacheBytes -= documentCache.removeValue(forKey: cacheKey)?.bytes ?? 0
        documentCacheOrder.removeAll { $0 == cacheKey }
        documentCache[cacheKey] = (loaded, bytes)
        documentCacheOrder.append(cacheKey)
        documentCacheBytes += bytes
        while documentCacheBytes > 16 * 1024 * 1024 || documentCacheOrder.count > 24 {
            let oldest = documentCacheOrder.removeFirst()
            documentCacheBytes -= documentCache.removeValue(forKey: oldest)?.bytes ?? 0
        }
    }

    /// Switches workspace, restoring any cached worktree snapshot immediately before revalidating Git state.
    /// Returns true when the restored snapshot already matches fresh Git status and needs no further reload.
    @discardableResult
    func openProject() async -> Bool {
        saveCurrentWorktreeSnapshot()
        let request = UUID()
        projectLoadRequest = request
        repositorySelectionTask?.cancel()
        repositorySelectionTask = nil
        repositorySelectionRequest = UUID()
        pendingRepositoryID = nil
        watcher = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskImmediate = false
        filter = ""
        guard let project else {
            activeWorktreeDirectory = nil
            repositories = []
            files = []
            selectedRepositoryID = nil
            selectedChangeID = nil
            document = nil
            isLoadingRepositories = false
            return false
        }
        let entry = repositoryCatalog.first { $0.registrationID == project.id }
        let remembered = entry.flatMap { selectedWorktrees[$0.id] }
        let requestedDirectory = entry?.worktrees.first(where: { $0.directory == remembered })?.directory ?? project.directory
        let restoredSnapshot = worktreeSnapshots[requestedDirectory]
        if let restoredSnapshot {
            activeWorktreeDirectory = requestedDirectory
            restoreWorktreeSnapshot(restoredSnapshot)
            isLoadingRepositories = false
        } else {
            isLoadingRepositories = true
        }
        defer { if projectLoadRequest == request { isLoadingRepositories = false } }
        do {
            let discovered = try await ProjectDiscovery.repositories(in: WorkspaceProject(id: requestedDirectory, name: entry?.name ?? project.name, directory: requestedDirectory))
            let cachedByID = Dictionary(uniqueKeysWithValues: (restoredSnapshot?.repositories ?? []).map { ($0.id, $0) })
            let seeded = discovered.map { repo -> Repository in
                if let prior = cachedByID[repo.id], !prior.gitDirectory.isEmpty, !prior.gitCommonDirectory.isEmpty {
                    var copy = repo
                    copy.gitDirectory = prior.gitDirectory
                    copy.gitCommonDirectory = prior.gitCommonDirectory
                    copy.name = prior.name
                    return copy
                }
                return repo
            }
            let summaries = try await summaries(for: seeded)
            try Task.checkCancellation()
            guard selectedProjectID == project.id, projectLoadRequest == request else { return false }
            activeWorktreeDirectory = requestedDirectory
            let targetRepoID = restoredSnapshot?.selectedRepositoryID.flatMap { savedID in
                summaries.contains(where: { $0.id == savedID }) ? savedID : nil
            } ?? summaries.first(where: { $0.directory == requestedDirectory })?.id ?? summaries.first?.id
            let newActive = summaries.first { $0.id == targetRepoID }
            let previousActive = restoredSnapshot?.repositories.first { $0.id == targetRepoID }
            let snapshotMatches = restoredSnapshot != nil
                && targetRepoID == selectedRepositoryID
                && !comparison.usesBase
                && newActive == previousActive
                && newActive.map(Self.workingStamps(for:)) == restoredSnapshot?.workingStamps
                && newActive.flatMap(Self.indexStamp(for:)) == restoredSnapshot?.indexStamp
            repositories = summaries
            if selectedRepositoryID != targetRepoID {
                selectedRepositoryID = targetRepoID
            }
            recordActiveStamps(for: newActive)
            projectError = nil
            watcher = RepositoryWatcher(repositories: summaries) { [weak self] immediate in
                Task { @MainActor [weak self] in self?.scheduleRefresh(immediate: immediate) }
            }
            return snapshotMatches
        } catch is CancellationError { return false }
        catch {
            if projectLoadRequest == request {
                if restoredSnapshot == nil {
                    activeWorktreeDirectory = nil
                    repositories = []
                    files = []
                    selectedRepositoryID = nil
                    selectedChangeID = nil
                    document = nil
                }
                projectError = error.localizedDescription
            }
            return false
        }
    }

    private func summaries(for repositories: [Repository]) async throws -> [Repository] {
        guard !repositories.isEmpty else { return [] }
        if repositories.count == 1, let single = repositories.first {
            do { return [try await GitService.status(single)] }
            catch is CancellationError { throw CancellationError() }
            catch {
                var failed = single
                failed.error = error.localizedDescription
                return [failed]
            }
        }
        // Sliding concurrency window avoids waiting on a slow repository in a fixed batch.
        return try await withThrowingTaskGroup(of: (Int, Repository).self) { group in
            let maxConcurrency = 6
            var nextIndex = 0
            func enqueue() {
                guard nextIndex < repositories.count else { return }
                let idx = nextIndex
                let repository = repositories[idx]
                nextIndex += 1
                group.addTask {
                    do { return (idx, try await GitService.status(repository)) }
                    catch is CancellationError { throw CancellationError() }
                    catch {
                        var failed = repository
                        failed.error = error.localizedDescription
                        return (idx, failed)
                    }
                }
            }
            for _ in 0..<min(maxConcurrency, repositories.count) { enqueue() }
            var indexed: [(Int, Repository)] = []
            indexed.reserveCapacity(repositories.count)
            for try await item in group {
                indexed.append(item)
                enqueue()
            }
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    func handleApplicationDidBecomeActive() {
        guard ready, pendingRepositoryID == nil, !fileActionInProgress, syncingRepositoryID == nil else { return }
        let now = ContinuousClock.now
        if let last = lastFocusRefreshAt, last.duration(to: now) < .milliseconds(250) { return }
        lastFocusRefreshAt = now
        if browsingProjects {
            if projectOrganization.sorting == "recent" {
                Task { [weak self] in await self?.refreshProjectActivity() }
            }
            return
        }
        guard selectedRepositoryID != nil else { return }
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskImmediate = false
        Task { [weak self] in await self?.refresh() }
    }

    private func scheduleRefresh(immediate: Bool = false) {
        // Coalesce rapid events; Git metadata (index/refs) uses a much shorter window than working-tree edits.
        if refreshing {
            pendingRefresh = true
            pendingRefreshImmediate = pendingRefreshImmediate || immediate
            return
        }
        // Never downgrade a pending immediate Git-metadata refresh to a slower working-tree debounce.
        if !immediate && refreshTask != nil && refreshTaskImmediate { return }
        refreshTask?.cancel()
        refreshTaskImmediate = immediate
        let delay: Duration = immediate ? .milliseconds(35) : .milliseconds(120)
        let activeGitDir = repository?.gitDirectory
        refreshTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            // If git is still writing index.lock, wait briefly so we observe the completed rename.
            if let activeGitDir, !activeGitDir.isEmpty, Darwin.access(activeGitDir + "/index.lock", F_OK) == 0 {
                do { try await Task.sleep(for: .milliseconds(50)) }
                catch { return }
            }
            guard let self else { return }
            self.refreshTask = nil
            self.refreshTaskImmediate = false
            await self.refresh()
        }
    }

    func refresh(discoverRepositories: Bool = false) async {
        if browsingProjects, projectOrganization.sorting == "recent" { await refreshProjectActivity(force: true); return }
        if pendingRepositoryID != nil {
            pendingRefresh = true
            return
        }
        if refreshing { pendingRefresh = true; return }
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskImmediate = false
        refreshing = true
        defer {
            refreshing = false
            if pendingRefresh {
                let immediate = pendingRefreshImmediate
                pendingRefresh = false
                pendingRefreshImmediate = false
                scheduleRefresh(immediate: immediate)
            }
        }
        if discoverRepositories { syncRemoteCache.removeAll() }
        let projectID = selectedProjectID
        let selectionRequest = repositorySelectionRequest
        let previousActive = repository
        let previousHeads = repositories.map(\.head)
        let previousWatched = repositories.map { [$0.directory, $0.gitDirectory, $0.gitCommonDirectory, $0.branch] }
        do {
            let summaries: [Repository]
            if !discoverRepositories, repositories.count > 1, let previousActive,
               let activeIndex = repositories.firstIndex(where: { $0.id == previousActive.id }) {
                // Prioritize the active repository so slow nested repos never delay staged/unstaged updates.
                let siblings = repositories.enumerated().filter { $0.offset != activeIndex }.map(\.element)
                async let siblingSummariesTask = self.summaries(for: siblings)
                let updatedActive: Repository
                do { updatedActive = try await GitService.status(previousActive) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    var failed = previousActive
                    failed.error = error.localizedDescription
                    updatedActive = failed
                }
                try Task.checkCancellation()
                guard projectID == selectedProjectID, selectionRequest == repositorySelectionRequest else { return }

                let newWorkingStamps = Self.workingStamps(for: updatedActive)
                let newIndexStamp = Self.indexStamp(for: updatedActive)
                let activeUnchanged = !comparison.usesBase
                    && updatedActive == previousActive
                    && newWorkingStamps == lastActiveWorkingStamps
                    && newIndexStamp == lastActiveIndexStamp
                    && (!files.isEmpty || updatedActive.changes.isEmpty)

                lastActiveWorkingStamps = newWorkingStamps
                lastActiveIndexStamp = newIndexStamp

                if !activeUnchanged {
                    var immediateRepos = repositories
                    immediateRepos[activeIndex] = updatedActive
                    repositories = immediateRepos
                    refreshVersion += 1
                    await loadFiles(); await loadDiff()
                    if reviewMode { await validateReview() }
                }

                let siblingSummaries = try await siblingSummariesTask
                try Task.checkCancellation()
                guard projectID == selectedProjectID, selectionRequest == repositorySelectionRequest else { return }
                var merged = siblingSummaries
                merged.insert(updatedActive, at: min(activeIndex, merged.count))
                summaries = merged
                let headsChanged = previousHeads != summaries.map(\.head)
                let watchedChanged = previousWatched != summaries.map { [$0.directory, $0.gitDirectory, $0.gitCommonDirectory, $0.branch] }
                if repositories != summaries { repositories = summaries }
                if watchedChanged {
                    watcher = RepositoryWatcher(repositories: summaries) { [weak self] immediate in
                        Task { @MainActor [weak self] in self?.scheduleRefresh(immediate: immediate) }
                    }
                }
                if headsChanged {
                    invalidateProjectActivity()
                    Task { [weak self] in await self?.refreshProjectActivity() }
                }
                if syncConfigurationStamps != repositorySyncConfigurationStamps {
                    await loadRepositorySyncState()
                }
                return
            }

            var discovered = repositories
            if discoverRepositories, let worktree = selectedCatalogWorktree {
                discovered = try await ProjectDiscovery.repositories(in: WorkspaceProject(id: worktree.id, name: repositoryTitle, directory: worktree.directory))
            }
            summaries = try await self.summaries(for: discovered)
            try Task.checkCancellation()
            guard projectID == selectedProjectID, selectionRequest == repositorySelectionRequest else { return }
            let headsChanged = previousHeads != summaries.map(\.head)
            let watchedChanged = previousWatched != summaries.map { [$0.directory, $0.gitDirectory, $0.gitCommonDirectory, $0.branch] }
            let activeID = summaries.contains(where: { $0.id == selectedRepositoryID }) ? selectedRepositoryID : summaries.first?.id
            let newActive = summaries.first { $0.id == activeID }
            let newWorkingStamps = newActive.map(Self.workingStamps(for:)) ?? [:]
            let newIndexStamp = newActive.flatMap(Self.indexStamp(for:))

            repositories = summaries
            if selectedRepositoryID != activeID { selectedRepositoryID = activeID }
            if watchedChanged {
                watcher = RepositoryWatcher(repositories: summaries) { [weak self] immediate in
                    Task { @MainActor [weak self] in self?.scheduleRefresh(immediate: immediate) }
                }
            }

            let activeUnchanged = !discoverRepositories
                && !comparison.usesBase
                && activeID == previousActive?.id
                && newActive == previousActive
                && newWorkingStamps == lastActiveWorkingStamps
                && newIndexStamp == lastActiveIndexStamp
                && (!files.isEmpty || (newActive?.changes.isEmpty ?? true))

            lastActiveWorkingStamps = newWorkingStamps
            lastActiveIndexStamp = newIndexStamp

            if !activeUnchanged {
                refreshVersion += 1
                await loadFiles(); await loadDiff()
                if reviewMode { await validateReview() }
            }
            if headsChanged {
                invalidateProjectActivity()
                Task { [weak self] in await self?.refreshProjectActivity() }
            }
            if discoverRepositories || syncConfigurationStamps != repositorySyncConfigurationStamps {
                await loadRepositorySyncState(force: discoverRepositories)
            }
        } catch is CancellationError { }
        catch { projectError = error.localizedDescription }
    }

    func loadFiles() async {
        restoreComparisonPreference()
        let include = includeUncommitted
        let loadRequest = UUID()
        fileLoadRequest = loadRequest
        guard let repository else { files = []; selectedChangeID = nil; return }
        isLoadingFiles = true
        fileError = nil
        defer { if fileLoadRequest == loadRequest { isLoadingFiles = false } }
        let request = fileListKey
        do {
            let baseline = try await GitService.comparisonBase(comparison, reference: baselineReference, in: repository)
            let loaded = try await GitService.files(in: repository, comparison: comparison, baseline: baseline, includeUncommitted: include)
            try Task.checkCancellation()
            guard fileLoadRequest == loadRequest, request == fileListKey else { return }
            resolvedBaseline = baseline
            files = loaded
            if !changeSections.flatMap(\.changes).contains(where: { $0.id == selectedChangeID }) {
                selectedChangeID = visibleSections.first?.changes.first?.id
            }
            statisticsTask?.cancel()
            let sections = changeSections
            statisticsTask = Task { [weak self] in
                do {
                    let statistics = try await Self.loadAllLineStatistics(in: repository, sections: sections, baseline: baseline, includeUncommitted: include)
                    try Task.checkCancellation()
                    guard let self, self.fileLoadRequest == loadRequest, self.fileListKey == request else { return }
                    // Keep the last counts visible during refresh, then replace every scope together.
                    if self.lineStatistics != statistics { self.lineStatistics = statistics }
                    if !self.reviewMode {
                        if GitService.comparisonTarget(self.comparison, in: repository, includeUncommitted: include) == nil {
                            self.buildCountsRequestKey = nil
                        }
                        self.scheduleBuildCounts()
                    }
                } catch { return }
            }
        } catch is CancellationError { return }
        catch {
            guard fileLoadRequest == loadRequest, request == fileListKey else { return }
            files = []
            selectedChangeID = nil
            fileError = error.localizedDescription
        }
    }

    func loadDiff() async {
        let loadRequest = UUID()
        diffLoadRequest = loadRequest
        guard let repository, let change = selectedChange else {
            document = nil
            isLoadingDiff = false
            return
        }
        let request = diffKey
        if let cached = cachedDocument(for: change, in: repository, baseline: resolvedBaseline, includeUncommitted: includeUncommitted) {
            document = cached
            isLoadingDiff = false
            diffError = nil
            return
        }
        isLoadingDiff = true
        diffError = nil
        defer { if diffLoadRequest == loadRequest { isLoadingDiff = false } }
        do {
            let key = diffCacheKey(for: change, in: repository, baseline: resolvedBaseline, includeUncommitted: includeUncommitted)
            let loaded = try await GitService.document(change.file, in: repository, comparison: change.comparison, baseline: resolvedBaseline, includeUncommitted: includeUncommitted)
            try Task.checkCancellation()
            guard diffLoadRequest == loadRequest, request == diffKey else { return }
            if loaded != document { document = loaded }
            if key == diffCacheKey(for: change, in: repository, baseline: resolvedBaseline, includeUncommitted: includeUncommitted) {
                storeCachedDocument(loaded, key: key)
            }
        } catch is CancellationError { return }
        catch {
            guard diffLoadRequest == loadRequest, request == diffKey else { return }
            document = nil
            diffError = error.localizedDescription
        }
    }

    func navigate(_ direction: Int) {
        navigationDirection = direction
        navigationRequest += 1
    }

    func revealFile() {
        guard let repository, let file = selectedFile else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: repository.directory).appendingPathComponent(file.path)])
    }

    private struct Preferences: Codable {
        let theme: String
        var repositories: [WorkspaceProject]? = nil
        var repositoryDirectory: String? = nil
        var selectedWorktrees: [String: String]? = nil
        var projects: [WorkspaceProject]? = nil
        var projectDirectory: String? = nil
        var organization: ProjectOrganization? = nil
        var excludeTestFilesFromLineCounts: Bool? = nil
        var buildMode: Bool? = nil
        var comparisonPreferences: [String: ComparisonPreference]? = nil
    }

    func savePreferences() {
        do {
            try ControlPaths.preparePrivateDirectory(dataDirectory)
            let data = try JSONEncoder().encode(Preferences(theme: theme.rawValue, repositories: manualProjects, repositoryDirectory: preferredProjectDirectory, selectedWorktrees: selectedWorktrees, organization: projectOrganization,
                                                           excludeTestFilesFromLineCounts: excludeTestFilesFromLineCounts, buildMode: buildMode, comparisonPreferences: comparisonPreferences))
            let destination = dataDirectory.appendingPathComponent("preferences.json")
            let pending = dataDirectory.appendingPathComponent("Pending-preferences-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: pending) }
            guard FileManager.default.createFile(atPath: pending.path, contents: data, attributes: [.posixPermissions: 0o600]),
                  rename(pending.path, destination.path) == 0 else { throw ControlError("Couldn't save local preferences.") }
        } catch { controlError = error.localizedDescription }
    }
}
