// Parses NUL-delimited Git output, preserving spaces and newlines in paths.
import Foundation

enum GitParsing {
    /// --numstat -z uses an empty path followed by two NUL records for renames.
    static func lineStatistics(_ data: Data) -> [String: LineChangeStats] {
        lineStatistics(data.split(separator: 0, omittingEmptySubsequences: false)[...])
    }

    private static func lineStatistics(_ records: ArraySlice<Data.SubSequence>) -> [String: LineChangeStats] {
        var result: [String: LineChangeStats] = [:]
        var index = records.startIndex
        while index < records.endIndex {
            let fields = records[index].split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
            index += 1
            guard fields.count == 3 else { continue }
            var path = String(decoding: fields[2], as: UTF8.self)
            if path.isEmpty {
                guard index + 1 < records.endIndex else { break }
                path = String(decoding: records[index + 1], as: UTF8.self)
                index += 2
            }
            let added = Int(String(decoding: fields[0], as: UTF8.self))
            let removed = Int(String(decoding: fields[1], as: UTF8.self))
            result[path] = LineChangeStats(additions: added ?? 0, deletions: removed ?? 0, isBinary: added == nil || removed == nil)
        }
        return result
    }

    /// With --raw --numstat -z, Git writes all raw entries before the line counts.
    static func commitChanges(_ data: Data) throws -> CommitChanges {
        let records = data.split(separator: 0, omittingEmptySubsequences: false)
        var files: [ChangedFile] = []
        var index = 0
        while index < records.count, records[index].first == UInt8(ascii: ":") {
            let header = String(decoding: records[index], as: UTF8.self).split(separator: " ")
            guard header.count == 5, let status = header[4].first else {
                throw RepositoryError(message: "Git returned an invalid commit file record.")
            }
            let renamed = status == "R" || status == "C"
            let destination = index + (renamed ? 2 : 1)
            guard destination < records.count, !records[destination].isEmpty,
                  !records[index + 1].isEmpty else {
                throw RepositoryError(message: "Git returned an incomplete commit path.")
            }
            let path = String(decoding: records[destination], as: UTF8.self)
            let original = renamed ? String(decoding: records[index + 1], as: UTF8.self) : nil
            files.append(ChangedFile(path: path, originalPath: original, worktreeStatus: String(status),
                                     isSubmodule: header[0] == ":160000" || header[1] == "160000"))
            index = destination + 1
        }
        return CommitChanges(files: files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending },
                             statistics: lineStatistics(records[index...]))
    }

    /// Parses porcelain v2 including the extra path record used by renames.
    static func status(_ data: Data, repository: Repository) -> Repository {
        let records = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        var result = repository
        result.changes = []
        result.error = nil
        result.upstream = nil
        result.ahead = 0
        result.behind = 0
        result.isDetached = false
        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            if record.hasPrefix("# branch.head ") {
                result.branch = String(record.dropFirst(14))
            } else if record.hasPrefix("# branch.oid ") {
                let oid = String(record.dropFirst(13))
                result.head = oid == "(initial)" ? nil : oid
            } else if record.hasPrefix("# branch.upstream ") {
                result.upstream = String(record.dropFirst(18))
            } else if record.hasPrefix("# branch.ab ") {
                let counts = record.dropFirst(12).split(separator: " ")
                if counts.count == 2 {
                    result.ahead = Int(counts[0].dropFirst()) ?? 0
                    result.behind = Int(counts[1].dropFirst()) ?? 0
                }
            } else if record.hasPrefix("? ") {
                result.changes.append(ChangedFile(path: String(record.dropFirst(2)), indexStatus: "?", worktreeStatus: "?"))
            } else if let kind = record.first, ["1", "2", "u"].contains(kind) {
                let count = kind == "1" ? 8 : kind == "2" ? 9 : 10
                let fields = record.split(separator: " ", maxSplits: count).map(String.init)
                guard fields.count == count + 1, fields[1].count == 2 else { continue }
                var file = ChangedFile(
                    path: fields[count],
                    indexStatus: String(fields[1].prefix(1)),
                    worktreeStatus: String(fields[1].suffix(1)),
                    isSubmodule: fields[2].hasPrefix("S")
                )
                let indexObjectID = fields[kind == "u" ? 8 : 7]
                if indexObjectID.contains(where: { $0 != "0" }) { file.indexObjectID = indexObjectID }
                if kind == "2", index < records.count {
                    file.originalPath = records[index]
                    index += 1
                }
                result.changes.append(file)
            }
        }
        if result.branch == "(detached)" {
            result.isDetached = true
            result.branch = String((result.head ?? "detached").prefix(8))
        }
        // A staged deletion and an untracked replacement can share the same path.
        var byPath: [String: ChangedFile] = [:]
        for file in result.changes {
            if file.isUntracked, var previous = byPath[file.path] {
                previous.worktreeStatus = "?"
                byPath[file.path] = previous
            } else { byPath[file.path] = file }
        }
        result.changes = byPath.values.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return result
    }

    /// Parses --name-status -z, where rename and copy entries contain two paths.
    static func changedPaths(_ data: Data) -> [ChangedFile] {
        let fields = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        var files: [ChangedFile] = []
        var index = 0
        while index + 1 < fields.count {
            let status = String(fields[index].prefix(1))
            let path = fields[index + 1]
            index += 2
            if ["R", "C"].contains(status), index < fields.count {
                files.append(ChangedFile(path: fields[index], originalPath: path, worktreeStatus: status))
                index += 1
            } else {
                files.append(ChangedFile(path: path, worktreeStatus: status))
            }
        }
        return files
    }
}
