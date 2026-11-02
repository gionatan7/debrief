import Foundation
import JavaScriptCore
import DebriefControl

/// The compiler is loaded only in Build mode, confined to this serial background actor.
actor BuildLineCounter {
    private var context: JSContext?

    func count(_ document: DiffDocument, oldPath: String? = nil) -> LineChangeStats {
        if document.images != nil || ImageContent.supports(document.path) || document.notice?.hasPrefix("Binary") == true {
            return LineChangeStats(isBinary: true, isApproximate: true)
        }
        guard document.notice == nil else { return LineChangeStats(isApproximate: true, isUnavailable: true) }
        do {
            if context == nil {
                guard let url = Bundle.module.url(forResource: "build-counts", withExtension: "js", subdirectory: "Resources"),
                      let engine = JSContext() else { throw ControlError("Build counter is unavailable.") }
                engine.evaluateScript(try String(contentsOf: url, encoding: .utf8))
                guard engine.exception == nil else { throw ControlError("Build counter could not load.") }
                context = engine
            }
            guard let context else { throw ControlError("Build counter is unavailable.") }
            context.exception = nil
            let result = context.objectForKeyedSubscript("debriefBuildCounts")?.call(withArguments: [document.path, document.original, document.modified, oldPath ?? document.path])
            guard context.exception == nil, let values = result?.toDictionary(),
                  let added = values["additions"] as? NSNumber, let removed = values["deletions"] as? NSNumber else {
                throw ControlError("This source could not be estimated.")
            }
            return LineChangeStats(additions: added.intValue, deletions: removed.intValue, isApproximate: true)
        } catch { return LineChangeStats(isApproximate: true, isUnavailable: true) }
    }

    func release() { context = nil }
}

struct ReviewBuildLineCounts {
    let key: String
    var all: [String: LineChangeStats] = [:]
    var proposals: [String: [String: LineChangeStats]] = [:]
    var unassigned: [String: LineChangeStats] = [:]
}

extension ReviewRecord {
    var buildCountsKey: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return fingerprint + ":" + ControlPaths.digest((try? encoder.encode(proposals)) ?? Data())
    }
}

extension ReviewLibrary {
    /// Replays once for every proposal, using captured content even if the workspace has since changed.
    func buildCountDocuments(_ id: String) throws -> (all: [DiffDocument], proposals: [String: [DiffDocument]], unassigned: [DiffDocument]) {
        let record = try load(id)
        let before = try Dictionary(uniqueKeysWithValues: record.files.map { ($0.id, try content(id, $0.id, side: "before")) })
        let after = try Dictionary(uniqueKeysWithValues: record.files.map { ($0.id, try content(id, $0.id, side: "after")) })
        let all = record.files.map { DiffDocument(path: $0.path, original: before[$0.id] ?? "", modified: after[$0.id] ?? "", notice: $0.notice) }
        let replay = try ReviewReplay.build(record, originals: before)
        let proposals = Dictionary(uniqueKeysWithValues: replay.map { proposal in
            (proposal.proposal.id, proposal.files.map { DiffDocument(path: $0.file.path, original: $0.before, modified: $0.after, notice: $0.file.notice) })
        })
        let assigned = Set(record.proposals.flatMap(\.blockIDs))
        let unassigned = record.files.compactMap { file -> DiffDocument? in
            guard file.blocks.contains(where: { !assigned.contains($0.id) }) else { return nil }
            let last = replay.flatMap(\.files).last { $0.file.id == file.id }?.after ?? before[file.id] ?? ""
            return DiffDocument(path: file.path, original: last, modified: after[file.id] ?? "", notice: file.notice)
        }
        return (all, proposals, unassigned)
    }
}

extension WorkspaceStore {
    var excludesTestsFromTotals: Bool { buildMode || excludeTestFilesFromLineCounts }

    func reviewFileStatistics(_ review: ReviewRecord, proposalID: String? = nil, unassigned: Bool = false) -> [String: LineChangeStats] {
        var raw = review.lineStatistics(proposalID: proposalID)
        if unassigned {
            let assigned = Set(review.proposals.flatMap(\.blockIDs))
            raw = Dictionary(uniqueKeysWithValues: review.files.filter { $0.blocks.contains { !assigned.contains($0.id) } }.map { file in
                (file.path, file.blocks.reduce(into: LineChangeStats()) { stats, block in
                    if !assigned.contains(block.id) { stats.additions += block.newCount; stats.deletions += block.oldCount }
                })
            })
        }
        guard buildMode else { return raw }
        let counts = reviewBuildCounts[review.id].flatMap { $0.key == review.buildCountsKey ? $0 : nil }
        let measured = unassigned ? counts?.unassigned : proposalID.flatMap { counts?.proposals[$0] } ?? counts?.all
        return raw.reduce(into: [:]) { result, entry in
            result[entry.key] = entry.value.withBuildEstimate(measured?[entry.key])
        }
    }

    func totalLineStatistics(_ values: [String: LineChangeStats]) -> LineChangeStats {
        var total = LineChangeStats.total(values.filter { !excludesTestsFromTotals || !TestFilePath.matches($0.key) }.map(\.value))
        if buildMode, total.buildEstimate == nil { total.buildEstimate = BuildLineEstimate() }
        return total
    }

    /// Coalesces refreshes and keeps parsing/replay away from the UI actor.
    func scheduleBuildCounts() {
        let reviews = reviewMode ? reviewGroups : []
        let key = buildMode ? (reviewMode ? reviews.map { $0.id + $0.buildCountsKey }.joined(separator: "|") : fileListKey) : "off"
        guard key != buildCountsRequestKey else { return }
        buildCountsRequestKey = key
        buildCountsTask?.cancel()
        guard buildMode else { buildCountsTask = Task { await buildCounter.release() }; return }
        if !reviewMode, buildLineStatisticsKey == key { buildCountsTask = nil; return }
        let counter = buildCounter, library = reviewLibrary
        let repository = repository, sections = changeSections, baseline = resolvedBaseline, include = includeUncommitted
        let cached = reviewBuildCounts
        buildCountsTask = Task { [weak self] in
            do {
                if !reviews.isEmpty {
                    var results = cached
                    for review in reviews {
                        try Task.checkCancellation()
                        if results[review.id]?.key == review.buildCountsKey { continue }
                        let documents = try await library.buildCountDocuments(review.id)
                        var counts = ReviewBuildLineCounts(key: review.buildCountsKey)
                        for document in documents.all {
                            try Task.checkCancellation()
                            counts.all[document.path] = await counter.count(document, oldPath: review.files.first { $0.path == document.path }?.oldPath)
                        }
                        for (id, files) in documents.proposals {
                            for document in files {
                                try Task.checkCancellation()
                                counts.proposals[id, default: [:]][document.path] = await counter.count(document, oldPath: review.files.first { $0.path == document.path }?.oldPath)
                            }
                        }
                        for document in documents.unassigned { counts.unassigned[document.path] = await counter.count(document, oldPath: review.files.first { $0.path == document.path }?.oldPath) }
                        results[review.id] = counts
                    }
                    guard let self, self.buildMode, self.buildCountsRequestKey == key, !Task.isCancelled else { return }
                    let current = Set(reviews.map(\.id))
                    self.reviewBuildCounts = results.filter { current.contains($0.key) }
                } else if let repository {
                    var results: [Comparison: [String: LineChangeStats]] = [:]
                    for section in sections {
                        for change in section.changes {
                            try Task.checkCancellation()
                            let document = try await GitService.document(change.file, in: repository, comparison: section.comparison, baseline: baseline, includeUncommitted: include)
                            results[section.comparison, default: [:]][change.file.path] = await counter.count(document, oldPath: section.comparison == .unstaged ? nil : change.file.originalPath)
                        }
                    }
                    guard let self, self.buildMode, self.buildCountsRequestKey == key, !Task.isCancelled else { return }
                    self.buildLineStatistics = results
                    self.buildLineStatisticsKey = key
                }
            } catch is CancellationError { }
            catch {
                guard let self, self.buildCountsRequestKey == key else { return }
                // A failed source read never masquerades as a raw or zero build estimate.
                let unavailable = LineChangeStats(isApproximate: true, isUnavailable: true)
                if reviews.isEmpty {
                    self.buildLineStatistics = Dictionary(uniqueKeysWithValues: sections.map { ($0.comparison, Dictionary(uniqueKeysWithValues: $0.changes.map { ($0.file.path, unavailable) })) })
                } else {
                    self.reviewBuildCounts = Dictionary(uniqueKeysWithValues: reviews.map { review in
                        let all = Dictionary(uniqueKeysWithValues: review.files.map { ($0.path, unavailable) })
                        return (review.id, ReviewBuildLineCounts(key: review.buildCountsKey, all: all,
                            proposals: Dictionary(uniqueKeysWithValues: review.proposals.map { ($0.id, all) }), unassigned: all))
                    })
                }
            }
        }
    }
}
