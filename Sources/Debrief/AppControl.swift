import AppKit
import Foundation
import DebriefControl

@MainActor final class AppControl {
    private let store: WorkspaceStore
    private var server: ControlServer?
    private var mutating = false

    init(store: WorkspaceStore, startServer: Bool = true) {
        self.store = store
        if startServer {
            do {
                server = try ControlServer(directory: ControlPaths.directory) { [weak self] request in
                    guard let self else { return .failure("Debrief has closed.") }
                    return await self.respond(request)
                }
            } catch { store.controlError = error.localizedDescription }
        }
    }

    func respond(_ request: ControlRequest) async -> ControlResponse {
        guard request.version == 1 else { return .failure("Unsupported control protocol version.", code: "version_mismatch") }
        let reads: Set<String> = ["status", "capabilities", "repositories.list", "groups.list", "worktrees.list", "sync.status", "changes.list", "changes.show", "changes.content", "view.get", "reviews.list", "reviews.files", "reviews.blocks", "reviews.content", "reviews.template", "reviews.proposal", "reviews.evidence", "reviews.patch", "operations.status", "storage.status", "storage.reviews", "context.read"]
        let mutation = !reads.contains(request.operation)
        if mutation && mutating { return .failure("Another control action is in progress. Inspect status and retry.", code: "busy") }
        if mutation { mutating = true }
        defer { if mutation { mutating = false } }
        do {
            let result = try await handle(request)
            if ["repositories.open", "repositories.select", "worktrees.select", "changes.select", "view.set", "navigate.next", "navigate.previous", "navigate.repositories", "reviews.show", "reviews.focus", "reviews.next-comment", "reviews.previous-comment"].contains(request.operation)
                || (["reviews.capture", "reviews.update", "reviews.scope"].contains(request.operation) && request.arguments["show"] != "false") {
                store.presentMainWindow?()
            }
            let failures = result["errors"] ?? result["cleanup"]?["errors"]
            if case .array(let errors) = failures, !errors.isEmpty {
                var response = ControlResponse.failure("Cleanup was incomplete. Inspect result.errors or result.cleanup.errors.", code: "cleanup_incomplete")
                response.result = result
                return response
            }
            return ControlResponse(result: result)
        }
        catch {
            if !(error is CancellationError) {
                let value = error as NSError
                DiagnosticLog.shared.error("control.failed", fields: ["operation": String(request.operation.prefix(64)), "domain": value.domain, "code": String(value.code)])
            }
            return .failure(error.localizedDescription, code: error is GitUnavailableError ? "git_unavailable" : "operation_failed")
        }
    }

    private func handle(_ request: ControlRequest) async throws -> JSONValue {
        let args = request.arguments
        if let value = args["include-uncommitted"], !["true", "false"].contains(value) { throw ControlError("--include-uncommitted must be true or false.") }
        func required(_ name: String) throws -> String {
            guard let value = args[name], !value.isEmpty else { throw ControlError("Missing --\(name) or \(name) ID.") }
            return value
        }
        func comparison(_ fallback: Comparison) throws -> Comparison {
            guard let value = args["comparison"] else { return fallback }
            guard let scope = Self.comparison(value) else { throw ControlError("Comparison must be combined, staged, unstaged, or baseline.") }
            return scope
        }
        switch request.operation {
        case "status":
            return .object(["protocolVersion": .number(1), "processID": .number(Double(ProcessInfo.processInfo.processIdentifier)),
                            "appPath": .string(Bundle.main.bundleURL.path), "ready": .bool(store.ready), "busy": .bool(mutating),
                            "repositoryID": store.selectedCatalogRepository.map { .string($0.id) } ?? .null,
                            "worktreeID": store.selectedRepositoryID.map(JSONValue.string) ?? .null,
                            "reviewID": (store.activeReview?.id).map(JSONValue.string) ?? .null,
                            "view": try viewState(), "controlError": store.controlError.map(JSONValue.string) ?? .null])
        case "capabilities":
            return .object(["protocolVersion": .number(1), "reviewSchemaVersion": .number(1),
                            "features": .array(["repositories", "worktrees", "changes", "view", "navigation", "review-capture", "commit-proposals", "what-why", "screenshots", "review-lifecycle", "progressive-reviews", "optional-ui-screenshots", "block-summaries", "revision-conflicts", "idempotency", "patch-replay", "pagination", "storage-retention", "purge-preview", "context-prompts", "diagnostics"].map(JSONValue.string)),
                            "limits": .object(["messageBytes": .number(Double(LocalControl.maximumMessage)), "captureFiles": .number(512), "captureTextBytes": .number(67_108_864), "screenshotPixels": .number(16_777_216)])])
        case "repositories.list":
            await store.refreshRepositoryCatalog()
            return try page(store.organizedRepositoryCatalog(all: true), args: args)
        case "repositories.import":
            struct Location: Decodable { let directory: String }
            let locations = try JSONDecoder().decode([Location].self, from: input(request))
            try store.importProjects(locations.map { WorkspaceProject(id: $0.directory, name: URL(fileURLWithPath: $0.directory).lastPathComponent, directory: $0.directory) })
            await store.refreshRepositoryCatalog(force: true)
            return try page(store.organizedRepositoryCatalog(all: true), args: args)
        case "repositories.organize":
            if let sorting = args["sort"] {
                guard ["manual", "name", "recent"].contains(sorting) else { throw ControlError("Sort must be manual, name, or recent.") }
                store.setProjectSorting(sorting)
            }
            if let grouped = args["grouped"] {
                guard ["true", "false"].contains(grouped) else { throw ControlError("Grouped must be true or false.") }
                store.setProjectsGrouped(grouped == "true")
            }
            if store.projectOrganization.sorting == "recent" { await store.refreshProjectActivity() }
            return try .encode(store.projectOrganization)
        case "repositories.update":
            let id = try required("repository")
            guard let entry = store.repositoryCatalog.first(where: { $0.id == id }) else { throw ControlError("Repository not found.") }
            try await store.updateProject(entry.registrationID, name: entry.name, directory: required("directory"))
            await store.refreshRepositoryCatalog(force: true)
            return try page(store.organizedRepositoryCatalog(all: true), args: args)
        case "repositories.remove":
            try await store.removeCatalogRepository(required("repository"))
            return try page(store.organizedRepositoryCatalog(all: true), args: args)
        case "repositories.group":
            guard let entry = store.repositoryCatalog.first(where: { $0.id == args["repository"] }) else { throw ControlError("Repository not found.") }
            let group = try required("group")
            guard group == "none" || store.projectOrganization.groups.contains(where: { $0.id == group }) else { throw ControlError("Group not found.") }
            store.assignProject(entry.directory, groupID: group == "none" ? nil : group)
            return try .encode(store.projectOrganization)
        case "groups.list": return try .encode(store.projectOrganization.groups)
        case "groups.add", "groups.rename":
            let name = try required("name").trimmingCharacters(in: .whitespacesAndNewlines)
            let id = request.operation == "groups.rename" ? try required("group") : nil
            guard !name.isEmpty, name.count <= 80,
                  !store.projectOrganization.groups.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }),
                  id == nil || store.projectOrganization.groups.contains(where: { $0.id == id }) else { throw ControlError("Use an existing group and a unique name of 1–80 characters.") }
            store.saveProjectGroup(id: id, name: name)
            return try .encode(store.projectOrganization.groups)
        case "groups.remove":
            let id = try required("group")
            guard store.projectOrganization.groups.contains(where: { $0.id == id }) else { throw ControlError("Group not found.") }
            store.removeProjectGroup(id)
            return try .encode(store.projectOrganization.groups)
        case "repositories.reload":
            await store.loadProjects()
            if let error = store.gitUnavailable { throw error }
            return try page(store.organizedRepositoryCatalog(all: true), args: args)
        case "repositories.open":
            try await store.openPath(required("directory"))
            return try viewState()
        case "repositories.select":
            try await store.selectCatalogRepository(required("repository"))
            return try viewState()
        case "worktrees.list":
            await store.refreshRepositoryCatalog(force: true)
            guard let entry = store.repositoryCatalog.first(where: { $0.id == (args["repository"] ?? store.selectedCatalogRepository?.id) }) else { throw ControlError("Repository not found. Read repositories list.") }
            return try page(entry.worktrees, args: args)
        case "worktrees.select":
            try await store.selectWorktree(required("worktree"))
            return try viewState()
        case "sync.status":
            return try .encode(await GitService.syncState(in: selectedRepository(args["repository"])))
        case "sync.fetch", "sync.pull", "sync.push":
            guard let action = RepositorySyncAction(rawValue: String(request.operation.dropFirst(5))) else { throw ControlError("Unknown sync action.") }
            let repository = try await selectedRepository(args["repository"])
            return try .encode(await store.synchronizeRepository(action, repository: repository))
        case "changes.list":
            let repository = try await selectedRepository(args["repository"])
            let scope = try comparison(store.comparison)
            var reference = args["baseline"] ?? store.baselineReference
            if args["baseline"] == nil, scope == .branch, store.repository?.id != repository.id || store.comparison != scope { reference = await GitService.defaultComparisonBase(in: repository) }
            let baseline = try await GitService.comparisonBase(scope, reference: reference, in: repository)
            let files = try await GitService.files(in: repository, comparison: scope, baseline: baseline, includeUncommitted: args["include-uncommitted"].map { $0 == "true" } ?? (store.repository?.id == repository.id && store.comparison == scope ? store.includeUncommitted : false))
            let rows = ChangeSection.sections(for: files, comparison: scope).flatMap(\.changes).map { ChangeInfo($0) }
            return try page(rows, args: args)
        case "changes.select":
            let path = try required("path")
            let scope = try comparison(.unstaged)
            guard scope != .combined else { throw ControlError("Select a staged, unstaged, or baseline row from changes list.") }
            if let id = args["repository"] {
                let repository = try await selectedRepository(id)
                if store.selectedRepositoryID != repository.id {
                    if store.repositories.contains(where: { $0.id == repository.id }) {
                        await store.selectRepository(repository.id)
                    } else if store.repositoryCatalog.contains(where: { $0.worktrees.contains { $0.id == repository.id } }) {
                        try await store.selectWorktree(repository.id)
                    } else { try await store.openPath(repository.id) }
                }
            }
            if store.comparison != scope || args["baseline"] != nil || args["include-uncommitted"] != nil { await store.selectComparison(scope, baseline: args["baseline"], includeUncommitted: args["include-uncommitted"].map { $0 == "true" }) }
            guard let change = store.changeSections.flatMap(\.changes).first(where: { $0.file.path == path && $0.comparison == scope }) else { throw ControlError("Change not found. Read changes list and preserve its comparison.") }
            store.reviewMode = false
            await store.selectChange(change.id)
            if let error = store.diffError { throw ControlError(error) }
            return try viewState()
        case "changes.show":
            guard let document = store.document else { return .null }
            return .object(["path": .string(document.path), "originalLabel": .string(document.originalLabel), "modifiedLabel": .string(document.modifiedLabel),
                            "originalBytes": .number(Double(document.images?.original?.data.count ?? document.original.utf8.count)), "modifiedBytes": .number(Double(document.images?.modified?.data.count ?? document.modified.utf8.count)),
                            "isImage": .bool(document.images != nil), "lineStatistics": try store.selectedFileStatistics.map(JSONValue.encode) ?? .null,
                            "notice": document.notice.map(JSONValue.string) ?? .null])
        case "view.get": return try viewState()
        case "changes.content":
            guard let document = store.document else { throw ControlError("Select a changed file first.") }
            let side = try required("side")
            guard ["before", "after"].contains(side) else { throw ControlError("Side must be before or after.") }
            return try textPage(side == "before" ? document.original : document.modified, args: args)
        case "view.set":
            if let theme = args["theme"], ReviewTheme(rawValue: theme) == nil { throw ControlError("Unknown theme.") }
            if let layout = args["layout"], !["split", "unified"].contains(layout) { throw ControlError("Layout must be split or unified.") }
            if let browse = args["browse"], !["changes", "reviews"].contains(browse) { throw ControlError("Browse must be changes or reviews.") }
            if let tab = args["review-tab"], !["diff", "screenshots"].contains(tab) { throw ControlError("Review tab must be diff or screenshots.") }
            for key in ["tree", "wrap", "collapse", "comments", "exclude-tests", "build", "include-uncommitted"] where args[key] != nil {
                guard ["true", "false"].contains(args[key]!) else { throw ControlError("--\(key) must be true or false.") }
            }
            let scope = try comparison(store.comparison)
            if let value = args["theme"] { store.theme = ReviewTheme(rawValue: value)! }
            if let value = args["layout"] { store.unified = value == "unified" }
            if let value = args["tree"] { store.fileTree = value == "true" }
            if let value = args["wrap"] { store.wrap = value == "true" }
            if let value = args["collapse"] { store.collapseUnchanged = value == "true" }
            if let value = args["comments"] { store.reviewCommentsExpanded = value == "true" }
            if let value = args["exclude-tests"] { store.excludeTestFilesFromLineCounts = value == "true" }
            if let value = args["build"] { store.buildMode = value == "true" }
            if let value = args["filter"] { store.filter = value }
            if args["comparison"] != nil || args["baseline"] != nil || args["include-uncommitted"] != nil { await store.selectComparison(scope, baseline: args["baseline"], includeUncommitted: args["include-uncommitted"].map { $0 == "true" }) }
            if let value = args["browse"] { await store.setReviewMode(value == "reviews") }
            if let value = args["review-tab"] { store.reviewTab = value }
            return try viewState()
        case "navigate.next", "navigate.previous":
            store.navigate(request.operation == "navigate.next" ? 1 : -1); return try viewState()
        case "navigate.repositories": store.showProjects(); return try viewState()
        case "refresh": await store.refresh(discoverRepositories: true); await store.reloadReviews(); return try viewState()
        case "reveal": store.revealFile(); return .object(["requested": .bool(true)])
        case "quit":
            DiagnosticLog.shared.requestQuit(source: "control", peerProcessID: request.peerProcessID)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { NSApplication.shared.terminate(nil) }
            return .object(["state": .string("quit_requested")])
        case "reviews.list":
            if args["all"] != nil && args["repository"] != nil { throw ControlError("Choose a repository or --all, not both.") }
            let state = args["state"] ?? "active"
            guard state == "all" || ReviewDisposition(rawValue: state) != nil else { throw ControlError("State must be active, archived, discarded, or all.") }
            let all = try await store.reviewLibrary.list()
            let scoped = all.filter { (args["all"] == "true" || $0.repository == (args["repository"] ?? store.selectedRepositoryID)) && (args["thread"] == nil || $0.threadID == args["thread"]) && (state == "all" || $0.disposition.rawValue == state) }
            return try page(scoped, args: args)
        case "reviews.archive", "reviews.discard", "reviews.restore":
            let state: ReviewDisposition = request.operation == "reviews.archive" ? .archived : request.operation == "reviews.discard" ? .discarded : .active
            let revision = args["expected-revision"].flatMap(Int.init)
            if args["expected-revision"] != nil && (revision == nil || revision! < 1) { throw ControlError("Provide a positive expected revision.") }
            let commits = args["commits"].map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) } ?? []
            return try .encode(await store.changeReviewDisposition(required("review"), to: state, expectedRevision: revision, commits: commits, threadID: args["thread"]))
        case "reviews.capture":
            guard args["thread"] == nil || args["paths-file"] != nil || args["all"] == "true" else {
                throw ControlError("Chat-scoped capture requires --paths-file. Use --all true only when the user explicitly requests all uncommitted changes.")
            }
            guard args["all"] != "true" || args["paths-file"] == nil else { throw ControlError("Choose --paths-file or --all true, not both.") }
            let repository = try await selectedRepository(required("repository"))
            let paths: [String]?
            if let path = args["paths-file"] { paths = try JSONDecoder().decode([String].self, from: inputFile(path)) } else { paths = nil }
            let record = try await store.reviewLibrary.capture(repository: repository, comparison: comparison(.combined), baseline: args["baseline"],
                                                               title: required("title"), paths: paths, mutationID: required("mutation-id"), threadID: args["thread"])
            await store.reloadReviews(activateSelection: args["show"] == nil)
            if args["show"] == "true" { try await store.showReview(record.id, validate: false) }
            return try reviewHeader(record)
        case "reviews.update", "reviews.scope":
            guard let revision = args["expected-revision"].flatMap(Int.init), revision > 0 else { throw ControlError("Provide --expected-revision from the latest review.") }
            let record: ReviewRecord
            if request.operation == "reviews.update" {
                let paths = try args["paths-file"].map { try JSONDecoder().decode([String].self, from: inputFile($0)) }
                record = try await store.reviewLibrary.update(required("review"), expectedRevision: revision, title: args["title"], paths: paths,
                    mutationID: required("mutation-id"), threadID: args["thread"])
            } else {
                let blocks = try JSONDecoder().decode([String].self, from: inputFile(required("blocks-file")))
                record = try await store.reviewLibrary.scope(required("review"), blockIDs: blocks, expectedRevision: revision, mutationID: required("mutation-id"))
            }
            await store.reloadReviews(activateSelection: args["show"] == nil)
            if args["show"] == "true" { try await store.showReview(record.id, validate: false) }
            return try reviewHeader(record)
        case "reviews.show":
            let id = try required("review")
            try await store.showReview(id, proposalID: args["proposal"], fileID: args["file-id"])
            return try reviewHeader(await store.reviewLibrary.load(id))
        case "reviews.focus":
            let id = try required("review"), blockID = try required("block-id")
            let record = try await store.reviewLibrary.load(id)
            guard let file = record.files.first(where: { $0.blocks.contains { $0.id == blockID } }) else { throw ControlError("Block not found.") }
            if let proposal = args["proposal"], !record.proposals.contains(where: { $0.id == proposal && $0.blockIDs.contains(blockID) }) { throw ControlError("Block is not in this proposal.") }
            try await store.showReview(id, proposalID: args["proposal"], fileID: file.id)
            store.selectReviewBlock(blockID)
            store.reviewTab = "diff"
            return try viewState()
        case "reviews.next-comment", "reviews.previous-comment":
            try await store.navigateReviewComment(request.operation == "reviews.next-comment" ? 1 : -1)
            return try viewState()
        case "reviews.files":
            let record = try await store.reviewLibrary.load(required("review"))
            return try page(record.files.map { ReviewFileInfo($0) }, args: args)
        case "reviews.blocks":
            let record = try await store.reviewLibrary.load(required("review"))
            let notes = Dictionary(uniqueKeysWithValues: record.explanations.map { ($0.blockID, $0) })
            let assignments = Dictionary(uniqueKeysWithValues: record.proposals.flatMap { proposal in proposal.blockIDs.map { ($0, proposal.id) } })
            let rows = record.files.filter { args["file-id"] == nil || $0.id == args["file-id"] }.flatMap { file in
                file.blocks.filter { args["unexplained"] != "true" || notes[$0.id] == nil }
                    .map { ReviewBlockInfo($0, path: file.path, explanation: notes[$0.id], proposalID: assignments[$0.id], summary: args["summary"] == "true") }
            }
            return try page(rows, args: args)
        case "reviews.content", "reviews.patch":
            let id = try required("review")
            let text: String
            if request.operation == "reviews.patch" { text = try await store.reviewLibrary.exportPatch(id, proposalID: required("proposal")) }
            else { text = try await store.reviewLibrary.content(id, required("file-id"), side: required("side")) }
            return try textPage(text, args: args)
        case "reviews.template":
            let record = try await store.reviewLibrary.load(required("review"))
            return .object(["version": .number(1), "reviewID": .string(record.id), "expectedRevision": .number(Double(record.revision)),
                            "mutationID": .string(UUID().uuidString.lowercased()), "proposals": try .encode(record.proposals), "explanations": try .encode(record.explanations)])
        case "reviews.proposal":
            let record = try await store.reviewLibrary.load(required("review"))
            guard let proposal = record.proposals.first(where: { $0.id == args["proposal"] }) else { throw ControlError("Proposal not found.") }
            return try .encode(proposal)
        case "reviews.submit":
            let input = try await Task.detached(priority: .userInitiated) { try JSONDecoder().decode(ReviewSubmission.self, from: self.input(request)) }.value
            let record = try await store.reviewLibrary.submit(input)
            await store.reviewChanged(record)
            return try reviewHeader(record)
        case "reviews.attach":
            let input = try await Task.detached(priority: .userInitiated) { try JSONDecoder().decode(EvidenceInput.self, from: self.input(request)) }.value
            let record = try await store.reviewLibrary.attach(input)
            await store.reviewChanged(record)
            return try reviewHeader(record)
        case "reviews.validate":
            let id = try required("review")
            let result = try await store.reviewLibrary.validate(id)
            if args["show"] == "true" { try await store.showReview(id, validate: false) }
            if store.activeReview?.id == id, store.activeReview?.revision == result.revision { store.reviewValidation = result }
            return .object(["reviewID": .string(id), "revision": .number(Double(result.revision)), "fingerprint": .string(result.fingerprint),
                            "sourceState": .string(result.sourceState), "sequence": .string(result.sequence), "complete": .bool(result.complete),
                            "issues": try .encode(result.issues), "unexplainedCount": .number(Double(result.unexplainedBlockIDs.count)),
                            "unassignedCount": .number(Double(result.unassignedBlockIDs.count)),
                            "unexplainedBlockIDs": try .encode(Array(result.unexplainedBlockIDs.prefix(128))),
                            "unassignedBlockIDs": try .encode(Array(result.unassignedBlockIDs.prefix(128))),
                            "proposalStates": try .encode(result.proposalStates), "evidenceStatus": try .encode(result.evidenceStatus)])
        case "reviews.evidence":
            let url = try await store.reviewLibrary.evidenceURL(required("review"), evidenceID: required("evidence-id"))
            return .object(["path": .string(url.path)])
        case "storage.status":
            let inventory = try await store.reviewLibrary.storageInventory()
            return .object(["directory": .string(store.reviewLibrary.directory.path), "retention": retentionState(inventory.policy),
                            "reviewCount": .number(Double(inventory.entries.count)), "imageBytes": .number(Double(inventory.imageBytes)),
                            "textBytes": .number(Double(inventory.textBytes)), "pendingBytes": .number(Double(inventory.pendingBytes))])
        case "storage.reviews": return try page(await store.reviewLibrary.storageInventory().entries, args: args)
        case "storage.retention":
            var policy = try await store.reviewLibrary.retention()
            for key in ["images", "text"] {
                guard let value = args[key] else { continue }
                let days: Int?
                if value == "never" { days = nil }
                else { guard let count = Int(value), (1...36500).contains(count) else { throw ControlError("Retention must be never or 1–36500 days.") }; days = count }
                if key == "images" { policy.imageDays = days } else { policy.textDays = days }
            }
            if args["images"] != nil || args["text"] != nil {
                let report = try await store.saveRetention(policy)
                return retentionState(policy, cleanup: try .encode(report))
            }
            return retentionState(policy)
        case "storage.purge", "storage.cleanup":
            let plan: StoragePlan
            if request.operation == "storage.cleanup" { plan = try await store.reviewLibrary.cleanupPlan() }
            else {
                guard let scope = StorageScope(rawValue: try required("scope")) else { throw ControlError("Purge scope must be images or text.") }
                let selectors = [args["review"] != nil, args["repository"] != nil, args["all"] == "true"].filter { $0 }.count
                guard selectors == 1 else { throw ControlError("Select exactly one of --review ID, --repository ID, or --all true.") }
                let days: Int?
                if let raw = args["older-than"] { guard let count = Int(raw), (1...36500).contains(count) else { throw ControlError("Age must be 1–36500 days.") }; days = count } else { days = nil }
                plan = try await store.reviewLibrary.purgePlan(StorageFilter(scope: scope, reviewID: args["review"], repository: args["repository"], olderThanDays: days))
            }
            guard args["confirm"] == nil || ["true", "false"].contains(args["confirm"]!) else { throw ControlError("--confirm must be true or false.") }
            if args["confirm"] == "true" {
                guard try required("plan-id") == plan.id else { throw ControlError("Storage changed or the plan ID is incorrect. Preview again.") }
                return try .encode(await store.applyStorage(plan))
            }
            return plan.summary
        case "context.prepare":
            let result = try await store.contextPrompt(scope: required("scope"), blockID: args["block-id"])
            let id = UUID().uuidString.lowercased()
            store.preparedContext = (id, result)
            return .object(["contextID": .string(id), "scope": .string(result.scope), "fileCount": .number(Double(result.fileCount)),
                            "totalBytes": .number(Double(result.text.utf8.count)), "truncated": .bool(result.truncated)])
        case "context.read", "context.copy":
            guard let prepared = store.preparedContext, prepared.id == args["context"] else { throw ControlError("Context expired or not found. Prepare it again.") }
            if request.operation == "context.read" { return try textPage(prepared.value.text, args: args) }
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(prepared.value.text, forType: .string) else { throw ControlError("Couldn't copy the prompt.") }
            return .object(["copied": .bool(true), "truncated": .bool(prepared.value.truncated)])
        case "operations.status": return try await store.reviewLibrary.operation(required("mutation-id"))
        default: throw ControlError("Unknown operation. Run debrief help.")
        }
    }

    static func comparison(_ value: String) -> Comparison? {
        switch value { case "combined": .combined; case "staged": .staged; case "unstaged": .unstaged; case "baseline": .baseline; case "branch": .branch; default: nil }
    }
    private func selectedRepository(_ id: String?) async throws -> Repository {
        let target = id ?? store.selectedRepositoryID
        if let repository = store.repositories.first(where: { $0.id == target }) { return try await GitService.status(repository) }
        if let id, (id as NSString).isAbsolutePath, let root = try await GitService.root(at: id) {
            return try await GitService.status(Repository(name: (root as NSString).lastPathComponent, directory: root))
        }
        throw ControlError("Provide an absolute worktree path or an ID from worktrees list.")
    }
    private func viewState() throws -> JSONValue {
        .object(["theme": .string(store.theme.rawValue), "layout": .string(store.unified ? "unified" : "split"),
                 "tree": .bool(store.fileTree), "wrap": .bool(store.wrap), "collapse": .bool(store.collapseUnchanged),
                 "excludeTests": .bool(store.excludeTestFilesFromLineCounts),
                 "build": .bool(store.buildMode), "excludesTestsFromTotals": .bool(store.excludesTestsFromTotals),
                 "filter": .string(store.filter), "comparison": .string(store.comparison.controlName), "baseline": .string(store.baselineReference), "includeUncommitted": .bool(store.includeUncommitted), "resolvedBase": store.resolvedBaseline.map(JSONValue.string) ?? .null,
                 "reviewID": (store.activeReview?.id).map(JSONValue.string) ?? .null,
                 "currentReviewID": store.currentRepositoryReview.map { .string($0.id) } ?? .null,
                 "historicalReview": .bool(store.viewingHistoricalReview),
                 "proposalID": store.selectedProposalID.map(JSONValue.string) ?? .null,
                 "reviewFileID": store.selectedReviewFileID.map(JSONValue.string) ?? .null,
                 "reviewBlockID": store.selectedReviewBlockID.map(JSONValue.string) ?? .null,
                 "reviewTab": .string(store.reviewTab), "commentsExpanded": .bool(store.reviewCommentsExpanded),
                 "repositoriesVisible": .bool(store.browsingProjects),
                 "repositoryID": store.selectedCatalogRepository.map { .string($0.id) } ?? .null,
                 "worktreeID": store.selectedRepositoryID.map(JSONValue.string) ?? .null,
                 "browse": .string(store.reviewMode ? "reviews" : "changes"), "selectedPath": (store.selectedFile?.path).map(JSONValue.string) ?? .null])
    }
    private func reviewHeader(_ record: ReviewRecord) throws -> JSONValue {
        .object(["summary": try .encode(store.reviewSummaries.first { $0.id == record.id } ?? ReviewSummary(record)), "id": .string(record.id), "revision": .number(Double(record.revision)),
                 "fingerprint": .string(record.fingerprint), "worktreeID": .string(record.repository),
                 "repositoryID": store.repositoryCatalog.first(where: { $0.worktrees.contains { $0.id == record.repository } }).map { .string($0.id) } ?? .null,
                 "proposals": .array(record.proposals.map { .object(["id": .string($0.id), "title": .string(String($0.title.prefix(512))), "blockCount": .number(Double($0.blockIDs.count))]) })])
    }
    private func retentionState(_ policy: RetentionPolicy, cleanup: JSONValue = .null) -> JSONValue {
        .object(["images": policy.imageDays.map { .number(Double($0)) } ?? .string("never"),
                 "text": policy.textDays.map { .number(Double($0)) } ?? .string("never"), "cleanup": cleanup])
    }
    private func page<T: Encodable>(_ items: [T], args: [String: String]) throws -> JSONValue {
        let offset = try integer(args["offset"], fallback: 0, maximum: items.count)
        let limit = try integer(args["limit"], fallback: 32, maximum: 128)
        let end = min(items.count, offset + limit)
        return .object(["items": try .encode(Array(items[offset..<end])), "total": .number(Double(items.count)),
                        "offset": .number(Double(offset)), "nextOffset": end < items.count ? .number(Double(end)) : .null])
    }
    private func textPage(_ text: String, args: [String: String]) throws -> JSONValue {
        let bytes = Data(text.utf8)
        let offset = try integer(args["offset"], fallback: 0, maximum: bytes.count)
        let length = try integer(args["limit"], fallback: 65536, maximum: 131072)
        guard length > 0 else { throw ControlError("Page limit must be positive.") }
        let end = min(bytes.count, offset + length)
        let chunk = bytes.subdata(in: offset..<end)
        return .object(["text": .string(String(decoding: chunk, as: UTF8.self)), "base64": .string(chunk.base64EncodedString()),
                        "offset": .number(Double(offset)), "totalBytes": .number(Double(bytes.count)),
                        "nextOffset": end < bytes.count ? .number(Double(end)) : .null])
    }
    private func integer(_ value: String?, fallback: Int, maximum: Int) throws -> Int {
        guard let value else { return min(fallback, maximum) }
        guard let number = Int(value), number >= 0, number <= maximum else { throw ControlError("Page offset or limit is out of range (maximum \(maximum)).") }
        return number
    }
    nonisolated private func input(_ request: ControlRequest) throws -> Data {
        if let text = request.arguments["json"] { return Data(text.utf8) }
        guard let path = request.arguments["file"] else { throw ControlError("Provide --file with an absolute JSON file path.") }
        return try inputFile(path)
    }
    nonisolated private func inputFile(_ path: String) throws -> Data {
        guard path.hasPrefix("/") else { throw ControlError("Input file paths must be absolute.") }
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 8 * 1024 * 1024 else { throw ControlError("Input must be a regular JSON file of at most 8 MiB.") }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path)); defer { try? handle.close() }
        let data = try handle.read(upToCount: 8 * 1024 * 1024 + 1) ?? Data()
        guard data.count <= 8 * 1024 * 1024 else { throw ControlError("Input exceeds 8 MiB.") }
        return data
    }
}

private struct ChangeInfo: Encodable {
    let path: String
    let oldPath: String?
    let comparison: String
    let status: String
    init(_ change: FileChange) {
        path = change.file.path; oldPath = change.file.originalPath; status = change.status
        comparison = change.comparison == .staged ? "staged" : change.comparison == .unstaged ? "unstaged" : "baseline"
    }
}
private struct ReviewFileInfo: Encodable {
    let id: String
    let path: String
    let oldPath: String?
    let blockCount: Int
    let notice: String?
    init(_ file: ReviewFile) { id = file.id; path = file.path; oldPath = file.oldPath; blockCount = file.blocks.count; notice = file.notice }
}
private struct ReviewBlockInfo: Encodable {
    let id: String
    let fileID: String
    let path: String
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    let before: String?
    let after: String?
    let snippetTruncated: Bool?
    let fileLevel: Bool
    let explanation: BlockExplanation?
    let proposalID: String?
    init(_ block: ReviewBlock, path: String, explanation: BlockExplanation?, proposalID: String?, summary: Bool) {
        id = block.id; fileID = block.fileID; self.path = path; oldStart = block.oldStart; oldCount = block.oldCount; newStart = block.newStart; newCount = block.newCount
        before = summary ? nil : String(decoding: block.before.utf8.prefix(2048), as: UTF8.self)
        after = summary ? nil : String(decoding: block.after.utf8.prefix(2048), as: UTF8.self)
        snippetTruncated = summary ? nil : block.before.utf8.count > 2048 || block.after.utf8.count > 2048
        fileLevel = block.fileLevel; self.explanation = summary ? nil : explanation; self.proposalID = proposalID
    }
}
