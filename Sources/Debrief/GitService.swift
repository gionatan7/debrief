// Git inspection; explicit remote operations live in RepositorySync.swift.
import Foundation
import Darwin
import DebriefControl

struct GitUnavailableError: LocalizedError, Sendable {
    static let instructions = "Run xcode-select --install in Terminal to install Apple’s Command Line Tools, then try again. If they’re already installed, check that macOS has selected them."
    var errorDescription: String? { "Git is unavailable. " + Self.instructions }
}

struct ResolvedGitMetadata: Equatable, Sendable {
    let gitDirectory: String
    let commonDirectory: String
    let name: String
}

/// Keeps a small pool of read-only `git cat-file --batch -Z` processes keyed by Git common dir.
/// Only used for immutable commit revisions (`<oid>:<path>`); live index (`:path`) always reads fresh.
private actor GitBlobBatchPool {
    static let shared = GitBlobBatchPool()

    private final class Session: @unchecked Sendable {
        let commonDirectory: String
        private let queue: DispatchQueue
        private let process = Process()
        private let stdinHandle: FileHandle
        private let stdoutHandle: FileHandle
        private let stdinFD: Int32
        private let stdoutFD: Int32
        private var buffer = Data()
        private var cursor = 0
        var lastUsed = ContinuousClock.now
        var inFlight = 0
        private var closed = false

        init(commonDirectory: String) throws {
            self.commonDirectory = commonDirectory
            self.queue = DispatchQueue(label: "com.debrief.git.catfile", qos: .userInitiated)
            let stdin = Pipe()
            let stdout = Pipe()
            process.executableURL = URL(fileURLWithPath: GitService.resolvedExecutable)
            process.arguments = ["--no-optional-locks", "--literal-pathspecs", "--git-dir=" + commonDirectory, "cat-file", "--batch", "-Z"]
            var environment = ProcessInfo.processInfo.environment
            environment["LC_ALL"] = "C"
            environment["GIT_TERMINAL_PROMPT"] = "0"
            environment["GIT_OPTIONAL_LOCKS"] = "0"
            process.environment = environment
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            let inFD = stdin.fileHandleForWriting.fileDescriptor
            let outFD = stdout.fileHandleForReading.fileDescriptor
            guard fcntl(inFD, F_SETNOSIGPIPE, 1) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try process.run()
            stdinHandle = stdin.fileHandleForWriting
            stdoutHandle = stdout.fileHandleForReading
            stdinFD = inFD
            stdoutFD = outFD
        }

        deinit { closeOnQueue() }

        func closeAsync() {
            queue.async { self.closeOnQueue() }
        }

        private func closeOnQueue() {
            guard !closed else { return }
            closed = true
            try? stdinHandle.close()
            try? stdoutHandle.close()
            if process.isRunning { process.terminate() }
        }

        private func writeAll(_ bytes: Data) throws {
            guard !closed else { throw RepositoryError(message: "Git batch session closed.") }
            try bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let count = Darwin.write(stdinFD, base.advanced(by: written), raw.count - written)
                    if count > 0 {
                        written += count
                    } else if count < 0 && errno == EINTR {
                        continue
                    } else {
                        closeOnQueue()
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            }
        }

        private func readMore() throws -> Bool {
            guard !closed else { return false }
            if cursor > 0 && cursor >= buffer.count {
                buffer.removeAll(keepingCapacity: true)
                cursor = 0
            } else if cursor > 64 * 1024 {
                buffer.removeSubrange(0..<cursor)
                cursor = 0
            }
            var scratch = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = Darwin.read(stdoutFD, &scratch, scratch.count)
                if count > 0 {
                    buffer.append(contentsOf: scratch[0..<count])
                    return true
                } else if count == 0 {
                    return false
                } else if errno == EINTR {
                    continue
                } else {
                    closeOnQueue()
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }

        private func readUntilNul() throws -> Data {
            while true {
                if let index = buffer[cursor...].firstIndex(of: 0) {
                    let result = Data(buffer[cursor..<index])
                    cursor = index + 1
                    return result
                }
                guard try readMore() else {
                    closeOnQueue()
                    throw RepositoryError(message: "Git closed the batch preview stream unexpectedly.")
                }
            }
        }

        private func readExact(_ count: Int) throws -> Data {
            while buffer.count - cursor < count {
                guard try readMore() else {
                    closeOnQueue()
                    throw RepositoryError(message: "Git returned an incomplete file preview.")
                }
            }
            let result = Data(buffer[cursor..<(cursor + count)])
            cursor += count
            return result
        }

        func readBlobAsync(object: String, maximumSize: Int) async throws -> Data? {
            return try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do { continuation.resume(returning: try self.readBlob(object: object, maximumSize: maximumSize)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        }

        private func readBlob(object: String, maximumSize: Int) throws -> Data? {
            guard !closed, process.isRunning else {
                closeOnQueue()
                throw RepositoryError(message: "Git batch session exited.")
            }
            try writeAll(Data((object + "\0").utf8))
            let headerData = try readUntilNul()
            let header = String(decoding: headerData, as: UTF8.self)
            if header.hasSuffix(" missing") { return nil }
            let fields = header.split(separator: " ")
            guard fields.count == 3, fields[1] == "blob", let size = Int(fields[2]) else {
                closeOnQueue()
                throw RepositoryError(message: "Git returned an invalid file preview.")
            }
            guard size <= maximumSize else {
                // Terminate rather than draining an oversized blob over the pipe.
                closeOnQueue()
                throw RepositoryError(message: "Preview limited to files under \(maximumSize / 1024 / 1024) MB. Reveal this file in Finder to inspect it.")
            }
            let body = try readExact(size)
            let terminator = try readExact(1)
            guard terminator.first == 0 else {
                closeOnQueue()
                throw RepositoryError(message: "Git returned a malformed file preview.")
            }
            return body
        }
    }

    private var sessions: [String: Session] = [:]
    private let maximumSessions = 4
    private let idleTimeout: Duration = .seconds(60)

    func blob(object: String, commonDirectory: String, maximumSize: Int) async throws -> Data? {
        evictIdle()
        for attempt in 0..<2 {
            let session: Session
            if let existing = sessions[commonDirectory] {
                session = existing
            } else {
                evictIfFull()
                session = try Session(commonDirectory: commonDirectory)
                sessions[commonDirectory] = session
            }
            session.lastUsed = .now
            session.inFlight += 1
            defer {
                session.inFlight -= 1
                session.lastUsed = .now
                if sessions[commonDirectory] !== session && session.inFlight == 0 {
                    session.closeAsync()
                }
            }
            do {
                return try await session.readBlobAsync(object: object, maximumSize: maximumSize)
            } catch let error as RepositoryError where error.message.hasPrefix("Preview limited") {
                if sessions[commonDirectory] === session { sessions.removeValue(forKey: commonDirectory) }
                throw error
            } catch {
                if sessions[commonDirectory] === session { sessions.removeValue(forKey: commonDirectory) }
                session.closeAsync()
                if attempt == 1 { throw error }
            }
        }
        return nil
    }

    private func evictIdle() {
        let now = ContinuousClock.now
        for (key, session) in sessions where session.inFlight == 0 && session.lastUsed.duration(to: now) > idleTimeout {
            sessions.removeValue(forKey: key)
            session.closeAsync()
        }
    }

    private func evictIfFull() {
        guard sessions.count >= maximumSessions else { return }
        if let oldest = sessions.filter({ $0.value.inFlight == 0 }).min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            sessions.removeValue(forKey: oldest.key)
            oldest.value.closeAsync()
        }
    }
}

enum GitService {
    private static let shimExecutable = "/usr/bin/git"
    static let maximumFileSize = 2 * 1024 * 1024

    /// Resolves Apple's real Git binary once to avoid the ~6.5 ms `/usr/bin/git` xcrun shim per spawn.
    static let resolvedExecutable: String = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["--print-path"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                let directory = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if directory.hasPrefix("/") {
                    let direct = directory + "/usr/bin/git"
                    if FileManager.default.isExecutableFile(atPath: direct) { return direct }
                }
            }
        } catch { }
        return shimExecutable
    }()

    private final class MetadataCache: @unchecked Sendable {
        struct Entry {
            let dotGitDevice: Int32
            let dotGitInode: UInt64
            let dotGitModifiedSec: Int
            let dotGitModifiedNsec: Int
            let commonMarker: FileMetadataStamp?
            let metadata: ResolvedGitMetadata
        }
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func get(directory: String, info: stat) -> ResolvedGitMetadata? {
            lock.lock()
            defer { lock.unlock() }
            guard let cached = entries[directory],
                  cached.dotGitDevice == info.st_dev,
                  cached.dotGitInode == info.st_ino,
                  cached.dotGitModifiedSec == info.st_mtimespec.tv_sec,
                  cached.dotGitModifiedNsec == info.st_mtimespec.tv_nsec,
                  cached.commonMarker == FileMetadataStamp(cached.metadata.gitDirectory + "/commondir") else { return nil }
            return cached.metadata
        }

        func set(_ metadata: ResolvedGitMetadata, for directory: String, info: stat) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count > 256 { entries.removeAll(keepingCapacity: true) }
            entries[directory] = Entry(
                dotGitDevice: info.st_dev,
                dotGitInode: info.st_ino,
                dotGitModifiedSec: info.st_mtimespec.tv_sec,
                dotGitModifiedNsec: info.st_mtimespec.tv_nsec,
                commonMarker: FileMetadataStamp(metadata.gitDirectory + "/commondir"),
                metadata: metadata
            )
        }
    }
    private static let metadataCache = MetadataCache()

    /// Reads `<directory>/.git` and optional `commondir` directly in Swift (0 subprocesses).
    static func fastGitPaths(for directory: String) -> (gitDirectory: String, commonDirectory: String)? {
        let dotGit = directory + "/.git"
        var info = stat()
        guard lstat(dotGit, &info) == 0 else { return nil }
        let kind = Int(info.st_mode) & Int(S_IFMT)
        if kind == Int(S_IFDIR) {
            let resolved = URL(fileURLWithPath: dotGit).resolvingSymlinksInPath().path
            guard access(resolved + "/HEAD", F_OK) == 0 else { return nil }
            return (resolved, resolved)
        }
        guard kind == Int(S_IFREG),
              let data = try? Data(contentsOf: URL(fileURLWithPath: dotGit)),
              let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first,
              line.hasPrefix("gitdir:") else { return nil }
        let raw = line.dropFirst(7).trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return nil }
        let gitURL = raw.hasPrefix("/")
            ? URL(fileURLWithPath: raw).standardizedFileURL.resolvingSymlinksInPath()
            : URL(fileURLWithPath: raw, relativeTo: URL(fileURLWithPath: directory, isDirectory: true)).standardizedFileURL.resolvingSymlinksInPath()
        guard access(gitURL.path + "/HEAD", F_OK) == 0 else { return nil }
        let gitDirectory = gitURL.path
        let commondirFile = gitURL.appendingPathComponent("commondir")
        if let commonData = try? Data(contentsOf: commondirFile),
           let commonLine = String(decoding: commonData, as: UTF8.self).split(whereSeparator: \.isNewline).first {
            let rawCommon = commonLine.trimmingCharacters(in: .whitespaces)
            if !rawCommon.isEmpty {
                let commonURL = rawCommon.hasPrefix("/")
                    ? URL(fileURLWithPath: rawCommon).standardizedFileURL.resolvingSymlinksInPath()
                    : URL(fileURLWithPath: rawCommon, relativeTo: gitURL).standardizedFileURL.resolvingSymlinksInPath()
                return (gitDirectory, commonURL.path)
            }
        }
        return (gitDirectory, gitDirectory)
    }

    static func isCheckoutRoot(_ directory: String) -> Bool {
        fastGitPaths(for: directory) != nil
    }

    /// Reads `.git` directly in Swift without spawning `git rev-parse`, returning nil when Git must be consulted.
    static func fastMetadata(for directory: String) -> ResolvedGitMetadata? {
        let dotGit = directory + "/.git"
        var info = stat()
        guard lstat(dotGit, &info) == 0 else { return nil }
        if let cached = metadataCache.get(directory: directory, info: info) { return cached }

        guard let (gitDirectory, commonDirectory) = fastGitPaths(for: directory) else { return nil }

        let commonURL = URL(fileURLWithPath: commonDirectory)
        let name: String
        if commonURL.lastPathComponent == ".git" {
            name = commonURL.deletingLastPathComponent().lastPathComponent
        } else if commonURL.pathExtension == "git" {
            name = commonURL.deletingPathExtension().lastPathComponent
        } else if gitDirectory != commonDirectory {
            // Separate-git-dir linked worktree: let async path resolve core.worktree via catalogEntry once and cache it.
            return nil
        } else {
            name = URL(fileURLWithPath: directory).lastPathComponent
        }

        let resolved = ResolvedGitMetadata(gitDirectory: gitDirectory, commonDirectory: commonDirectory, name: name)
        metadataCache.set(resolved, for: directory, info: info)
        return resolved
    }

    private static func cacheMetadata(_ metadata: ResolvedGitMetadata, for directory: String, info: stat) {
        metadataCache.set(metadata, for: directory, info: info)
    }

    static func gitPaths(for directory: String) async throws -> (gitDirectory: String, commonDirectory: String) {
        let metadata = try await checked(directory, ["rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir"])
        let paths = String(decoding: metadata, as: UTF8.self).trimmingCharacters(in: .newlines).split(separator: "\n", maxSplits: 1).map(String.init)
        guard paths.count == 2 else { throw RepositoryError(message: "Git repository metadata is unavailable.") }
        return (URL(fileURLWithPath: paths[0]).resolvingSymlinksInPath().path,
                URL(fileURLWithPath: paths[1]).resolvingSymlinksInPath().path)
    }

    static func resolveMetadata(for directory: String) async throws -> ResolvedGitMetadata {
        if let fast = fastMetadata(for: directory) { return fast }
        let (gitDir, commonDir) = try await gitPaths(for: directory)
        let commonURL = URL(fileURLWithPath: commonDir)
        let name: String
        if commonURL.lastPathComponent == ".git" { name = commonURL.deletingLastPathComponent().lastPathComponent }
        else if commonURL.pathExtension == "git" { name = commonURL.deletingPathExtension().lastPathComponent }
        else if gitDir != commonURL.path { name = try await catalogEntry(at: directory).name }
        else { name = URL(fileURLWithPath: directory).lastPathComponent }
        let resolved = ResolvedGitMetadata(gitDirectory: gitDir, commonDirectory: commonURL.path, name: name)
        var info = stat()
        if lstat(directory + "/.git", &info) == 0 {
            cacheMetadata(resolved, for: directory, info: info)
        }
        return resolved
    }

    /// Check developer tool selection before launching Apple's Git shim, which can show an installer.
    static func requireAvailable(git: String = shimExecutable, developerSelector: String = "/usr/bin/xcode-select") async throws {
        do {
            guard FileManager.default.isExecutableFile(atPath: git) else { throw GitUnavailableError() }
            let selection = try await CommandRunner.run(developerSelector, ["--print-path"])
            let directory = selection.text.trimmingCharacters(in: .newlines)
            var isDirectory: ObjCBool = false
            guard selection.status == 0, directory.hasPrefix("/"),
                  FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw GitUnavailableError()
            }
            let direct = git == shimExecutable ? directory + "/usr/bin/git" : git
            let binary = FileManager.default.isExecutableFile(atPath: direct) ? direct : git
            guard try await CommandRunner.run(binary, ["--version"]).status == 0 else { throw GitUnavailableError() }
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

    /// Counts lines in UTF-8 text data without allocating a String when the content is ASCII.
    private static func countTextLines(_ data: Data) -> Int? {
        var isASCII = true
        var lineBreaks = 0
        let hasNul = data.withUnsafeBytes { raw -> Bool in
            for byte in raw {
                if byte == 0 { return true }
                if byte == 10 { lineBreaks += 1 }
                else if byte >= 0x80 { isASCII = false }
            }
            return false
        }
        if hasNul { return nil }
        if !isASCII && String(data: data, encoding: .utf8) == nil { return nil }
        return lineBreaks + (!data.isEmpty && data.last != 10 ? 1 : 0)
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
        let needsUntracked = comparison != .staged && comparisonTarget(comparison, in: repository, includeUncommitted: includeUncommitted) == nil
        let untrackedFiles = needsUntracked ? files.filter(\.hasUntrackedContent) : []
        async let diffData = checked(repository.directory, arguments + ["--"])
        // Read untracked text files concurrently while git diff --numstat runs.
        var untrackedCounts: [(String, Int)] = []
        if !untrackedFiles.isEmpty {
            untrackedCounts.reserveCapacity(untrackedFiles.count)
            for file in untrackedFiles {
                try Task.checkCancellation()
                guard !ImageContent.supports(file.path),
                      let data = try? workingFile(file.path, repository: repository),
                      let lines = countTextLines(data) else { continue }
                untrackedCounts.append((file.path, lines))
            }
        }
        var result = GitParsing.lineStatistics(try await diffData)
        for (path, lines) in untrackedCounts {
            let removed = comparison == .unstaged ? 0 : result[path]?.deletions ?? 0
            result[path] = LineChangeStats(additions: lines, deletions: removed)
        }
        return result
    }

    /// Runs Git with literal paths and optional index writes disabled.
    static func command(_ directory: String, _ arguments: [String], input: Data? = nil, maximumOutputSize: Int? = nil) async throws -> CommandOutput {
        try await CommandRunner.run(resolvedExecutable, ["--no-optional-locks", "--literal-pathspecs", "-C", directory] + arguments,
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
        if isCheckoutRoot(directory) {
            return URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        }
        let result = try await command(directory, ["rev-parse", "--show-toplevel"])
        guard result.status == 0 else { return nil }
        return URL(fileURLWithPath: result.text.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath().path
    }

    static func status(_ repository: Repository) async throws -> Repository {
        let resolved = try await resolveMetadata(for: repository.directory)
        let index = resolved.gitDirectory + "/index"
        let before = FileMetadataStamp(index)
        let data = try await checked(repository.directory, ["status", "--porcelain=v2", "--branch", "--untracked-files=all", "-z"])
        let after = FileMetadataStamp(index)
        var result = GitParsing.status(data, repository: repository)
        result.gitDirectory = resolved.gitDirectory
        result.gitCommonDirectory = resolved.commonDirectory
        result.indexStamp = before == after ? after : nil
        result.name = resolved.name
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
            let needsOriginal = !((file.isUntracked && !comparison.usesBase) || (originalRevision == nil && comparison != .unstaged))
            let target = targetCommit ?? comparisonTarget(comparison, in: repository, includeUncommitted: includeUncommitted)
            let modifiedImageRevision: MarkdownImageSource.Revision
            if let target {
                let shortID = String(target.prefix(8))
                document.modifiedLabel = targetCommit == nil ? "HEAD (\(shortID))" : shortID
                modifiedImageRevision = .commit(target)
            } else if comparison == .staged {
                document.modifiedLabel = "Index"
                modifiedImageRevision = .index
            } else {
                modifiedImageRevision = .workingTree
            }

            // Fetch both sides concurrently (or read working file while blob loads).
            let originalContent: Data?
            let modifiedContent: Data?
            if let target {
                if needsOriginal {
                    async let left = blob(originalPath, revision: originalRevision, repository: repository, conflicted: file.isConflicted, maximumSize: maximumSize, indexObjectID: originalRevision == nil ? file.indexObjectID : nil)
                    async let right = blob(file.path, revision: target, repository: repository, conflicted: false, maximumSize: maximumSize)
                    (originalContent, modifiedContent) = try await (left, right)
                } else {
                    originalContent = nil
                    modifiedContent = try await blob(file.path, revision: target, repository: repository, conflicted: false, maximumSize: maximumSize)
                }
            } else if comparison == .staged {
                if needsOriginal {
                    async let left = blob(originalPath, revision: originalRevision, repository: repository, conflicted: file.isConflicted, maximumSize: maximumSize)
                    async let right = blob(file.path, revision: nil, repository: repository, conflicted: file.isConflicted, maximumSize: maximumSize, indexObjectID: file.indexObjectID)
                    (originalContent, modifiedContent) = try await (left, right)
                } else {
                    originalContent = nil
                    modifiedContent = try await blob(file.path, revision: nil, repository: repository, conflicted: file.isConflicted, maximumSize: maximumSize, indexObjectID: file.indexObjectID)
                }
            } else {
                if needsOriginal {
                    async let left = blob(originalPath, revision: originalRevision, repository: repository, conflicted: file.isConflicted, maximumSize: maximumSize, indexObjectID: originalRevision == nil ? file.indexObjectID : nil)
                    let right = try workingFile(file.path, repository: repository, maximumSize: maximumSize)
                    originalContent = try await left
                    modifiedContent = right
                } else {
                    originalContent = nil
                    modifiedContent = try workingFile(file.path, repository: repository, maximumSize: maximumSize)
                }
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

    static func blob(_ path: String, revision: String?, repository: Repository, conflicted: Bool, maximumSize: Int, indexObjectID: String? = nil) async throws -> Data? {
        let commonDir: String?
        if !repository.gitCommonDirectory.isEmpty { commonDir = repository.gitCommonDirectory }
        else if !repository.gitDirectory.isEmpty { commonDir = repository.gitDirectory }
        else { commonDir = fastMetadata(for: repository.directory)?.commonDirectory }

        // Use the persistent cat-file worker for immutable commit revisions, or for live index blobs
        // whose indexObjectID was captured from an index file whose lstat stamp has not changed.
        let batchObject: String?
        if let revision, revision.count >= 40, revision.allSatisfy(\.isHexDigit) {
            batchObject = revision + ":" + path
        } else if revision == nil, !conflicted,
                  let indexObjectID, indexObjectID.count >= 40, indexObjectID.allSatisfy(\.isHexDigit),
                  !repository.gitDirectory.isEmpty,
                  let recorded = repository.indexStamp,
                  FileMetadataStamp(repository.gitDirectory + "/index") == recorded {
            batchObject = indexObjectID
        } else {
            batchObject = nil
        }

        if let batchObject, let commonDir, !commonDir.isEmpty {
            do {
                return try await GitBlobBatchPool.shared.blob(object: batchObject, commonDirectory: commonDir, maximumSize: maximumSize)
            } catch let error as RepositoryError where error.message.hasPrefix("Preview limited") {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to one-shot invocation below.
            }
        }
        let object = revision.map { $0 + ":" + path } ?? ((conflicted ? ":2:" : ":") + path)
        // NUL framing preserves newline-containing paths; one process returns metadata and bytes.
        let output = try await CommandRunner.run(resolvedExecutable, ["--no-optional-locks", "--literal-pathspecs", "-C", repository.directory,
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
        let fullPath = repository.directory + "/" + path
        var info = stat()
        guard lstat(fullPath, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let kind = Int(info.st_mode) & Int(S_IFMT)
        if kind == Int(S_IFLNK) {
            return Data(try FileManager.default.destinationOfSymbolicLink(atPath: fullPath).utf8)
        }
        if kind == Int(S_IFDIR) { return nil }
        if info.st_size > Int64(maximumSize) {
            throw RepositoryError(message: "Preview limited to files under \(maximumSize / 1024 / 1024) MB. Reveal this file in Finder to inspect it.")
        }
        let url = URL(fileURLWithPath: fullPath)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumSize + 1) ?? Data()
        guard data.count <= maximumSize else {
            throw RepositoryError(message: "Preview limited to files under \(maximumSize / 1024 / 1024) MB. Reveal this file in Finder to inspect it.")
        }
        return data
    }
}
