import Foundation
import Darwin
import ImageIO
import DebriefControl

/// Private, versioned review storage. Repository files and the real Git index are never written.
actor ReviewLibrary {
    let directory: URL
    var cached: ReviewRecord?
    private var recordCache: [String: ReviewRecord] = [:]
    private var recordCacheOrder: [String] = []
    var busy = Set<String>()
    var replayValidationCache: (key: String, sequence: String, states: [ProposalState], issues: [String])?

    init(directory: URL = ControlPaths.directory) { self.directory = directory.appendingPathComponent("Reviews", isDirectory: true) }

    func list() throws -> [ReviewSummary] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let states = try reviewLifecycles()
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .compactMap { url -> (summary: ReviewSummary, created: Date)? in
                guard (try? identifier(url.lastPathComponent)) != nil,
                      let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      attributes[.type] as? FileAttributeType == .typeDirectory else { return nil }
                let created = attributes[.creationDate] as? Date ?? .distantPast
                if let data = try? Data(contentsOf: url.appendingPathComponent("summary.json")),
                   let summary = try? JSONDecoder().decode(ReviewSummary.self, from: data) { return (summary, created) }
                guard let data = try? Data(contentsOf: url.appendingPathComponent("review.json")),
                      let record = try? JSONDecoder().decode(ReviewRecord.self, from: data) else { return nil }
                let summary = ReviewSummary(record)
                if let encoded = try? JSONEncoder().encode(summary) { try? write(encoded, to: url.appendingPathComponent("summary.json")) }
                return (summary, created)
            }.sorted {
                if $0.summary.createdAt != $1.summary.createdAt { return $0.summary.createdAt > $1.summary.createdAt }
                // Captures within one second still have an immutable filesystem creation order.
                if $0.created != $1.created { return $0.created > $1.created }
                return $0.summary.id > $1.summary.id
            }.map {
                var summary = $0.summary
                let lifecycle = states[summary.groupID]
                summary.state = lifecycle?.state ?? .active
                summary.stateChangedAt = lifecycle?.changedAt
                summary.committedRevisions = lifecycle?.commits ?? []
                return summary
            }
    }

    func load(_ id: String) throws -> ReviewRecord {
        try identifier(id)
        if cached?.id == id, let cached { return cached }
        if let entry = recordCache[id] {
            cached = entry
            recordCacheOrder.removeAll { $0 == id }
            recordCacheOrder.append(id)
            return entry
        }
        let url = root(id).appendingPathComponent("review.json")
        guard FileManager.default.fileExists(atPath: url.path) else { throw ControlError("Review not found: \(id).") }
        let record = try JSONDecoder().decode(ReviewRecord.self, from: Data(contentsOf: url))
        rememberCached(record)
        return record
    }

    private func rememberCached(_ record: ReviewRecord) {
        cached = record
        recordCache[record.id] = record
        recordCacheOrder.removeAll { $0 == record.id }
        recordCacheOrder.append(record.id)
        while recordCacheOrder.count > 8 {
            let oldest = recordCacheOrder.removeFirst()
            recordCache.removeValue(forKey: oldest)
        }
    }

    func evictCached(_ id: String) {
        if cached?.id == id { cached = nil }
        recordCache.removeValue(forKey: id)
        recordCacheOrder.removeAll { $0 == id }
    }

    func capture(repository: Repository, comparison: Comparison, baseline: String?, title: String,
                 paths: [String]?, mutationID: String, threadID: String? = nil) async throws -> ReviewRecord {
        if let threadID, threadID.isEmpty || threadID.utf8.count > 512 { throw ControlError("Thread identity must contain 1–512 bytes.") }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title.utf8.count <= 1024 else { throw ControlError("Review title must contain 1–1024 bytes of text.") }
        guard UUID(uuidString: mutationID) != nil else { throw ControlError("--mutation-id must be a UUID; reuse it only for the same capture request.") }
        let id = String(ControlPaths.digest(Data(mutationID.lowercased().utf8)).prefix(32))
        let requestDigest = ReviewText.fingerprint([(repository.directory, comparison.rawValue), ("baseline", baseline ?? ""),
                                                   ("title", title), ("paths", (paths ?? []).sorted().joined(separator: "\0"))] + (threadID.map { [("thread", $0)] } ?? []))
        if let existing = try? load(id) {
            guard existing.captureRequestDigest == requestDigest else { throw ControlError("This mutation ID belongs to a different capture request.") }
            return existing
        }
        guard busy.insert(id).inserted else { throw ControlError("This capture is still in progress. Inspect operations status before retrying.") }
        defer { busy.remove(id) }
        try ControlPaths.preparePrivateDirectory(directory.deletingLastPathComponent())
        try ControlPaths.preparePrivateDirectory(directory)
        let location = root(id)
        if FileManager.default.fileExists(atPath: location.path) { try FileManager.default.removeItem(at: location) }
        try ControlPaths.preparePrivateDirectory(location)
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: location) } }
        let repository = try await GitService.status(repository)
        var reference = baseline ?? "HEAD~1"
        if baseline == nil, comparison == .branch { reference = await GitService.defaultComparisonBase(in: repository) }
        let resolved = try await GitService.comparisonBase(comparison, reference: reference, in: repository)
        var files = try await GitService.files(in: repository, comparison: comparison, baseline: resolved)
        if let paths {
            let requested = Set(paths)
            guard requested.isSubset(of: Set(files.map(\.path))) else { throw ControlError("The path list includes files that are not changed in this comparison.") }
            files = files.filter { requested.contains($0.path) }
        }
        guard !files.isEmpty else { throw ControlError("There are no changes to capture.") }
        guard files.count <= 512 else { throw ControlError("A review may capture up to 512 files. Use --paths-file with the files authored for this review.") }
        guard !files.contains(where: \.isConflicted) else { throw ControlError("Resolve merge conflicts before capturing commit proposals.") }
        let requestedPaths = Array(Set(files.flatMap { [$0.path, $0.originalPath ?? $0.path] })).sorted()
        let oldRevision = comparison.usesBase ? resolved : comparison == .unstaged ? nil : repository.head
        let oldModes = try await modes(repository, paths: requestedPaths, revision: oldRevision, index: comparison == .unstaged)
        let indexModes = comparison == .staged || comparison == .branch ? try await modes(repository, paths: requestedPaths, revision: comparison == .branch ? repository.head : nil, index: comparison == .staged) : [:]
        var captured: [ReviewFile] = []
        var bytes = 0
        for file in files {
            try Task.checkCancellation()
            try safePath(file.path)
            if let path = file.originalPath { try safePath(path) }
            let document = try await GitService.document(file, in: repository, comparison: comparison, baseline: resolved, recordDigests: true)
            bytes += document.original.utf8.count + document.modified.utf8.count
            guard bytes <= 64 * 1024 * 1024 else { throw ControlError("Captured text exceeds 64 MiB. Capture a smaller path set.") }
            let fileID = String(ControlPaths.digest(Data((comparison.rawValue + "\0" + file.path).utf8)).prefix(24))
            let folder = location.appendingPathComponent("Files/" + fileID)
            try ControlPaths.preparePrivateDirectory(folder)
            try write(Data(document.original.utf8), to: folder.appendingPathComponent("before.txt"))
            try write(Data(document.modified.utf8), to: folder.appendingPathComponent("after.txt"))
            let oldPath = comparison == .unstaged ? file.path : file.originalPath ?? file.path
            let oldMode = oldModes[oldPath]
            let newMode = (comparison == .staged || comparison == .branch) ? indexModes[file.path] : workingMode(repository.directory + "/" + file.path, submodule: file.isSubmodule)
            let blocks = try await blocks(fileID: fileID, document: document, folder: folder)
            captured.append(ReviewFile(id: fileID, path: file.path, oldPath: oldPath == file.path ? nil : oldPath,
                                      status: FileChange(file: file, comparison: comparison).status, oldMode: oldMode, newMode: newMode,
                                      originalDigest: document.originalDigest, modifiedDigest: document.modifiedDigest,
                                      notice: document.notice, blocks: blocks))
            guard captured.reduce(0, { $0 + $1.blocks.count }) <= 16_384 else { throw ControlError("A review may contain up to 16,384 blocks. Capture fewer files.") }
        }
        let fingerprint = ReviewText.fingerprint(captured.map { ($0.path, ($0.oldPath ?? "") + ":" + ($0.oldMode ?? "missing") + ":" + ($0.newMode ?? "missing") + ":" + ($0.originalDigest ?? "unverified") + ":" + ($0.modifiedDigest ?? "unverified")) })
        let record = ReviewRecord(version: 1, id: id, title: title, repository: repository.directory, repositoryName: repository.name,
                                  comparison: comparison.rawValue, baseline: resolved, head: repository.head,
                                  createdAt: ISO8601DateFormatter().string(from: Date()), fingerprint: fingerprint, captureRequestDigest: requestDigest,
                                  files: captured, revision: 1, proposals: [], explanations: [], evidence: [], mutations: [], threadID: threadID)
        guard try await sourceState(record) != "stale" else { throw ControlError("Files changed during capture. Retry with a new mutation ID.") }
        try persist(record)
        committed = true
        return record
    }

    func document(reviewID: String, fileID: String, proposalID: String? = nil) async throws -> DiffDocument {
        let review = try load(reviewID)
        guard let file = review.files.first(where: { $0.id == fileID }) else { throw ControlError("File not found in this review.") }
        let changeKind = DiffChangeKind(originalExists: file.oldMode != nil, modifiedExists: file.newMode != nil)
        if ImageContent.supports(file.path), let comparison = Comparison(rawValue: review.comparison) {
            do {
                let repository = Repository(name: review.repositoryName, directory: review.repository, head: review.head)
                let changed = ChangedFile(path: file.path, originalPath: file.oldPath, indexStatus: file.oldMode == nil ? "?" : "M", worktreeStatus: "M")
                let source = try await GitService.document(changed, in: repository, comparison: comparison, baseline: review.baseline, recordDigests: true)
                if var images = source.images {
                    // Show only bytes whose digest matches the immutable capture, never a newer working image.
                    if source.originalDigest != file.originalDigest { images.original = nil }
                    if source.modifiedDigest != file.modifiedDigest { images.modified = nil }
                    if images.original != nil || images.modified != nil {
                        return DiffDocument(path: file.path, originalLabel: "Captured original", modifiedLabel: "Captured result", notice: file.notice, images: images, changeKind: changeKind)
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { /* Captured text and the unsupported-file notice remain available offline. */ }
        }
        let before = try content(reviewID, file.id, side: "before")
        let after = try content(reviewID, file.id, side: "after")
        if let proposalID {
            let replay = try ReviewReplay.build(review, originals: originals(review))
            guard let fileChange = replay.first(where: { $0.proposal.id == proposalID })?.files.first(where: { $0.file.id == fileID }) else {
                throw ControlError("This file is not part of the selected proposal.")
            }
            return DiffDocument(path: file.path, original: fileChange.before, modified: fileChange.after,
                               originalLabel: "Before proposal", modifiedLabel: "After proposal", notice: file.notice, changeKind: changeKind)
        }
        var document = DiffDocument(path: file.path, original: before, modified: after, originalLabel: "Captured original",
                                    modifiedLabel: "Captured result", notice: file.notice, changeKind: changeKind)
        if MarkdownImageSource.supportsDocument(file.path), let comparison = Comparison(rawValue: review.comparison) {
            let beforeCommit = comparison.usesBase ? review.baseline : comparison == .unstaged ? nil : review.head
            if let beforeCommit {
                document.markdownBefore = MarkdownImageSource(directory: review.repository, documentPath: file.oldPath ?? file.path,
                                                              revision: .commit(beforeCommit))
            }
            if comparison == .branch, let head = review.head {
                document.markdownAfter = MarkdownImageSource(directory: review.repository, documentPath: file.path, revision: .commit(head))
            }
        }
        return document
    }

    func content(_ reviewID: String, _ fileID: String, side: String) throws -> String {
        try identifier(reviewID); try identifier(fileID)
        guard ["before", "after"].contains(side) else { throw ControlError("Side must be before or after.") }
        return try String(contentsOf: root(reviewID).appendingPathComponent("Files/\(fileID)/\(side).txt"), encoding: .utf8)
    }

    func submit(_ input: ReviewSubmission) throws -> ReviewRecord {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(input)
        var record = try load(input.reviewID)
        if try mutationExists(input.mutationID, data: data, in: record) { return record }
        try requireActive(record)
        guard input.version == 1, input.expectedRevision == record.revision else { throw ControlError("Review revision conflict. Read reviews show and update expectedRevision.") }
        guard Set(input.proposals.map(\.id)).count == input.proposals.count,
              Set(input.explanations.map(\.blockID)).count == input.explanations.count else { throw ControlError("Submission entries must have unique IDs.") }
        var proposals = input.merge == true ? record.proposals : []
        var explanations = input.merge == true ? record.explanations : []
        for proposal in input.proposals {
            if let index = proposals.firstIndex(where: { $0.id == proposal.id }) { proposals[index] = proposal }
            else { proposals.append(proposal) }
        }
        for note in input.explanations {
            if let index = explanations.firstIndex(where: { $0.blockID == note.blockID }) { explanations[index] = note }
            else { explanations.append(note) }
        }
        let blocks = Set(record.files.flatMap(\.blocks).map(\.id))
        let ids = proposals.map(\.id)
        guard Set(ids).count == ids.count, ids.allSatisfy(validName), proposals.count <= 256 else { throw ControlError("Use up to 256 proposals with unique short alphanumeric IDs.") }
        var assigned = Set<String>()
        var earlier = Set<String>()
        for proposal in proposals {
            guard !proposal.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, proposal.message.utf8.count <= 8192,
                  !proposal.purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, proposal.purpose.utf8.count <= 4096,
                  !proposal.blockIDs.isEmpty, proposal.dependsOn.allSatisfy(earlier.contains) else { throw ControlError("Each proposal needs a message, purpose, blocks, and only earlier dependencies.") }
            for block in proposal.blockIDs {
                guard blocks.contains(block), assigned.insert(block).inserted else { throw ControlError("Each block must exist in this snapshot and belong to at most one proposal.") }
            }
            earlier.insert(proposal.id)
        }
        let kinds = Set(["bug", "feature", "refactor", "test", "docs", "formatting", "other"])
        var explained = Set<String>()
        for note in explanations {
            guard blocks.contains(note.blockID), explained.insert(note.blockID).inserted, kinds.contains(note.kind),
                  !note.what.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !note.why.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  note.what.utf8.count <= 4096, note.why.utf8.count <= 4096 else { throw ControlError("Each explanation needs a unique captured block ID, kind, and nonempty What/Why fields of at most 4 KiB each.") }
        }
        let changedProposals = record.proposals != proposals
        record.proposals = proposals
        record.explanations = explanations
        // Explanation batches only change metadata; their proposals were checked when published.
        if changedProposals { _ = try ReviewReplay.build(record, originals: originals(record)) }
        let removed = record.evidence.filter { !Set(ids).contains($0.proposalID) }
        record.evidence.removeAll { !Set(ids).contains($0.proposalID) }
        try finishMutation(&record, mutationID: input.mutationID, data: data)
        for item in removed { try? FileManager.default.removeItem(at: root(record.id).appendingPathComponent(item.relativePath)) }
        return record
    }

    func attach(_ input: EvidenceInput) throws -> ReviewRecord {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(input)
        var record = try load(input.reviewID)
        if try mutationExists(input.mutationID, data: data, in: record) { return record }
        try requireActive(record)
        guard input.expectedRevision == record.revision else { throw ControlError("Review revision conflict. Inspect the current revision before attaching evidence.") }
        guard record.evidence.count < 1024, record.proposals.contains(where: { $0.id == input.proposalID }),
              ["proposal", "combined"].contains(input.scope), ["before", "after"].contains(input.phase),
              (input.scope != "combined" || input.phase == "after"),
              !input.caption.isEmpty, input.caption.utf8.count <= 4096 else { throw ControlError("Evidence needs a proposal, caption, scope (proposal/combined), and phase (before/after).") }
        let linkedBlocks = input.blockIDs ?? []
        let proposalBlocks = Set(record.proposals.first { $0.id == input.proposalID }?.blockIDs ?? [])
        guard Set(linkedBlocks).count == linkedBlocks.count, Set(linkedBlocks).isSubset(of: proposalBlocks) else {
            throw ControlError("Screenshot blockIDs must be unique blocks belonging to its proposal.")
        }
        let states = try ReviewReplay.build(record, originals: originals(record)).map(\.state)
        let state = states.first { $0.proposalID == input.proposalID }
        let expected = input.scope == "combined" ? record.fingerprint : input.phase == "before" ? state?.before : state?.after
        guard input.stateID == expected else { throw ControlError("Evidence state does not match this proposal or captured combined workspace. Read reviews validate for state IDs.") }
        guard input.path.hasPrefix("/") else { throw ControlError("Screenshot paths must be absolute.") }
        let source = URL(fileURLWithPath: input.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 20 * 1024 * 1024 else { throw ControlError("Screenshot must be a regular image file no larger than 20 MiB.") }
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(imageSource) as String?, ["public.png", "public.jpeg"].contains(type),
              CGImageSourceGetCount(imageSource) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 16384, height <= 16384, width * height <= 16_777_216,
              let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                              kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                                                                              kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { throw ControlError("Use a single PNG/JPEG image of at most 16 megapixels.") }
        let evidenceID = String(ControlPaths.digest(Data(input.mutationID.utf8)).prefix(24))
        let folder = root(record.id).appendingPathComponent("Evidence")
        try ControlPaths.preparePrivateDirectory(folder)
        let destination = folder.appendingPathComponent(evidenceID + ".png")
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: destination) } }
        guard let target = CGImageDestinationCreateWithURL(destination as CFURL, "public.png" as CFString, 1, nil) else { throw ControlError("Couldn't import the screenshot.") }
        // Re-encode pixels so incidental EXIF and original paths are not retained.
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { try? FileManager.default.removeItem(at: destination); throw ControlError("Couldn't finish importing the screenshot.") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        let imported = try Data(contentsOf: destination)
        let priorBytes = record.evidence.reduce(0) { total, item in
            total + ((try? FileManager.default.attributesOfItem(atPath: root(record.id).appendingPathComponent(item.relativePath).path)[.size] as? NSNumber)?.intValue ?? 0)
        }
        guard imported.count <= 32 * 1024 * 1024, priorBytes + imported.count <= 256 * 1024 * 1024 else { throw ControlError("Imported screenshot exceeds 32 MiB or the review's 256 MiB evidence limit.") }
        record.evidence.append(ReviewEvidence(id: evidenceID, proposalID: input.proposalID, caption: input.caption, stateID: input.stateID,
                                              scope: input.scope, phase: input.phase, relativePath: "Evidence/" + evidenceID + ".png",
                                              digest: ControlPaths.digest(imported), capturedAt: input.capturedAt,
                                              provenance: "Agent-supplied screenshot; source-state claim is not independently verified",
                                              importedAt: ISO8601DateFormatter().string(from: Date()), blockIDs: input.blockIDs))
        try finishMutation(&record, mutationID: input.mutationID, data: data)
        committed = true
        return record
    }

    func validate(_ id: String) async throws -> ReviewValidation {
        let record = try load(id)
        let blocks = Set(record.files.flatMap(\.blocks).map(\.id))
        let unexplained = blocks.subtracting(record.explanations.map(\.blockID)).sorted()
        let unassigned = blocks.subtracting(record.proposals.flatMap(\.blockIDs)).sorted()
        var issues: [String] = []
        var sequence = "not_checked"
        var states: [ProposalState] = []
        do {
            let before = try originals(record)
            let after = try Dictionary(uniqueKeysWithValues: record.files.map { ($0.id, try content(id, $0.id, side: "after")) })
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let key = ReviewText.fingerprint([("review", id), ("fingerprint", record.fingerprint), ("proposals", String(decoding: try encoder.encode(record.proposals), as: UTF8.self))]
                + record.files.map { ($0.id, ControlPaths.digest(Data((before[$0.id] ?? "").utf8)) + ControlPaths.digest(Data((after[$0.id] ?? "").utf8))) })
            if let cached = replayValidationCache, cached.key == key {
                states = cached.states; sequence = cached.sequence; issues = cached.issues
            } else {
                let replays = try ReviewReplay.build(record, originals: before)
                states = replays.map(\.state)
                try await ReviewReplay.verify(replays, originals: before, files: record.files)
                sequence = "patches_apply_in_order"
                if unassigned.isEmpty {
                    for file in record.files {
                        let last = replays.flatMap(\.files).last { $0.file.id == file.id }?.after ?? before[file.id] ?? ""
                        if last != after[file.id] { issues.append("Proposal sequence does not reproduce \(file.path).") }
                    }
                }
                replayValidationCache = (key, sequence, states, issues)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { sequence = "failed_or_unsupported"; issues.append(error.localizedDescription) }
        var evidenceStatus: [String: String] = [:]
        for item in record.evidence {
            if item.purgedAt != nil { evidenceStatus[item.id] = "purged"; continue }
            let state = states.first { $0.proposalID == item.proposalID }
            let expected = item.scope == "combined" ? record.fingerprint : item.phase == "before" ? state?.before : state?.after
            let url = root(id).appendingPathComponent(item.relativePath)
            let intact = (try? Data(contentsOf: url)).map(ControlPaths.digest) == item.digest
            evidenceStatus[item.id] = intact && item.stateID == expected ? "matches_captured_state_agent_supplied" : "stale_or_missing"
        }
        let source: String
        do { source = try await sourceState(record) }
        catch is CancellationError { throw CancellationError() }
        catch { source = "unavailable" }
        if !unexplained.isEmpty { issues.append("\(unexplained.count) blocks lack What/Why explanations.") }
        if !unassigned.isEmpty { issues.append("\(unassigned.count) blocks are not assigned to a proposed commit.") }
        if source != "matches" { issues.append("Repository comparison is \(source). Captured material is retained for review.") }
        try Task.checkCancellation()
        // A concurrent submission must not inherit a validation result from an older revision.
        guard try load(id).revision == record.revision else { throw ControlError("Review changed during validation. Validate the new revision.") }
        return ReviewValidation(reviewID: id, revision: record.revision, fingerprint: record.fingerprint, sourceState: source,
                                sequence: sequence, complete: issues.isEmpty && !record.proposals.isEmpty, issues: issues,
                                unexplainedBlockIDs: unexplained, unassignedBlockIDs: unassigned,
                                proposalStates: states, evidenceStatus: evidenceStatus)
    }

    func sourceState(_ record: ReviewRecord) async throws -> String {
        guard let comparison = Comparison(rawValue: record.comparison) else { return "unverified" }
        let repository = try await GitService.status(Repository(name: record.repositoryName, directory: record.repository))
        if comparison != .baseline && repository.head != record.head { return "stale" }
        let current = try await GitService.files(in: repository, comparison: comparison, baseline: record.baseline)
        let byPath = Dictionary(uniqueKeysWithValues: current.map { ($0.path, $0) })
        let paths = record.files.flatMap { [$0.path, $0.oldPath ?? $0.path] }
        let oldModes = try await modes(repository, paths: paths, revision: comparison.usesBase ? record.baseline : repository.head, index: comparison == .unstaged)
        let newModes = comparison == .staged || comparison == .branch ? try await modes(repository, paths: paths, revision: comparison == .branch ? repository.head : nil, index: comparison == .staged) : [:]
        let repositoryPath = record.repository
        let baseline = record.baseline
        let fileStates: [String] = try await withThrowingTaskGroup(of: String.self) { group in
            let maxConcurrency = 6
            var nextIndex = 0
            func enqueue() {
                guard nextIndex < record.files.count else { return }
                let file = record.files[nextIndex]
                nextIndex += 1
                group.addTask {
                    guard let currentFile = byPath[file.path], currentFile.originalPath == file.oldPath || comparison == .unstaged else { return "stale" }
                    let document = try await GitService.document(currentFile, in: repository, comparison: comparison, baseline: baseline, recordDigests: true)
                    let newMode = (comparison == .staged || comparison == .branch) ? newModes[file.path] : Self.workingMode(repositoryPath + "/" + file.path, submodule: currentFile.isSubmodule)
                    if oldModes[file.oldPath ?? file.path] != file.oldMode || newMode != file.newMode { return "stale" }
                    if file.originalDigest == nil || file.modifiedDigest == nil { return "unverified" }
                    if document.originalDigest != file.originalDigest || document.modifiedDigest != (file.sourceModifiedDigest ?? file.modifiedDigest) { return "stale" }
                    return "matches"
                }
            }
            for _ in 0..<min(maxConcurrency, record.files.count) { enqueue() }
            var states: [String] = []
            for try await state in group {
                if state == "stale" { group.cancelAll(); return ["stale"] }
                states.append(state)
                enqueue()
            }
            return states
        }
        if fileStates.contains("stale") { return "stale" }
        return fileStates.contains("unverified") ? "unverified" : "matches"
    }

    func exportPatch(_ id: String, proposalID: String) async throws -> String {
        let record = try load(id)
        guard let replay = try ReviewReplay.build(record, originals: originals(record)).first(where: { $0.proposal.id == proposalID }) else { throw ControlError("Proposal not found.") }
        return try await ReviewReplay.patch(replay)
    }

    func operation(_ mutationID: String) throws -> JSONValue {
        let id = String(ControlPaths.digest(Data(mutationID.lowercased().utf8)).prefix(32))
        if busy.contains(id) { return .object(["state": .string("running"), "reviewID": .string(id)]) }
        if let record = try? load(id) { return try .encode(ReviewSummary(record)) }
        for summary in try list() {
            let record = try load(summary.id)
            if let mutation = record.mutations.first(where: { $0.id == mutationID }) {
                return .object(["state": .string("completed"), "reviewID": .string(record.id), "revision": .number(Double(mutation.revision))])
            }
        }
        return .object(["state": .string("not_found")])
    }

    func evidenceURL(_ reviewID: String, evidenceID: String) throws -> URL {
        let record = try load(reviewID)
        guard let evidence = record.evidence.first(where: { $0.id == evidenceID }) else { throw ControlError("Screenshot not found.") }
        guard evidence.purgedAt == nil else { throw ControlError("This image was purged. Its caption and review text are retained.") }
        return root(reviewID).appendingPathComponent(evidence.relativePath)
    }

    private func originals(_ record: ReviewRecord) throws -> [String: String] {
        try Dictionary(uniqueKeysWithValues: record.files.map { ($0.id, try content(record.id, $0.id, side: "before")) })
    }
    func root(_ id: String) -> URL { directory.appendingPathComponent(id, isDirectory: true) }
    func identifier(_ id: String) throws {
        guard id.count >= 16, id.count <= 64, id.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { throw ControlError("Invalid captured ID.") }
    }
    private func validName(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 80 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
    private func safePath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0 != ".git" }) else { throw ControlError("Unsafe repository-relative path.") }
    }
    private func mutationExists(_ id: String, data: Data, in record: ReviewRecord) throws -> Bool {
        guard UUID(uuidString: id) != nil else { throw ControlError("mutationID must be a UUID.") }
        if let prior = record.mutations.first(where: { $0.id == id }) {
            guard prior.digest == ControlPaths.digest(data) else { throw ControlError("This mutation ID was already used for different content.") }
            return true
        }
        guard record.mutations.count < 4096 else { throw ControlError("This review has reached its mutation limit. Capture a new review.") }
        return false
    }
    private func finishMutation(_ record: inout ReviewRecord, mutationID: String, data: Data) throws {
        record.revision += 1
        record.mutations.append(AppliedMutation(id: mutationID, digest: ControlPaths.digest(data), revision: record.revision))
        try persist(record)
    }
    func persist(_ record: ReviewRecord) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try write(encoder.encode(record), to: root(record.id).appendingPathComponent("review.json"))
        rememberCached(record)
        // review.json is the commit point. The small listing index is a rebuildable cache.
        let summary = root(record.id).appendingPathComponent("summary.json")
        do { try write(encoder.encode(ReviewSummary(record)), to: summary) }
        catch { try? FileManager.default.removeItem(at: summary) }
    }
    func write(_ data: Data, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent("Pending-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, destination.path) == 0 else { throw ControlError("Couldn't save review data atomically.") }
    }
    private static func workingMode(_ path: String, submodule: Bool) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        if submodule { return "160000" }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink { return "120000" }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        return ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o111 == 0 ? "100644" : "100755"
    }
    private func workingMode(_ path: String, submodule: Bool) -> String? {
        Self.workingMode(path, submodule: submodule)
    }
    private func modes(_ repository: Repository, paths: [String], revision: String?, index: Bool) async throws -> [String: String] {
        if revision == nil && !index { return [:] }
        let arguments = index ? ["ls-files", "--stage", "-z", "--"] + paths : ["ls-tree", "-r", "-z", revision!, "--"] + paths
        let data = try await GitService.checked(repository.directory, arguments)
        var result: [String: String] = [:]
        for entry in data.split(separator: 0) {
            guard let tab = entry.firstIndex(of: 9) else { continue }
            let header = String(decoding: entry[..<tab], as: UTF8.self)
            let path = String(decoding: entry[entry.index(after: tab)...], as: UTF8.self)
            if let mode = header.split(separator: " ").first { result[path] = String(mode) }
        }
        return result
    }
    func blocks(fileID: String, document: DiffDocument, folder: URL) async throws -> [ReviewBlock] {
        let result = try await CommandRunner.run(GitService.resolvedExecutable, ["diff", "--no-index", "--no-ext-diff", "--no-textconv", "--text", "--unified=0", "--", folder.appendingPathComponent("before.txt").path, folder.appendingPathComponent("after.txt").path])
        guard result.status == 0 || result.status == 1 else { throw ControlError("Couldn't identify changed blocks.") }
        let regex = try NSRegularExpression(pattern: "(?m)^@@ -(\\d+)(?:,(\\d+))? \\+(\\d+)(?:,(\\d+))? @@")
        let text = result.text as NSString
        let old = ReviewText.lines(document.original), new = ReviewText.lines(document.modified)
        var blocks: [ReviewBlock] = []
        for match in regex.matches(in: result.text, range: NSRange(location: 0, length: text.length)) {
            func number(_ group: Int, fallback: Int) -> Int { match.range(at: group).location == NSNotFound ? fallback : Int(text.substring(with: match.range(at: group))) ?? fallback }
            let oldStart = number(1, fallback: 0), oldCount = number(2, fallback: 1)
            let newStart = number(3, fallback: 0), newCount = number(4, fallback: 1)
            let beforeIndex = oldCount == 0 ? oldStart : oldStart - 1
            let afterIndex = newCount == 0 ? newStart : newStart - 1
            guard beforeIndex >= 0, afterIndex >= 0, beforeIndex + oldCount <= old.count, afterIndex + newCount <= new.count else { throw ControlError("Git returned an invalid block range.") }
            let before = old[beforeIndex..<(beforeIndex + oldCount)].joined(), after = new[afterIndex..<(afterIndex + newCount)].joined()
            let id = String(ControlPaths.digest(Data((fileID + "\0\(oldStart):\(oldCount):\(newStart):\(newCount)\0" + (document.originalDigest ?? "") + (document.modifiedDigest ?? "")).utf8)).prefix(32))
            blocks.append(ReviewBlock(id: id, fileID: fileID, oldStart: oldStart, oldCount: oldCount, newStart: newStart, newCount: newCount,
                                      before: before, after: after, fileLevel: false))
        }
        if blocks.isEmpty {
            let id = String(ControlPaths.digest(Data((fileID + ":file:" + (document.originalDigest ?? "") + (document.modifiedDigest ?? "")).utf8)).prefix(32))
            blocks.append(ReviewBlock(id: id, fileID: fileID, oldStart: old.isEmpty ? 0 : 1, oldCount: old.count,
                                      newStart: new.isEmpty ? 0 : 1, newCount: new.count, before: document.original, after: document.modified, fileLevel: true))
        }
        return blocks
    }
}

struct ReviewSummary: Codable, Identifiable, Sendable {
    let id: String
    let title: String
    let repositoryName: String
    let repository: String
    let comparison: String
    let createdAt: String
    let revision: Int
    let fileCount: Int
    let blockCount: Int
    let proposalCount: Int
    let explainedCount: Int
    var threadID: String? = nil
    var seriesID: String? = nil
    var previousReviewID: String? = nil
    var state: ReviewDisposition? = nil
    var stateChangedAt: String? = nil
    var committedRevisions: [String]? = nil
    var disposition: ReviewDisposition { state ?? .active }
    var groupID: String { seriesID ?? id }
    init(_ review: ReviewRecord) {
        id = review.id; title = review.title; repositoryName = review.repositoryName; repository = review.repository; comparison = review.comparison
        createdAt = review.createdAt; revision = review.revision; fileCount = review.files.count
        blockCount = review.files.reduce(0) { $0 + $1.blocks.count }; proposalCount = review.proposals.count; explainedCount = review.explanations.count
        threadID = review.threadID; seriesID = review.seriesID; previousReviewID = review.previousReviewID
    }
}
