import Darwin
import Foundation

enum BuildSource: Hashable, Sendable {
    case missing
    case unavailable
    case blob(reference: String, path: String)
    case working(path: String, stamp: FileStamp)

    struct FileStamp: Hashable, Sendable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modified: Int
        let modifiedNanoseconds: Int
        let changed: Int
        let changedNanoseconds: Int
    }

    static func workingFile(_ path: String, in repository: Repository) -> BuildSource {
        var info = stat()
        let url = URL(fileURLWithPath: repository.directory).appendingPathComponent(path)
        guard lstat(url.path, &info) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? .missing : .unavailable
        }
        let kind = Int(info.st_mode) & Int(S_IFMT)
        guard kind == Int(S_IFREG) || kind == Int(S_IFLNK), info.st_size <= GitService.maximumFileSize else {
            return .unavailable
        }
        return .working(path: path, stamp: FileStamp(device: info.st_dev, inode: info.st_ino, size: info.st_size,
            modified: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
            changed: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec))
    }

    static func pair(for file: ChangedFile, in repository: Repository, comparison: Comparison,
                     baseline: String?, includeUncommitted: Bool) -> (before: BuildSource, after: BuildSource) {
        let oldPath = comparison == .unstaged ? file.path : (file.originalPath ?? file.path)
        let before: BuildSource
        if comparison == .unstaged {
            before = file.indexObjectID.map { .blob(reference: $0, path: oldPath) } ?? .missing
        } else if file.isUntracked && !comparison.usesBase {
            before = .missing
        } else {
            let revision = comparison.usesBase ? baseline : repository.head
            before = revision.map { .blob(reference: $0 + ":" + oldPath, path: oldPath) } ?? .missing
        }
        let after: BuildSource
        if let target = GitService.comparisonTarget(comparison, in: repository, includeUncommitted: includeUncommitted) {
            after = .blob(reference: target + ":" + file.path, path: file.path)
        } else if comparison == .staged {
            after = file.indexObjectID.map { .blob(reference: $0, path: file.path) } ?? .missing
        } else {
            after = workingFile(file.path, in: repository)
        }
        return (before, after)
    }

    var cacheCost: Int {
        switch self {
        case let .blob(reference, path): return 256 + reference.utf8.count + path.utf8.count
        case let .working(path, _): return 256 + path.utf8.count
        case .missing, .unavailable: return 0
        }
    }
}

extension GitService {
    enum BuildBlobInfo: Equatable, Sendable {
        case missing
        case unavailable
        case blob(id: String, size: Int)

        fileprivate init(header: Data.SubSequence) {
            let text = String(decoding: header, as: UTF8.self)
            if text.hasSuffix(" missing") { self = .missing; return }
            let fields = text.split(separator: " ")
            guard fields.count == 3, fields[1] == "blob", let size = Int(fields[2]),
                  (0...GitService.maximumFileSize).contains(size) else { self = .unavailable; return }
            self = .blob(id: String(fields[0]), size: size)
        }
    }

    private static func buildBatch(_ operation: String, requests: [String], in repository: Repository,
                                   maximumOutputSize: Int) async throws -> Data {
        let output = try await CommandRunner.run(GitService.resolvedExecutable, ["--no-optional-locks", "--literal-pathspecs", "-C",
            repository.directory, "cat-file", operation, "-Z"],
            input: Data((requests.joined(separator: "\0") + "\0").utf8), maximumOutputSize: maximumOutputSize)
        guard output.status == 0, !output.truncated else {
            throw RepositoryError(message: "Could not read the Build source batch.")
        }
        return output.data
    }

    /// Inspect sizes first so oversized objects are never streamed into the application.
    static func buildBlobInfo(_ references: [String], in repository: Repository) async throws -> [BuildBlobInfo] {
        guard !references.isEmpty else { return [] }
        let data = try await buildBatch("--batch-check", requests: references, in: repository,
            maximumOutputSize: references.reduce(0) { $0 + $1.utf8.count + 256 })
        let records = data.split(separator: 0)
        guard data.last == 0, records.count == references.count else {
            throw RepositoryError(message: "Git returned incomplete Build source metadata.")
        }
        return records.map { BuildBlobInfo(header: $0) }
    }

    /// Each body is length-framed: a blob may contain newlines or NUL bytes.
    static func buildBlobs(_ objects: [(id: String, size: Int)], in repository: Repository) async throws -> [Data] {
        guard !objects.isEmpty else { return [] }
        let data = try await buildBatch("--batch", requests: objects.map(\.id), in: repository,
            maximumOutputSize: objects.reduce(0) { $0 + $1.size + 256 })
        var cursor = data.startIndex
        let result = try objects.map { object in
            guard let headerEnd = data[cursor...].firstIndex(of: 0),
                  BuildBlobInfo(header: data[cursor..<headerEnd]) == .blob(id: object.id, size: object.size),
                  let end = data.index(headerEnd + 1, offsetBy: object.size, limitedBy: data.endIndex),
                  end < data.endIndex, data[end] == 0 else {
                throw RepositoryError(message: "Git returned an incomplete Build source body.")
            }
            cursor = end + 1
            return Data(data[(headerEnd + 1)..<end])
        }
        guard cursor == data.endIndex else { throw RepositoryError(message: "Git returned extra Build source bodies.") }
        return result
    }
}
