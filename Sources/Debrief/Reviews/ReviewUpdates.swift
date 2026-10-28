import Foundation
import DebriefControl

extension ReviewLibrary {
    /// Creates a replacement snapshot in the same review group, preserving unambiguous unchanged notes.
    func update(_ id: String, expectedRevision: Int, title: String?, paths: [String]?, mutationID: String, threadID: String?) async throws -> ReviewRecord {
        let previous = try load(id)
        guard UUID(uuidString: mutationID) != nil else { throw ControlError("mutationID must be a UUID.") }
        let operationDigest = ReviewText.fingerprint([("update", id), ("revision", String(expectedRevision)), ("title", title ?? ""),
            ("paths", paths?.sorted().joined(separator: "\0") ?? "default"), ("thread", threadID ?? "")])
        let nextID = String(ControlPaths.digest(Data(mutationID.lowercased().utf8)).prefix(32))
        if let existing = try? load(nextID) {
            guard existing.previousReviewID == id, existing.mutations.contains(where: { $0.id == mutationID && $0.digest == operationDigest }) else {
                throw ControlError("This mutation ID belongs to another request.")
            }
            return existing
        }
        guard previous.revision == expectedRevision else { throw ControlError("Review revision conflict. Read the latest review before updating.") }
        try requireActive(previous)
        guard threadID == nil || previous.threadID == nil || previous.threadID == threadID else { throw ControlError("This review belongs to another thread. Choose that thread explicitly to update it.") }
        let newer = try list().first { $0.groupID == previous.groupID }
        guard newer?.id == id else { throw ControlError("This snapshot was replaced. Update the latest review in its group.") }
        guard let comparison = Comparison(rawValue: previous.comparison) else { throw ControlError("Unsupported comparison.") }
        var record = try await capture(repository: Repository(name: previous.repositoryName, directory: previous.repository), comparison: comparison,
            baseline: previous.baseline, title: title ?? previous.title, paths: paths ?? previous.files.map(\.path), mutationID: mutationID, threadID: threadID ?? previous.threadID)
        if record.previousReviewID == id { return record }
        let destination = root(record.id)
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: destination); if cached?.id == record.id { cached = nil } } }
        try requireActive(previous)
        guard try load(id).revision == expectedRevision,
              try list().first(where: { $0.groupID == previous.groupID })?.id == id else {
            throw ControlError("Review changed during capture. Read the latest snapshot before updating.")
        }
        record.seriesID = previous.groupID
        record.previousReviewID = previous.id
        record.mutations.append(AppliedMutation(id: mutationID, digest: operationDigest, revision: record.revision))
        try inheritAnnotations(from: previous, into: &record)
        try persist(record)
        committed = true
        return record
    }

    /// Projects selected text blocks onto the captured original, leaving other threads' hunks out of the diff.
    func scope(_ id: String, blockIDs: [String], expectedRevision: Int, mutationID: String) async throws -> ReviewRecord {
        let previous = try load(id)
        let selected = Set(blockIDs)
        guard !selected.isEmpty, selected.count == blockIDs.count,
              selected.isSubset(of: Set(previous.files.flatMap(\.blocks).map(\.id))) else {
            throw ControlError("Choose unique captured block IDs; an empty scope never means all changes.")
        }
        guard UUID(uuidString: mutationID) != nil else { throw ControlError("mutationID must be a UUID.") }
        let nextID = String(ControlPaths.digest(Data(mutationID.lowercased().utf8)).prefix(32))
        let requestDigest = ReviewText.fingerprint([("scope", id), ("revision", String(expectedRevision)), ("blocks", blockIDs.sorted().joined(separator: "\0"))])
        if let existing = try? load(nextID) {
            guard existing.captureRequestDigest == requestDigest else { throw ControlError("This mutation ID belongs to another request.") }
            return existing
        }
        guard previous.revision == expectedRevision else { throw ControlError("Review revision conflict. Read the latest revision before selecting blocks.") }
        try requireActive(previous)
        guard try list().first(where: { $0.groupID == previous.groupID })?.id == id else { throw ControlError("This snapshot was replaced. Scope the latest review in its group.") }
        guard busy.insert(nextID).inserted else { throw ControlError("This scope operation is still in progress.") }
        defer { busy.remove(nextID) }
        let destination = root(nextID)
        try ControlPaths.preparePrivateDirectory(destination)
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: destination); if cached?.id == nextID { cached = nil } } }
        var files: [ReviewFile] = []
        for file in previous.files {
            let blocks = file.blocks.filter { selected.contains($0.id) }
            guard !blocks.isEmpty else { continue }
            let structural = file.oldPath != nil || file.oldMode != file.newMode
            guard !structural || blocks.count == file.blocks.count else {
                throw ControlError("Keep all blocks of added, deleted, renamed, or mode-changed files together: \(file.path).")
            }
            let before = try content(id, file.id, side: "before")
            var lines = ReviewText.lines(before)
            for block in blocks.sorted(by: { $0.oldStart > $1.oldStart }) {
                let start = block.oldCount == 0 ? block.oldStart : block.oldStart - 1
                guard start >= 0, start + block.oldCount <= lines.count,
                      Array(lines[start..<(start + block.oldCount)]) == ReviewText.lines(block.before) else { throw ControlError("The selected block does not match its captured original.") }
                lines.replaceSubrange(start..<(start + block.oldCount), with: ReviewText.lines(block.after))
            }
            let after = file.notice == nil ? lines.joined() : try content(id, file.id, side: "after")
            let folder = destination.appendingPathComponent("Files/" + file.id)
            try ControlPaths.preparePrivateDirectory(folder)
            try write(Data(before.utf8), to: folder.appendingPathComponent("before.txt"))
            try write(Data(after.utf8), to: folder.appendingPathComponent("after.txt"))
            let document = DiffDocument(path: file.path, original: before, modified: after, notice: file.notice,
                originalDigest: file.originalDigest, modifiedDigest: file.notice == nil ? ControlPaths.digest(Data(after.utf8)) : file.modifiedDigest)
            let projected = try await self.blocks(fileID: file.id, document: document, folder: folder)
            files.append(ReviewFile(id: file.id, path: file.path, oldPath: file.oldPath, status: file.status, oldMode: file.oldMode, newMode: file.newMode,
                originalDigest: file.originalDigest, modifiedDigest: document.modifiedDigest, notice: file.notice, blocks: projected,
                sourceModifiedDigest: file.sourceModifiedDigest ?? file.modifiedDigest))
        }
        let fingerprint = ReviewText.fingerprint(files.map { ($0.path, ($0.oldPath ?? "") + ":" + ($0.oldMode ?? "missing") + ":" + ($0.newMode ?? "missing") + ":" + ($0.originalDigest ?? "unverified") + ":" + ($0.modifiedDigest ?? "unverified")) })
        var record = ReviewRecord(version: 1, id: nextID, title: previous.title, repository: previous.repository, repositoryName: previous.repositoryName,
            comparison: previous.comparison, baseline: previous.baseline, head: previous.head, createdAt: ISO8601DateFormatter().string(from: Date()),
            fingerprint: fingerprint, captureRequestDigest: requestDigest, files: files, revision: 1, proposals: [], explanations: [], evidence: [], mutations: [],
            threadID: previous.threadID, seriesID: previous.groupID, previousReviewID: previous.id)
        guard try load(id).revision == expectedRevision else { throw ControlError("Review changed during block selection. Read the latest revision.") }
        try inheritAnnotations(from: previous, into: &record)
        try persist(record)
        committed = true
        return record
    }

    private func inheritAnnotations(from previous: ReviewRecord, into record: inout ReviewRecord) throws {
        func signatures(_ review: ReviewRecord) -> [String: [ReviewBlock]] {
            Dictionary(grouping: review.files.flatMap { file in file.blocks.map { (file.path, $0) } }, by: { path, block in
                ReviewText.fingerprint([("path", path), ("before", block.before), ("after", block.after), ("fileLevel", String(block.fileLevel))])
            }).mapValues { $0.map(\.1) }
        }
        let old = signatures(previous), new = signatures(record)
        let exactIDs = Set(record.files.flatMap(\.blocks).map(\.id))
        var mapping: [String: String] = [:]
        for blocks in old.values { for block in blocks where exactIDs.contains(block.id) { mapping[block.id] = block.id } }
        for (key, blocks) in old where blocks.count == 1 && new[key]?.count == 1 { mapping[blocks[0].id] = new[key]![0].id }
        record.explanations = previous.explanations.compactMap { note in
            mapping[note.blockID].map { BlockExplanation(blockID: $0, kind: note.kind, what: note.what, why: note.why) }
        }
        record.proposals = previous.proposals.compactMap { proposal in
            let blocks = proposal.blockIDs.compactMap { mapping[$0] }
            return blocks.isEmpty ? nil : ProposedCommit(id: proposal.id, message: proposal.message, purpose: proposal.purpose, blockIDs: blocks, dependsOn: proposal.dependsOn)
        }
        let proposals = Set(record.proposals.map(\.id))
        record.proposals = record.proposals.map { ProposedCommit(id: $0.id, message: $0.message, purpose: $0.purpose, blockIDs: $0.blockIDs, dependsOn: $0.dependsOn.filter(proposals.contains)) }
        for item in previous.evidence where proposals.contains(item.proposalID) {
            let links = item.blockIDs?.compactMap { mapping[$0] }
            let copied = ReviewEvidence(id: item.id, proposalID: item.proposalID, caption: item.caption, stateID: item.stateID, scope: item.scope,
                phase: item.phase, relativePath: item.relativePath, digest: item.digest, capturedAt: item.capturedAt, provenance: item.provenance,
                importedAt: item.importedAt, purgedAt: item.purgedAt, blockIDs: links)
            if item.purgedAt == nil {
                let destination = root(record.id).appendingPathComponent(item.relativePath)
                try ControlPaths.preparePrivateDirectory(destination.deletingLastPathComponent())
                let source = root(previous.id).appendingPathComponent(item.relativePath)
                // Imported pixels are immutable; independent directory links avoid rewriting images on every update.
                do { try FileManager.default.linkItem(at: source, to: destination) }
                catch { try FileManager.default.copyItem(at: source, to: destination) }
            }
            record.evidence.append(copied)
        }
    }
}
