import Foundation
import DebriefControl

struct ProposalFile: Sendable {
    let file: ReviewFile
    let before: String
    let after: String
    let structural: Bool
}

struct ProposalReplay: Sendable {
    let proposal: ProposedCommit
    let state: ProposalState
    let files: [ProposalFile]
}

enum ReviewReplay {
    /// Replays snapshot-bound blocks in proposal order without touching the repository or index.
    static func build(_ review: ReviewRecord, originals: [String: String]) throws -> [ProposalReplay] {
        var text = originals
        var applied = Set<String>()
        var completed = Set<String>()
        var visible = Dictionary(uniqueKeysWithValues: review.files.map { ($0.id, false) })
        var results: [ProposalReplay] = []
        let byID = Dictionary(uniqueKeysWithValues: review.files.flatMap(\.blocks).map { ($0.id, $0) })
        let files = Dictionary(uniqueKeysWithValues: review.files.map { ($0.id, $0) })
        func stateID() -> String {
            ReviewText.fingerprint(review.files.compactMap { file in
                let changed = visible[file.id] == true
                let mode = changed ? file.newMode : file.oldMode
                guard let mode else { return nil }
                let path = changed ? file.path : file.oldPath ?? file.path
                return (path, mode + ":" + ControlPaths.digest(Data((text[file.id] ?? "").utf8)))
            })
        }
        for proposal in review.proposals {
            guard proposal.dependsOn.allSatisfy(completed.contains) else { throw ControlError("Proposal \(proposal.id) depends on a proposal that must appear earlier.") }
            let before = stateID()
            var affected: [String: String] = [:]
            for blockID in proposal.blockIDs {
                guard let block = byID[blockID], let file = files[block.fileID], !applied.contains(blockID) else {
                    throw ControlError("Unknown or duplicate block in proposal \(proposal.id).")
                }
                if affected[file.id] == nil { affected[file.id] = text[file.id] ?? "" }
                let structural = file.oldPath != nil || file.oldMode != file.newMode
                if structural && !Set(file.blocks.map(\.id)).isSubset(of: Set(proposal.blockIDs)) {
                    throw ControlError("Renames, additions, deletions, and mode changes must keep all blocks of \(file.path) in one proposal.")
                }
                let shift = file.blocks.filter { applied.contains($0.id) && $0.oldStart < block.oldStart }
                    .reduce(0) { $0 + $1.newCount - $1.oldCount }
                let start = (block.oldCount == 0 ? block.oldStart : block.oldStart - 1) + shift
                var lines = ReviewText.lines(text[file.id] ?? "")
                let expected = ReviewText.lines(block.before)
                guard start >= 0, start + block.oldCount <= lines.count,
                      Array(lines[start..<(start + block.oldCount)]) == expected else {
                    throw ControlError("Block \(block.id) does not apply to its predecessor state.")
                }
                lines.replaceSubrange(start..<(start + block.oldCount), with: ReviewText.lines(block.after))
                text[file.id] = lines.joined()
                applied.insert(blockID)
                visible[file.id] = true
            }
            let changed = affected.keys.sorted().compactMap { id -> ProposalFile? in
                guard let file = files[id] else { return nil }
                return ProposalFile(file: file, before: affected[id] ?? "", after: text[id] ?? "",
                                    structural: file.oldPath != nil || file.oldMode != file.newMode)
            }
            results.append(ProposalReplay(proposal: proposal, state: ProposalState(proposalID: proposal.id, before: before, after: stateID()), files: changed))
            completed.insert(proposal.id)
        }
        return results
    }

    /// Generates a portable Git patch from captured content, with C-quoted repository-relative paths.
    static func patch(_ replay: ProposalReplay) async throws -> String {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-patch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        var patches = ""
        for change in replay.files {
            let file = change.file
            guard file.notice == nil else { throw ControlError("Patch replay is unavailable for \(file.path): \(file.notice ?? "unsupported file").") }
            let old = file.oldPath ?? file.path
            if let oldMode = file.oldMode, let newMode = file.newMode, oldMode.prefix(3) != newMode.prefix(3) {
                // Git represents regular-file/symlink conversions as deletion plus creation.
                let deleted = ReviewFile(id: file.id, path: old, oldPath: nil, status: "D", oldMode: oldMode, newMode: nil,
                                         originalDigest: file.originalDigest, modifiedDigest: nil, notice: nil, blocks: [])
                let added = ReviewFile(id: file.id, path: file.path, oldPath: nil, status: "A", oldMode: nil, newMode: newMode,
                                       originalDigest: nil, modifiedDigest: file.modifiedDigest, notice: nil, blocks: [])
                let changes = [ProposalFile(file: deleted, before: change.before, after: "", structural: true),
                               ProposalFile(file: added, before: "", after: change.after, structural: true)]
                patches += try await patch(ProposalReplay(proposal: replay.proposal, state: replay.state, files: changes))
                continue
            }
            let before = temporary.appendingPathComponent("before")
            let after = temporary.appendingPathComponent("after")
            try Data(change.before.utf8).write(to: before)
            try Data(change.after.utf8).write(to: after)
            let result = try await CommandRunner.run(GitService.resolvedExecutable, ["diff", "--no-index", "--no-ext-diff", "--no-textconv", "--text", "--unified=3", "--", before.path, after.path])
            guard result.status == 0 || result.status == 1 else { throw ControlError("Couldn't construct the proposed patch.") }
            patches += "diff --git \(quoted("a/" + old)) \(quoted("b/" + file.path))\n"
            if file.oldMode == nil { patches += "new file mode \(file.newMode ?? "100644")\n" }
            else if file.newMode == nil { patches += "deleted file mode \(file.oldMode ?? "100644")\n" }
            else if file.oldMode != file.newMode { patches += "old mode \(file.oldMode!)\nnew mode \(file.newMode!)\n" }
            if file.oldPath != nil {
                patches += "rename from \(quoted(old))\nrename to \(quoted(file.path))\n"
            }
            if let range = result.text.range(of: "@@ ") {
                patches += "--- \(file.oldMode == nil ? "/dev/null" : quoted("a/" + old))\n"
                patches += "+++ \(file.newMode == nil ? "/dev/null" : quoted("b/" + file.path))\n"
                patches += result.text[range.lowerBound...]
            } else if file.oldPath != nil { patches += "similarity index 100%\n" }
        }
        return patches
    }

    static func verify(_ replays: [ProposalReplay], originals: [String: String], files: [ReviewFile]) async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-replay-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        for file in files where file.oldMode != nil {
            let url = temporary.appendingPathComponent(file.oldPath ?? file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if file.oldMode == "120000" {
                try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: originals[file.id] ?? "")
            } else {
                try Data((originals[file.id] ?? "").utf8).write(to: url)
                try FileManager.default.setAttributes([.posixPermissions: file.oldMode == "100755" ? 0o755 : 0o644], ofItemAtPath: url.path)
            }
        }
        for replay in replays {
            let patch = try await patch(replay)
            if patch.isEmpty { continue }
            let check = try await CommandRunner.run(GitService.resolvedExecutable, ["-C", temporary.path, "apply", "--check", "--whitespace=nowarn", "-"], input: Data(patch.utf8))
            guard check.status == 0 else { throw ControlError("Proposal \(replay.proposal.id) does not apply cleanly: " + String(decoding: check.error, as: UTF8.self)) }
            let apply = try await CommandRunner.run(GitService.resolvedExecutable, ["-C", temporary.path, "apply", "--whitespace=nowarn", "-"], input: Data(patch.utf8))
            guard apply.status == 0 else { throw ControlError("Couldn't replay proposal \(replay.proposal.id).") }
        }
    }

    private static func quoted(_ path: String) -> String {
        "\"" + path.utf8.map { byte -> String in
            if byte < 32 || byte >= 127 || byte == 34 || byte == 92 { return String(format: "\\%03o", byte) }
            return String(UnicodeScalar(byte))
        }.joined() + "\""
    }
}
