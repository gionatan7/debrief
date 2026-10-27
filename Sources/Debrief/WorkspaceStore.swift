// Main-actor selection state; Git and process work is performed asynchronously.
import AppKit
import Observation
import DebriefControl

@MainActor @Observable
final class WorkspaceStore {
    var projects: [WorkspaceProject] = []
    var selectedProjectID: String?
    var repositories: [Repository] = []
    var selectedRepositoryID: String? {
        didSet { if oldValue != selectedRepositoryID { clearSelection() } }
    }
    var files: [ChangedFile] = [] {
        didSet { if oldValue != files { updateFileSections() } }
    }
    var selectedChangeID: FileChange.ID? {
        didSet {
            if oldValue != selectedChangeID {
                document = nil
                diffError = nil
            }
        }
    }
    var document: DiffDocument?
    var comparison: Comparison = .combined {
        didSet { if oldValue != comparison { clearSelection() } }
    }
    var baselineInput = "HEAD~1"
    var baselineReference = "HEAD~1" {
        didSet { if oldValue != baselineReference { clearSelection() } }
    }
    var resolvedBaseline: String?
    var filter = "" {
        didSet { if oldValue != filter { updateVisibleSections() } }
    }
    var theme: ReviewTheme = .cobalt2 {
        didSet { savePreferences() }
    }
    var fileTree = false
    var unified = false
    var wrap = false
    var collapseUnchanged = true
    var isLoadingProjects = false
    var isLoadingRepositories = false
    var isLoadingFiles = false
    var isLoadingDiff = false
    var projectError: String?
    var fileError: String?
    var diffError: String?
    var refreshVersion = 0
    var navigationRequest = 0
    var navigationDirection = 1
    var reviewMode = false
    var reviewTab = "diff"
    var reviewCommentsExpanded = true
    var selectedReviewEvidenceID: String?
    var reviewSummaries: [ReviewSummary] = []
    var activeReview: ReviewRecord?
    var selectedProposalID: String?
    var selectedReviewFileID: String?
    var reviewDocument: DiffDocument?
    var reviewValidation: ReviewValidation?
    var reviewError: String?
    var selectedReviewBlockID: String?
    var reviewFocusLine: Int?
    var reviewFocusRequest = 0
    @ObservationIgnored var reviewRequest = 0
    var ready = false
    var controlError: String?
    var storageInventory: StorageInventory?
    var storageBusy = false
    var storageError: String?
    var storageFeedback: String?
    var contextFeedback: String?
    var preparedContext: (id: String, value: CopiedContext)?
    @ObservationIgnored var maintenanceTask: Task<Void, Never>?
    @ObservationIgnored let reviewLibrary: ReviewLibrary
    @ObservationIgnored private let dataDirectory: URL
    @ObservationIgnored private var preferredProjectDirectory: String?
    @ObservationIgnored private var booting = false

    @ObservationIgnored private var watcher: RepositoryWatcher?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var pendingRefresh = false
    @ObservationIgnored private var manualProjects: [WorkspaceProject] = []
    @ObservationIgnored private let initialDirectory: String?
    private(set) var changeSections: [ChangeSection] = []
    private(set) var visibleFiles: [ChangedFile] = []
    private(set) var visibleSections: [ChangeSection] = []
    private var changesByID: [FileChange.ID: FileChange] = [:]
    @ObservationIgnored private var documentCache: [DiffCacheKey: (document: DiffDocument, bytes: Int)] = [:]
    @ObservationIgnored private var documentCacheOrder: [DiffCacheKey] = []
    @ObservationIgnored private var documentCacheBytes = 0

    private struct SourceStamp: Hashable {
        let modified: Date?
        let size: UInt64
        let inode: UInt64

        init?(_ path: String) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
            modified = attributes[.modificationDate] as? Date
            size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }
    }

    private struct DiffCacheKey: Hashable {
        let repository: String
        let change: FileChange.ID
        let revision: String?
        let index: SourceStamp?
        let working: SourceStamp?
    }

    init(dataDirectory: URL = ControlPaths.directory) {
        self.dataDirectory = dataDirectory
        reviewLibrary = ReviewLibrary(directory: dataDirectory)
        if let data = try? Data(contentsOf: dataDirectory.appendingPathComponent("preferences.json")),
           let preferences = try? JSONDecoder().decode(Preferences.self, from: data) {
            theme = ReviewTheme(rawValue: preferences.theme) ?? .cobalt2
            manualProjects = preferences.projects
            projects = preferences.projects
            preferredProjectDirectory = preferences.projectDirectory
        }
        let arguments = ProcessInfo.processInfo.arguments
        if let flag = arguments.firstIndex(of: "--workspace"), arguments.indices.contains(flag + 1) {
            initialDirectory = arguments[flag + 1]
        } else { initialDirectory = nil }
    }

    deinit { maintenanceTask?.cancel() }

    var project: WorkspaceProject? { projects.first { $0.id == selectedProjectID } }
    var repository: Repository? { repositories.first { $0.id == selectedRepositoryID } }
    var selectedChange: FileChange? { selectedChangeID.flatMap { changesByID[$0] } }
    var selectedFile: ChangedFile? { selectedChange?.file }
    var fileListKey: String { "\(selectedRepositoryID ?? "")|\(comparison.rawValue)|\(baselineReference)|\(refreshVersion)" }
    var diffKey: String { "\(fileListKey)|\(selectedChangeID?.comparison.rawValue ?? "")|\(selectedChangeID?.path ?? "")|\(resolvedBaseline ?? "")" }

    private func clearSelection() {
        documentCache.removeAll()
        documentCacheOrder.removeAll()
        documentCacheBytes = 0
        files = []
        selectedChangeID = nil
        document = nil
        isLoadingDiff = false
        resolvedBaseline = nil
        fileError = nil
        diffError = nil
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

    /// Refreshes the Taskport catalog while retaining manually opened folders.
    func loadProjects() async {
        isLoadingProjects = true
        defer { isLoadingProjects = false }
        do {
            let imported: [WorkspaceProject]
            if ProcessInfo.processInfo.environment["DEBRIEF_IMPORT_TASKPORT"] == "0" { imported = [] }
            else { imported = try await ProjectDiscovery.taskportProjects() }
            try Task.checkCancellation()
            let directories = Set(imported.map(\.directory))
            projects = imported + manualProjects.filter { !directories.contains($0.directory) }
            projectError = nil
        } catch is CancellationError { return }
        catch { projects = manualProjects; projectError = manualProjects.isEmpty ? error.localizedDescription : nil }
        if let initialDirectory, !projects.contains(where: { $0.directory == initialDirectory }) {
            appendFolder(URL(fileURLWithPath: initialDirectory))
        }
        if selectedProjectID == nil {
            selectedProjectID = projects.first(where: { $0.directory == initialDirectory })?.id ?? projects.first(where: { $0.directory == preferredProjectDirectory })?.id ?? projects.first?.id
        }
    }

    func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open"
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
        selectedProjectID = project.id
        projectError = nil
        savePreferences()
    }

    /// GUI bindings and the local control API share these navigation actions.
    func startup() async {
        if ready || booting { return }
        booting = true
        defer { booting = false; ready = true }
        await loadProjects()
        await openProject(); await loadFiles(); await loadDiff(); await reloadReviews()
        startRetentionCleanup()
    }

    func selectProject(_ id: String?) async {
        reviewMode = false
        selectedProjectID = id
        preferredProjectDirectory = project?.directory
        savePreferences()
        await openProject(); await loadFiles(); await loadDiff()
    }

    func openPath(_ path: String) async throws {
        guard path.hasPrefix("/"), (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw ControlError("Choose an existing absolute directory.")
        }
        appendFolder(URL(fileURLWithPath: path))
        await selectProject(selectedProjectID)
    }

    func selectRepository(_ id: String?) async {
        reviewMode = false
        selectedRepositoryID = id
        await loadFiles(); await loadDiff()
    }

    func selectChange(_ id: FileChange.ID?) async {
        selectedChangeID = id
        await loadDiff()
    }

    func selectComparison(_ value: Comparison, baseline: String? = nil) async {
        reviewMode = false
        comparison = value
        if let baseline { baselineInput = baseline; baselineReference = baseline }
        await loadFiles(); await loadDiff()
    }

    func reloadReviews() async {
        do { reviewSummaries = try await reviewLibrary.list() }
        catch { reviewError = error.localizedDescription }
    }

    func showReview(_ id: String, proposalID: String? = nil, fileID: String? = nil) async throws {
        reviewRequest += 1
        let request = reviewRequest
        var record = try await reviewLibrary.load(id)
        let returningToReview = !reviewMode
        var sourceError: String?
        if repository?.id != record.repository {
            do {
                if repositories.contains(where: { $0.id == record.repository }) { await selectRepository(record.repository) }
                else { try await openPath(record.repository) }
            } catch { sourceError = "Source workspace unavailable. Captured files are still available." }
        }
        record = try await reviewLibrary.load(id)
        guard request == reviewRequest else { throw CancellationError() }
        if let proposalID, !record.proposals.contains(where: { $0.id == proposalID }) { throw ControlError("Proposal not found.") }
        reviewMode = true
        activeReview = record
        selectedProposalID = proposalID
        selectedReviewFileID = fileID ?? reviewFiles.first?.id
        let needsValidation = returningToReview || reviewValidation?.reviewID != record.id || reviewValidation?.revision != record.revision
        if needsValidation { reviewValidation = nil }
        reviewError = sourceError
        try await loadReviewDocument()
        if needsValidation { await validateReview() }
    }

    var reviewFiles: [ReviewFile] {
        guard let review = activeReview else { return [] }
        guard let proposal = review.proposals.first(where: { $0.id == selectedProposalID }) else { return review.files }
        let blocks = Set(proposal.blockIDs)
        return review.files.filter { $0.blocks.contains { blocks.contains($0.id) } }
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
        await reloadReviews()
        if activeReview?.id == record.id {
            let proposal = record.proposals.contains(where: { $0.id == selectedProposalID }) ? selectedProposalID : nil
            do { try await showReview(record.id, proposalID: proposal, fileID: selectedReviewFileID) }
            catch is CancellationError { }
            catch { reviewError = error.localizedDescription }
        }
    }

    /// Switches workspace, releasing its old watcher before discovering linked repositories.
    func openProject() async {
        watcher = nil
        refreshTask?.cancel()
        repositories = []
        files = []
        selectedRepositoryID = nil
        selectedChangeID = nil
        document = nil
        filter = ""
        guard let project else { return }
        isLoadingRepositories = true
        defer { isLoadingRepositories = false }
        do {
            let discovered = try await ProjectDiscovery.repositories(in: project)
            let summaries = try await summaries(for: discovered)
            try Task.checkCancellation()
            guard selectedProjectID == project.id else { return }
            repositories = summaries
            selectedRepositoryID = summaries.first(where: { !$0.changes.isEmpty })?.id ?? summaries.first?.id
            projectError = nil
            watcher = RepositoryWatcher(repositories: summaries) { [weak self] in
                Task { @MainActor [weak self] in self?.scheduleRefresh() }
            }
        } catch is CancellationError { return }
        catch { projectError = error.localizedDescription }
    }

    private func summaries(for repositories: [Repository]) async throws -> [Repository] {
        // Small batches avoid spawning a process for every repository at once.
        var results: [Repository] = []
        for start in stride(from: 0, to: repositories.count, by: 4) {
            let batch = repositories[start..<min(start + 4, repositories.count)]
            let summaries = try await withThrowingTaskGroup(of: Repository.self) { group in
                for repository in batch {
                    group.addTask {
                        do { return try await GitService.status(repository) }
                        catch is CancellationError { throw CancellationError() }
                        catch {
                            var failed = repository
                            failed.error = error.localizedDescription
                            return failed
                        }
                    }
                }
                var values: [Repository] = []
                for try await value in group { values.append(value) }
                return values
            }
            let byID = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0) })
            results += batch.compactMap { byID[$0.id] }
        }
        return results
    }

    private func scheduleRefresh() {
        // Debounce pending work; events arriving during a refresh queue one follow-up.
        if refreshing { pendingRefresh = true; return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) }
            catch { return }
            guard let self else { return }
            self.refreshTask = nil
            await self.refresh()
        }
    }

    func refresh() async {
        if refreshing { pendingRefresh = true; return }
        refreshing = true
        defer {
            refreshing = false
            if pendingRefresh { pendingRefresh = false; scheduleRefresh() }
        }
        let projectID = selectedProjectID
        do {
            let summaries = try await summaries(for: repositories)
            try Task.checkCancellation()
            guard projectID == selectedProjectID else { return }
            repositories = summaries
            refreshVersion += 1
            await loadFiles(); await loadDiff()
            if reviewMode { await validateReview() }
        } catch is CancellationError { }
        catch { projectError = error.localizedDescription }
    }

    func loadFiles() async {
        guard let repository else { files = []; selectedChangeID = nil; return }
        isLoadingFiles = true
        fileError = nil
        defer { isLoadingFiles = false }
        do {
            let baseline = comparison == .baseline ? try await GitService.resolve(baselineReference, in: repository) : nil
            let loaded = try await GitService.files(in: repository, comparison: comparison, baseline: baseline)
            try Task.checkCancellation()
            guard selectedRepositoryID == repository.id else { return }
            resolvedBaseline = baseline
            files = loaded
            if !changeSections.flatMap(\.changes).contains(where: { $0.id == selectedChangeID }) {
                selectedChangeID = visibleSections.first?.changes.first?.id
            }
        } catch is CancellationError { return }
        catch {
            files = []
            selectedChangeID = nil
            fileError = error.localizedDescription
        }
    }

    func loadDiff() async {
        guard let repository, let change = selectedChange else {
            document = nil
            isLoadingDiff = false
            return
        }
        let request = diffKey
        let cacheKey = DiffCacheKey(repository: repository.directory, change: change.id,
                                   revision: change.comparison == .baseline ? resolvedBaseline : repository.head,
                                   index: repository.gitDirectory.isEmpty ? nil : SourceStamp(repository.gitDirectory + "/index"),
                                   working: change.comparison == .staged ? nil : SourceStamp(repository.directory + "/" + change.file.path))
        if let cached = documentCache[cacheKey] {
            documentCacheOrder.removeAll { $0 == cacheKey }
            documentCacheOrder.append(cacheKey)
            document = cached.document
            isLoadingDiff = false
            diffError = nil
            return
        }
        isLoadingDiff = true
        diffError = nil
        defer { if request == diffKey { isLoadingDiff = false } }
        do {
            let loaded = try await GitService.document(change.file, in: repository, comparison: change.comparison, baseline: resolvedBaseline)
            try Task.checkCancellation()
            guard request == diffKey else { return }
            if loaded != document { document = loaded }
            let bytes = loaded.original.utf8.count + loaded.modified.utf8.count
            if bytes <= 8 * 1024 * 1024 {
                documentCacheBytes -= documentCache.removeValue(forKey: cacheKey)?.bytes ?? 0
                documentCacheOrder.removeAll { $0 == cacheKey }
                documentCache[cacheKey] = (loaded, bytes)
                documentCacheOrder.append(cacheKey)
                documentCacheBytes += bytes
                while documentCacheBytes > 8 * 1024 * 1024 || documentCacheOrder.count > 12 {
                    let oldest = documentCacheOrder.removeFirst()
                    documentCacheBytes -= documentCache.removeValue(forKey: oldest)?.bytes ?? 0
                }
            }
        } catch is CancellationError { return }
        catch {
            guard request == diffKey else { return }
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
        let projects: [WorkspaceProject]
        let projectDirectory: String?
    }

    private func savePreferences() {
        do {
            try ControlPaths.preparePrivateDirectory(dataDirectory)
            let data = try JSONEncoder().encode(Preferences(theme: theme.rawValue, projects: manualProjects, projectDirectory: preferredProjectDirectory))
            let destination = dataDirectory.appendingPathComponent("preferences.json")
            let pending = dataDirectory.appendingPathComponent("Pending-preferences-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: pending) }
            guard FileManager.default.createFile(atPath: pending.path, contents: data, attributes: [.posixPermissions: 0o600]),
                  rename(pending.path, destination.path) == 0 else { throw ControlError("Couldn't save local preferences.") }
        } catch { controlError = error.localizedDescription }
    }
}
