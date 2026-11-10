import Foundation
import JavaScriptCore
import DebriefControl

/// The compiler is loaded only in Build mode, confined to this serial background actor.
actor BuildLineCounter {
    private var context: JSContext?
    private enum Measurement {
        case text(Int), binary, unavailable

        func change(to after: Measurement) -> LineChangeStats {
            if case .binary = self { return LineChangeStats(isBinary: true, isApproximate: true) }
            if case .binary = after { return LineChangeStats(isBinary: true, isApproximate: true) }
            guard case .text(let before) = self, case .text(let after) = after else {
                return LineChangeStats(isApproximate: true, isUnavailable: true)
            }
            return LineChangeStats(additions: max(0, after - before), deletions: max(0, before - after), isApproximate: true)
        }
    }
    private struct CacheEntry {
        let measurement: Measurement
        var used: UInt64
    }
    static let maximumCacheBytes = 8 * 1024 * 1024
    static let maximumCacheEntries = 4096
    private var cache: [BuildSource: CacheEntry] = [:]
    private(set) var cacheBytes = 0
    private var usage: UInt64 = 0
    var cachedSourceCount: Int { cache.count }

    private func cached(_ source: BuildSource) -> Measurement? {
        guard var entry = cache[source] else { return nil }
        usage &+= 1
        entry.used = usage
        cache[source] = entry
        return entry.measurement
    }

    private func remember(_ value: Measurement, for source: BuildSource) {
        let cost = source.cacheCost
        guard cost > 0, cost <= Self.maximumCacheBytes, cache[source] == nil else { return }
        if cache.count >= Self.maximumCacheEntries || cacheBytes + cost > Self.maximumCacheBytes {
            // Evict a group of old entries so a large refresh cannot trigger a sort for every insertion.
            for key in cache.keys.sorted(by: { cache[$0]!.used < cache[$1]!.used }) {
                if cache.count < Self.maximumCacheEntries * 3 / 4,
                   cacheBytes + cost <= Self.maximumCacheBytes * 3 / 4 { break }
                cache.removeValue(forKey: key)
                cacheBytes -= key.cacheCost
            }
        }
        usage &+= 1
        cache[source] = CacheEntry(measurement: value, used: usage)
        cacheBytes += cost
    }

    private func measure(path: String, text: String) -> Measurement {
        if text.isEmpty { return .text(0) }
        do {
            if context == nil {
                guard let url = Bundle.module.url(forResource: "build-counts", withExtension: "js", subdirectory: "Resources"),
                      let engine = JSContext() else { return .unavailable }
                engine.evaluateScript(try String(contentsOf: url, encoding: .utf8))
                guard engine.exception == nil else { return .unavailable }
                context = engine
            }
            guard let context else { return .unavailable }
            context.exception = nil
            let result = context.objectForKeyedSubscript("debriefBuildLineCount")?.call(withArguments: [path, text])
            guard context.exception == nil, let result, result.isNumber else { return .unavailable }
            return .text(Int(result.toInt32()))
        } catch { return .unavailable }
    }

    private func measure(path: String, data: Data) -> Measurement {
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return .binary }
        return measure(path: path, text: text)
    }

    func count(_ document: DiffDocument, oldPath: String? = nil) -> LineChangeStats {
        if document.images != nil || ImageContent.supports(document.path) || document.notice?.hasPrefix("Binary") == true {
            return LineChangeStats(isBinary: true, isApproximate: true)
        }
        guard document.notice == nil else { return LineChangeStats(isApproximate: true, isUnavailable: true) }
        return measure(path: oldPath ?? document.path, text: document.original)
            .change(to: measure(path: document.path, text: document.modified))
    }

    func liveCounts(in repository: Repository, sections: [ChangeSection], baseline: String?, includeUncommitted: Bool)
        async throws -> [Comparison: [String: LineChangeStats]] {
        var results: [Comparison: [String: LineChangeStats]] = [:]
        var pairs: [(comparison: Comparison, path: String, before: BuildSource, after: BuildSource)] = []
        var measurements: [BuildSource: Measurement] = [.missing: .text(0), .unavailable: .unavailable]
        var blobSources: [(source: BuildSource, reference: String)] = []
        var pending = Set<BuildSource>()
        for section in sections {
            for change in section.changes {
                try Task.checkCancellation()
                let file = change.file
                if ImageContent.supports(file.path) || file.originalPath.map(ImageContent.supports) == true {
                    results[section.comparison, default: [:]][file.path] = LineChangeStats(isBinary: true, isApproximate: true)
                    continue
                }
                if file.isSubmodule {
                    results[section.comparison, default: [:]][file.path] = LineChangeStats(isApproximate: true, isUnavailable: true)
                    continue
                }
                let pair = BuildSource.pair(for: file, in: repository, comparison: section.comparison,
                                            baseline: baseline, includeUncommitted: includeUncommitted)
                pairs.append((section.comparison, file.path, pair.before, pair.after))
                for source in [pair.before, pair.after] where measurements[source] == nil {
                    if let value = cached(source) {
                        measurements[source] = value
                    } else if case .blob(let reference, _) = source {
                        if pending.insert(source).inserted { blobSources.append((source, reference)) }
                    } else if case .working(let path, _) = source {
                        if let data = try? GitService.workingFile(path, repository: repository),
                           BuildSource.workingFile(path, in: repository) == source {
                            let value = measure(path: path, data: data)
                            measurements[source] = value
                            remember(value, for: source)
                        } else { measurements[source] = .unavailable }
                    }
                }
            }
        }
        for start in stride(from: 0, to: blobSources.count, by: 256) {
            try Task.checkCancellation()
            let sources = blobSources[start..<min(start + 256, blobSources.count)]
            let infos = try await GitService.buildBlobInfo(sources.map(\.reference), in: repository)
            var batch: [Blob] = []
            var bytes = 0
            for (request, info) in zip(sources, infos) {
                switch info {
                case .missing: measurements[request.source] = .text(0); remember(.text(0), for: request.source)
                case .unavailable: measurements[request.source] = .unavailable; remember(.unavailable, for: request.source)
                case let .blob(id, size):
                    if !batch.isEmpty, bytes + size + 256 > 8 * 1024 * 1024 {
                        for (source, value) in try await measureBatch(batch, in: repository) { measurements[source] = value }
                        batch.removeAll(keepingCapacity: true)
                        bytes = 0
                    }
                    batch.append(Blob(source: request.source, id: id, size: size))
                    bytes += size + 256
                }
            }
            if !batch.isEmpty {
                for (source, value) in try await measureBatch(batch, in: repository) { measurements[source] = value }
            }
        }
        for (comparison, path, before, after) in pairs {
            try Task.checkCancellation()
            results[comparison, default: [:]][path] = (measurements[before] ?? .unavailable)
                .change(to: measurements[after] ?? .unavailable)
        }
        return results
    }

    private struct Blob {
        let source: BuildSource
        let id: String
        let size: Int
    }

    private func measureBatch(_ batch: [Blob], in repository: Repository) async throws -> [(BuildSource, Measurement)] {
        let bodies = try await GitService.buildBlobs(batch.map { ($0.id, $0.size) }, in: repository)
        return try zip(batch, bodies).map { entry, data in
            try Task.checkCancellation()
            guard case .blob(_, let path) = entry.source else { return (entry.source, .unavailable) }
            let value = measure(path: path, data: data)
            remember(value, for: entry.source)
            return (entry.source, value)
        }
    }

    func release() {
        context = nil
        cache.removeAll()
        cacheBytes = 0
    }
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
        let repository = repository, sections = changeSections, baseline = resolvedBaseline, include = includeUncommitted
        let key: String
        if !buildMode {
            key = "off"
        } else if reviewMode {
            key = "review|" + reviews.map { $0.id + $0.buildCountsKey }.joined(separator: "|")
        } else if let repository, let baseline,
                  let target = GitService.comparisonTarget(comparison, in: repository, includeUncommitted: include) {
            key = "committed|\(comparison.rawValue)|\(baseline)|\(target)"
        } else {
            key = fileListKey
        }
        guard key != buildCountsRequestKey else { return }
        buildCountsRequestKey = key
        buildCountsTask?.cancel()
        guard buildMode else {
            buildCountsTask = nil
            buildCounter = BuildLineCounter()
            buildLineStatistics = [:]
            reviewBuildCounts = [:]
            return
        }
        let counter = buildCounter, library = reviewLibrary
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
                    let results = try await counter.liveCounts(in: repository, sections: sections, baseline: baseline, includeUncommitted: include)
                    guard let self, self.buildMode, self.buildCountsRequestKey == key, !Task.isCancelled else { return }
                    if self.buildLineStatistics != results { self.buildLineStatistics = results }
                }
            } catch is CancellationError { }
            catch {
                guard let self, self.buildCountsRequestKey == key, !Task.isCancelled else { return }
                self.buildCountsRequestKey = nil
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
