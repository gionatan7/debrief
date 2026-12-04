// Git inspection; explicit remote operations live in RepositorySync.swift.
import Foundation
import DebriefControl

struct GitUnavailableError: LocalizedError, Sendable {
    static let instructions = "Run xcode-select --install in Terminal to install Apple’s Command Line Tools, then try again. If they’re already installed, check that macOS has selected them."
    var errorDescription: String? { "Git is unavailable. " + Self.instructions }
}

enum GitService {
    private static let executable = "/usr/bin/git"
    static let maximumFileSize = 2 * 1024 * 1024

    /// Check developer tool selection before launching Apple's Git shim, which can show an installer.
    static func requireAvailable(git: String = executable, developerSelector: String = "/usr/bin/xcode-select") async throws {
        do {
            guard FileManager.default.isExecutableFile(atPath: git) else { throw GitUnavailableError() }
            let selection = try await CommandRunner.run(developerSelector, ["--print-path"])
            let directory = selection.text.trimmingCharacters(in: .newlines)
            var isDirectory: ObjCBool = false
            guard selection.status == 0, directory.hasPrefix("/"),
                  FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue,
                  try await CommandRunner.run(git, ["--version"]).status == 0 else { throw GitUnavailableError() }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GitUnavailableError()
        }
    }

    static func lastCommitDate(in repository: Repository) async throws -> Date? {
        let output = try await command(repository.directory, ["log", "-1", "--format=%ct", "--"])
        guard output.status == 0, let seconds = Double(output.text.trimmingCharacters(in: .whitespacesAndNewlines)), seconds.isFinite else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// Computes one scope in a single Git invocation, with bounded reads for untracked text.
    static func lineStatistics(in repository: Repository, comparison: Comparison, baseline: String?, files: [ChangedFile], includeUncommitted: Bool? = nil) async throws -> [String: LineChangeStats] {
        var arguments = ["diff", "--numstat", "-z", "--no-ext-diff", "--no-textconv", "-M"]
        switch comparison {
        case .staged: arguments += ["--cached"]
        case .unstaged: break
        case .combined: if let head = repository.head { arguments += [head] } else { arguments += ["--cached"] }
        case .baseline, .branch:
            guard let baseline else { return [:] }; arguments += [baseline]
            if let target = comparisonTarget(comparison, in: repository, includeUncommitted: includeUncommitted) { arguments += [target] }
        }
        var result = GitParsing.lineStatistics(try await checked(repository.directory, arguments + ["--"]))
        if comparison != .staged, comparisonTarget(comparison, in: repository, includeUncommitted: includeUncommitted) == nil {
            for file in files where file.hasUntrackedContent {
                try Task.checkCancellation()
                guard !ImageContent.supports(file.path), let data = try? workingFile(file.path, repository: repository),
                      !data.contains(0), String(data: data, encoding: .utf8) != nil else { continue }
                let lines = data.reduce(0) { $0 + ($1 == 10 ? 1 : 0) } + (!data.isEmpty && data.last != 10 ? 1 : 0)
                let removed = comparison == .unstaged ? 0 : result[file.path]?.deletions ?? 0
                result[file.path] = LineChangeStats(additions: lines, deletions: removed)
            }
        }
        return result
    }

    /// Runs Git with literal paths and optional index writes disabled.
    static func command(_ directory: String, _ arguments: [String], input: Data? = nil, maximumOutputSize: Int? = nil) async throws -> CommandOutput {
        try await CommandRunner.run(executable, ["--no-optional-locks", "--literal-pathspecs", "-C", directory] + arguments,
                                    input: input, maximumOutputSize: maximumOutputSize)
    }

    static func checked(_ directory: String, _ arguments: [String], input: Data? = nil) async throws -> Data {
        let output = try await command(directory, arguments, input: input)
        guard output.status == 0 else {
            DiagnosticLog.shared.error("git.failed", fields: ["command": arguments.first ?? "unknown", "status": String(output.status)])
            let details = String(decoding: output.error.isEmpty ? output.data : output.error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RepositoryError(message: details.isEmpty ? "Git \(arguments.first ?? "command") failed." : String(details.prefix(4096)))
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
        let metadata = try await checked(repository.directory, ["rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir"])
        let paths = String(decoding: metadata, as: UTF8.self).trimmingCharacters(in: .newlines).split(separator: "\n", maxSplits: 1).map(String.init)
        guard paths.count == 2 else { throw RepositoryError(message: "Git repository metadata is unavailable.") }
        result.gitDirectory = paths[0]
        let common = URL(fileURLWithPath: paths[1])
        // Linked checkouts share their repository's name, independently of the worktree folder.
        if common.lastPathComponent == ".git" { result.name = common.deletingLastPathComponent().lastPathComponent }
        else if common.pathExtension == "git" { result.name = common.deletingPathExtension().lastPathComponent }
        else if paths[0] != paths[1] {
            result.name = try await catalogEntry(at: repository.directory).name
        } else { result.name = URL(fileURLWithPath: repository.directory).lastPathComponent }
        return result
    }

    /// Resolves a user reference to a commit before it is used in other commands.
    static func resolve(_ reference: String, in repository: Repository) async throws -> String {
        let data = try await checked(repository.directory, ["rev-parse", "--verify", "--end-of-options", reference + "^{commit}"])
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    static func files(in repository: Repository, comparison: Comparison, baseline: String?, includeUncommitted: Bool? = nil) async throws -> [ChangedFile] {
        switch comparison {
        case .combined: return repository.changes
        case .unstaged: return repository.changes.filter { $0.worktreeStatus != "." }
        case .staged: return repository.changes.filter { $0.indexStatus != "." && !$0.isUntracked }
        case .baseline, .branch:
            guard let baseline else { return [] }
            let target = comparisonTarget(comparison, in: repository, includeUncommitted: includeUncommitted)
            let data = try await checked(repository.directory, ["diff", "--no-ext-diff", "--name-status", "-z", "-M", baseline] + (target.map { [$0] } ?? []) + ["--"])
            var result = GitParsing.changedPaths(data)
            let known = Set(result.map(\.path))
            if target == nil { result += repository.changes.filter { $0.hasUntrackedContent && !known.contains($0.path) } }
            return result.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }
    }

    /// Loads Git blobs and working files using Git's symlink and rename semantics.
    static func document(_ file: ChangedFile, in repository: Repository, comparison: Comparison, baseline: String?, recordDigests: Bool = false, includeUncommitted: Bool? = nil, targetCommit: String? = nil) async throws -> DiffDocument {
        var document = DiffDocument(path: file.path)
        let imageFile = ImageContent.supports(file.path)
        let maximumSize = imageFile ? ImageContent.maximumBytes : maximumFileSize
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
        case .baseline, .branch:
            originalRevision = baseline
            document.originalLabel = String((baseline ?? "").prefix(8))
        case .combined, .staged:
            originalRevision = repository.head
            document.originalLabel = "HEAD"
        }
        do {
            let originalContent: Data?
            if (file.isUntracked && !comparison.usesBase) || (originalRevision == nil && comparison != .unstaged) {
                originalContent = nil
            } else {
                originalContent = try await blob(originalPath, revision: originalRevision, repository: repository, conflicted: file.isConflicted, maximumSize: maximumSize)
            }
            let modifiedContent: Data?
            let modifiedImageRevision: MarkdownImageSource.Revision
            if let target = targetCommit ?? comparisonTarget(comparison, in: repository, includeUncommitted: includeUncommitted) {
                let shortID = String(target.prefix(8))
                document.modifiedLabel = targetCommit == nil ? "HEAD (\(shortID))" : shortID
                modifiedImageRevision = .commit(target)
                modifiedContent = try await blob(file.path, revision: target, repository: repository, conflicted: false, maximumSize: maximumSize)
            } else if comparison == .staged {
                document.modifiedLabel = "Index"
                modifiedImageRevision = .index
                modifiedContent = try await blob(file.path, revision: nil, repository: repository, conflicted: file.isConflicted, maximumSize: maximumSize)
            } else {
                modifiedImageRevision = .workingTree
                modifiedContent = try workingFile(file.path, repository: repository, maximumSize: maximumSize)
            }
            document.changeKind = DiffChangeKind(originalExists: originalContent != nil, modifiedExists: modifiedContent != nil)
            let original = originalContent ?? Data(), modified = modifiedContent ?? Data()
            if recordDigests {
                document.originalDigest = ControlPaths.digest(original)
                document.modifiedDigest = ControlPaths.digest(modified)
            }
            if imageFile {
                let before = ImageContent(data: original), after = ImageContent(data: modified)
                if before != nil || after != nil {
                    document.images = ImageComparison(original: before, modified: after)
                    document.notice = "Image file. Text patch replay is unavailable."
                    return document
                }
            }
            guard !original.contains(0), !modified.contains(0),
                  let before = String(data: original, encoding: .utf8), let after = String(data: modified, encoding: .utf8) else {
                document.notice = "Binary or non-UTF-8 file. Reveal it in Finder to inspect it."
                return document
            }
            document.original = before
            document.modified = after
            if MarkdownImageSource.supportsDocument(file.path) {
                if originalContent != nil {
                    document.markdownBefore = MarkdownImageSource(directory: repository.directory, documentPath: originalPath,
                                                                  revision: originalRevision.map(MarkdownImageSource.Revision.commit) ?? .index)
                }
                if modifiedContent != nil {
                    document.markdownAfter = MarkdownImageSource(directory: repository.directory, documentPath: file.path,
                                                                 revision: modifiedImageRevision)
                }
            }
        } catch let error as RepositoryError where error.message.hasPrefix("Preview limited") {
            document.notice = error.message
        }
        return document
    }

    static func blob(_ path: String, revision: String?, repository: Repository, conflicted: Bool, maximumSize: Int) async throws -> Data? {
        let object = revision.map { $0 + ":" + path } ?? ((conflicted ? ":2:" : ":") + path)
        // NUL framing preserves newline-containing paths; one process returns metadata and bytes.
        let output = try await CommandRunner.run(executable, ["--no-optional-locks", "--literal-pathspecs", "-C", repository.directory,
                                                                 "cat-file", "--batch", "-Z"],
                                                 input: Data((object + "\0").utf8), maximumOutputSize: maximumSize + 256)
        if output.truncated {
            throw RepositoryError(message: "Preview limited to files under \(maximumSize / 1024 / 1024) MB. Reveal this file in Finder to inspect it.")
        }
        guard output.status == 0, let end = output.data.firstIndex(of: 0) else {
            throw RepositoryError(message: String(decoding: output.error, as: UTF8.self))
        }
        let header = String(decoding: output.data[..<end], as: UTF8.self)
        if header.hasSuffix(" missing") { return nil }
        let fields = header.split(separator: " ")
        guard fields.count == 3, fields[1] == "blob", let size = Int(fields[2]) else {
            throw RepositoryError(message: "Git returned an invalid file preview.")
        }
        guard size <= maximumSize else {
            throw RepositoryError(message: "Preview limited to files under \(maximumSize / 1024 / 1024) MB. Reveal this file in Finder to inspect it.")
        }
        let start = output.data.index(after: end)
        guard output.data.count - start >= size else { throw RepositoryError(message: "Git returned an incomplete file preview.") }
        return Data(output.data[start..<(start + size)])
    }

    static func workingFile(_ path: String, repository: Repository, maximumSize: Int = maximumFileSize) throws -> Data? {
        let url = URL(fileURLWithPath: repository.directory).appendingPathComponent(path)
        let manager = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do { attributes = try manager.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return nil }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
            return Data(try manager.destinationOfSymbolicLink(atPath: url.path).utf8)
        }
        if attributes[.type] as? FileAttributeType == .typeDirectory { return nil }
        if ((attributes[.size] as? NSNumber)?.intValue ?? 0) > maximumSize {
            throw RepositoryError(message: "Preview limited to files under \(maximumSize / 1024 / 1024) MB. Reveal this file in Finder to inspect it.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumSize + 1) ?? Data()
        guard data.count <= maximumSize else {
            throw RepositoryError(message: "Preview limited to files under \(maximumSize / 1024 / 1024) MB. Reveal this file in Finder to inspect it.")
        }
        return data
    }
}
