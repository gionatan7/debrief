import Foundation
import DebriefControl

struct ReviewBlock: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let fileID: String
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    let before: String
    let after: String
    let fileLevel: Bool
}

struct ReviewFile: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let path: String
    let oldPath: String?
    let status: String
    let oldMode: String?
    let newMode: String?
    let originalDigest: String?
    let modifiedDigest: String?
    let notice: String?
    let blocks: [ReviewBlock]
    var sourceModifiedDigest: String? = nil
}

struct ProposedCommit: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let message: String
    let purpose: String
    let blockIDs: [String]
    let dependsOn: [String]
    var title: String { String(message.split(separator: "\n", maxSplits: 1).first ?? "") }
}

struct BlockExplanation: Codable, Equatable, Sendable {
    let blockID: String
    let kind: String
    let what: String
    let why: String
}

struct ReviewSubmission: Codable, Sendable {
    let version: Int
    let reviewID: String
    let expectedRevision: Int
    let mutationID: String
    let proposals: [ProposedCommit]
    let explanations: [BlockExplanation]
    var merge: Bool? = nil
}

struct ReviewEvidence: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let proposalID: String
    let caption: String
    let stateID: String
    let scope: String
    let phase: String
    let relativePath: String
    let digest: String
    let capturedAt: String?
    let provenance: String
    var importedAt: String? = nil
    var purgedAt: String? = nil
    var blockIDs: [String]? = nil
}

struct EvidenceInput: Codable, Sendable {
    let reviewID: String
    let expectedRevision: Int
    let mutationID: String
    let proposalID: String
    let path: String
    let caption: String
    let stateID: String
    let scope: String
    let phase: String
    let capturedAt: String?
    var blockIDs: [String]? = nil
}

struct AppliedMutation: Codable, Sendable {
    let id: String
    let digest: String
    let revision: Int
}

struct ReviewRecord: Codable, Identifiable, Sendable {
    let version: Int
    let id: String
    let title: String
    let repository: String
    let repositoryName: String
    let comparison: String
    let baseline: String?
    let head: String?
    let createdAt: String
    let fingerprint: String
    let captureRequestDigest: String
    let files: [ReviewFile]
    var revision: Int
    var proposals: [ProposedCommit]
    var explanations: [BlockExplanation]
    var evidence: [ReviewEvidence]
    var mutations: [AppliedMutation]
    var threadID: String? = nil
    var seriesID: String? = nil
    var previousReviewID: String? = nil

    var groupID: String { seriesID ?? id }

    func files(in proposalID: String?) -> [ReviewFile] {
        guard let proposal = proposals.first(where: { $0.id == proposalID }) else { return files }
        let included = Set(proposal.blockIDs)
        return files.filter { $0.blocks.contains { included.contains($0.id) } }
    }

    func lineStatistics(proposalID: String? = nil) -> [String: LineChangeStats] {
        let included = proposals.first { $0.id == proposalID }.map { Set($0.blockIDs) }
        return Dictionary(uniqueKeysWithValues: files(in: proposalID).map { file in
            (file.path, file.blocks.reduce(into: LineChangeStats()) { result, block in
                guard included == nil || included!.contains(block.id) else { return }
                result.additions += block.newCount; result.deletions += block.oldCount
            })
        })
    }
}

struct ProposalState: Codable, Sendable {
    let proposalID: String
    let before: String
    let after: String
}

struct ReviewValidation: Codable, Sendable {
    let reviewID: String
    let revision: Int
    let fingerprint: String
    let sourceState: String
    let sequence: String
    let complete: Bool
    let issues: [String]
    let unexplainedBlockIDs: [String]
    let unassignedBlockIDs: [String]
    let proposalStates: [ProposalState]
    let evidenceStatus: [String: String]
}

enum ReviewText {
    static func lines(_ text: String) -> [String] {
        let bytes = Array(text.utf8)
        var result: [String] = []
        var start = 0
        for index in bytes.indices where bytes[index] == 10 {
            result.append(String(decoding: bytes[start...index], as: UTF8.self))
            start = index + 1
        }
        if start < bytes.count { result.append(String(decoding: bytes[start...], as: UTF8.self)) }
        return result
    }

    static func fingerprint(_ values: [(String, String)]) -> String {
        let text = values.sorted { $0.0 < $1.0 }.map { "\($0.0.utf8.count):\($0.0)\($0.1.utf8.count):\($0.1)" }.joined()
        return ControlPaths.digest(Data(text.utf8))
    }
}
