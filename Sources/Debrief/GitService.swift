// Read-only Git operations; selected file contents are fetched on demand.
import Foundation
import DebriefControl

enum GitService {
    static let maximumFileSize = 2 * 1024 * 1024

    /// Runs Git with literal paths and optional index writes disabled.
    static func command(_ directory: String, _ arguments: [String]) async throws -> CommandOutput {
        try await CommandRunner.run("/usr/bin/git", ["--no-optional-locks", "--literal-pathspecs", "-C", directory] + arguments)
    }

    static func checked(_ directory: String, _ arguments: [String]) async throws -> Data {
        let output = try await command(directory, arguments)
        guard output.status == 0 else {
            throw RepositoryError(message: String(decoding: output.error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output.data
    }

    static func root(at directory: String) async throws -> String? {
        let result = try await command(directory, ["rev-parse", "--show-toplevel"])
        guard result.status == 0 else { return nil }
        return URL(fileURLWithPath: result.text.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath().path
    }

    static func status(_ repository: Repository) async throws -> Repository {
        let data = try await checked(repository.directory, ["status", "--porcelain=v2", "--branch", "--untracked-files=all", "-z"])
        var result = GitParsing.status(data, repository: repository)
        let directory = try await checked(repository.directory, ["rev-parse", "--absolute-git-dir"])
        result.gitDirectory = String(decoding: directory, as: UTF8.self).trimmingCharacters(in: .newlines)
        return result
    }

    /// Resolves a user reference to a commit before it is used in other commands.
    static func resolve(_ reference: String, in repository: Repository) async throws -> String {
        let data = try await checked(repository.directory, ["rev-parse", "--verify", "--end-of-options", reference + "^{commit}"])
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    static func files(in repository: Repository, comparison: Comparison, baseline: String?) async throws -> [ChangedFile] {
        switch comparison {
        case .combined: return repository.changes
        case .unstaged: return repository.changes.filter { $0.worktreeStatus != "." }
        case .staged: return repository.changes.filter { $0.indexStatus != "." && !$0.isUntracked }
        case .baseline:
            guard let baseline else { return [] }
            let data = try await checked(repository.directory, ["diff", "--no-ext-diff", "--name-status", "-z", "-M", baseline, "--"])
            var result = GitParsing.changedPaths(data)
            let known = Set(result.map(\.path))
            result += repository.changes.filter { $0.hasUntrackedContent && !known.contains($0.path) }
            return result.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }
    }

    /// Loads Git blobs and working files using Git's symlink and rename semantics.
    static func document(_ file: ChangedFile, in repository: Repository, comparison: Comparison, baseline: String?, recordDigests: Bool = false) async throws -> DiffDocument {
        var document = DiffDocument(path: file.path)
        if file.isSubmodule {
            document.notice = "Submodule changed. Open its repository to review the files."
            return document
        }
        let originalPath = comparison == .unstaged ? file.path : (file.originalPath ?? file.path)
        let originalRevision: String?
        switch comparison {
        case .unstaged:
            originalRevision = nil
            document.originalLabel = file.isConflicted ? "Index (ours)" : "Index"
        case .baseline:
            originalRevision = baseline
            document.originalLabel = String((baseline ?? "").prefix(8))
        case .combined, .staged:
            originalRevision = repository.head
            document.originalLabel = "HEAD"
        }
        do {
            let original: Data
            if (file.isUntracked && comparison != .baseline) || (originalRevision == nil && comparison != .unstaged) {
                original = Data()
            } else {
                original = try await blob(originalPath, revision: originalRevision, repository: repository, conflicted: file.isConflicted)
            }
            let modified: Data
            if comparison == .staged {
                document.modifiedLabel = "Index"
                modified = try await blob(file.path, revision: nil, repository: repository, conflicted: file.isConflicted)
            } else {
                modified = try workingFile(file.path, repository: repository)
            }
            if recordDigests {
                document.originalDigest = ControlPaths.digest(original)
                document.modifiedDigest = ControlPaths.digest(modified)
            }
            guard !original.contains(0), !modified.contains(0),
                  let before = String(data: original, encoding: .utf8), let after = String(data: modified, encoding: .utf8) else {
                document.notice = "Binary or non-UTF-8 file. Reveal it in Finder to inspect it."
                return document
            }
            document.original = before
            document.modified = after
        } catch let error as RepositoryError where error.message.hasPrefix("Preview limited") {
            document.notice = error.message
        }
        return document
    }

    private static func blob(_ path: String, revision: String?, repository: Repository, conflicted: Bool) async throws -> Data {
        let object = revision.map { $0 + ":" + path } ?? ((conflicted ? ":2:" : ":") + path)
        // NUL framing preserves newline-containing paths; one process returns metadata and bytes.
        let output = try await CommandRunner.run("/usr/bin/git", ["--no-optional-locks", "--literal-pathspecs", "-C", repository.directory,
                                                                 "cat-file", "--batch", "-Z"],
                                                 input: Data((object + "\0").utf8), maximumOutputSize: maximumFileSize + 256)
        if output.truncated {
            throw RepositoryError(message: "Preview limited to files under 2 MB. Reveal this file in Finder to inspect it.")
        }
        guard output.status == 0, let end = output.data.firstIndex(of: 0) else {
            throw RepositoryError(message: String(decoding: output.error, as: UTF8.self))
        }
        let header = String(decoding: output.data[..<end], as: UTF8.self)
        if header.hasSuffix(" missing") { return Data() }
        let fields = header.split(separator: " ")
        guard fields.count == 3, fields[1] == "blob", let size = Int(fields[2]) else {
            throw RepositoryError(message: "Git returned an invalid file preview.")
        }
        guard size <= maximumFileSize else {
            throw RepositoryError(message: "Preview limited to files under 2 MB. Reveal this file in Finder to inspect it.")
        }
        let start = output.data.index(after: end)
        guard output.data.count - start >= size else { throw RepositoryError(message: "Git returned an incomplete file preview.") }
        return Data(output.data[start..<(start + size)])
    }

    private static func workingFile(_ path: String, repository: Repository) throws -> Data {
        let url = URL(fileURLWithPath: repository.directory).appendingPathComponent(path)
        let manager = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do { attributes = try manager.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return Data() }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
            return Data(try manager.destinationOfSymbolicLink(atPath: url.path).utf8)
        }
        if attributes[.type] as? FileAttributeType == .typeDirectory { return Data() }
        if ((attributes[.size] as? NSNumber)?.intValue ?? 0) > maximumFileSize {
            throw RepositoryError(message: "Preview limited to files under 2 MB. Reveal this file in Finder to inspect it.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumFileSize + 1) ?? Data()
        guard data.count <= maximumFileSize else {
            throw RepositoryError(message: "Preview limited to files under 2 MB. Reveal this file in Finder to inspect it.")
        }
        return data
    }
}
