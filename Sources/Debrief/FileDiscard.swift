import Foundation
import CryptoKit
import DebriefControl

struct DiscardedFile: Sendable {
    let repository: URL
    let original: URL
    let versions: [DiscardedVersion]
    let indexBefore: Data
    let indexAfter: Data
    let zeroHash: String
    var trashed: URL? { versions.first { $0.original == original }?.trashed }
}

struct DiscardedVersion: Sendable {
    let path: String
    let original: URL
    let trashed: URL?
    let restoredState: DiscardedFileState?
}

struct DiscardedFileState: Equatable, Sendable {
    let kind: String
    let digest: String
    let permissions: Int
}

private struct FileDiscardRecovery: LocalizedError {
    let file: DiscardedFile
    let reason: String
    var errorDescription: String? { "The operation could not finish. Use Undo Discard Changes to recover the remaining saved versions from Trash. " + reason }
}

struct FileDiscardService: Sendable {
    var moveToTrash: @Sendable (URL) throws -> URL = { file in
        var result: NSURL?
        try FileManager.default.trashItem(at: file, resultingItemURL: &result)
        guard let result else {
            throw ControlError("The file was moved to Trash, but its restore location is unavailable. Restore it from Trash in Finder.")
        }
        return result as URL
    }

    /// Keeps operations inside the checkout and preserves a final symlink without following its target.
    static func fileURL(path: String, repositoryDirectory: String, allowMissing: Bool = false) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard repositoryDirectory.hasPrefix("/"), !path.isEmpty, !path.hasPrefix("/"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git" }) else {
            throw ControlError("Choose a file inside the repository.")
        }
        let root = URL(fileURLWithPath: repositoryDirectory).resolvingSymlinksInPath().standardizedFileURL
        let candidate = root.appendingPathComponent(path)
        let parent = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard (parent.path == root.path || parent.path.hasPrefix(root.path + "/")),
              parent == candidate.deletingLastPathComponent().standardizedFileURL,
              !parent.pathComponents.contains(where: { $0.lowercased() == ".git" }) else {
            throw ControlError("Choose a file inside the repository, outside Git metadata.")
        }
        let file = parent.appendingPathComponent(candidate.lastPathComponent)
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: file.path) }
        catch let error as CocoaError where allowMissing && [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return file }
        guard let type = attributes[.type] as? FileAttributeType, [.typeRegular, .typeSymbolicLink].contains(type) else {
            throw ControlError("Discard changes is available for files, not directories or repositories.")
        }
        return file
    }

    func discard(path: String, originalPath: String? = nil, repositoryDirectory: String) async throws -> DiscardedFile {
        try await Task.detached(priority: .userInitiated) {
            let root = URL(fileURLWithPath: repositoryDirectory).resolvingSymlinksInPath().standardizedFileURL
            guard try await GitService.root(at: root.path) == root.path else { throw ControlError("Choose an existing Git worktree.") }
            let paths = Array(Set([path] + (originalPath.map { [$0] } ?? []))).sorted()
            let files = try paths.map { try Self.fileURL(path: $0, repositoryDirectory: root.path, allowMissing: true) }
            let index = try await GitService.checked(root.path, ["ls-files", "--stage", "-z", "--"] + paths)
            let head = try await GitService.command(root.path, ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])
            let revision = head.status == 0 ? head.text.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let committed: Data
            if let revision { committed = try await GitService.checked(root.path, ["ls-tree", "-z", revision, "--"] + paths) }
            else { committed = Data() }
            let original = try Self.fileURL(path: path, repositoryDirectory: root.path, allowMissing: true)
            // Directory replacements and submodules require their own repository workflow.
            for data in [index, committed] {
                for record in data.split(separator: 0) {
                    guard let tab = record.firstIndex(of: 9),
                          paths.contains(String(decoding: record[record.index(after: tab)...], as: UTF8.self)),
                          ["100644", "100755", "120000"].contains(String(decoding: record[..<tab], as: UTF8.self).split(separator: " ").first.map(String.init) ?? "") else {
                        throw ControlError("Discard changes supports individual files, not directories or submodules.")
                    }
                }
            }
            let format = try await GitService.checked(root.path, ["rev-parse", "--show-object-format"])
            let zeroHash = String(repeating: "0", count: String(decoding: format, as: UTF8.self).hasPrefix("sha256") ? 64 : 40)
            var backups: [(path: String, original: URL, trashed: URL?)] = []
            var indexChanged = false
            do {
                for (path, file) in zip(paths, files) {
                    backups.append((path, file, try Self.state(of: file) == nil ? nil : moveToTrash(file)))
                }
            } catch {
                let moved = backups.filter { $0.trashed != nil }
                if !moved.isEmpty {
                    let versions = moved.map { DiscardedVersion(path: $0.path, original: $0.original, trashed: $0.trashed, restoredState: nil) }
                    let savedIndex = Self.indexEntries(index, paths: Set(versions.map(\.path)))
                    throw FileDiscardRecovery(file: DiscardedFile(repository: root, original: original, versions: versions, indexBefore: savedIndex, indexAfter: savedIndex, zeroHash: zeroHash), reason: error.localizedDescription)
                }
                throw error
            }
            do {
                let tracked = committed.split(separator: 0).compactMap { record -> String? in
                    guard let tab = record.firstIndex(of: 9) else { return nil }
                    return String(decoding: record[record.index(after: tab)...], as: UTF8.self)
                }
                if let revision, !tracked.isEmpty {
                    _ = try await GitService.checked(root.path, ["restore", "--source=" + revision, "--worktree", "--no-recurse-submodules", "--ignore-skip-worktree-bits", "--"] + tracked)
                }
                guard try await GitService.checked(root.path, ["ls-files", "--stage", "-z", "--"] + paths) == index else {
                    throw ControlError("Staging changed while discarding. Its newer contents have been kept.")
                }
                if !index.isEmpty || !committed.isEmpty {
                    try await Self.setIndex(committed, paths: paths, root: root, zeroHash: zeroHash)
                    indexChanged = true
                }
                let versions = try backups.map { DiscardedVersion(path: $0.path, original: $0.original, trashed: $0.trashed, restoredState: try Self.state(of: $0.original)) }
                let current = try await GitService.checked(root.path, ["ls-files", "--stage", "-z", "--"] + paths)
                return DiscardedFile(repository: root, original: original, versions: versions, indexBefore: index, indexAfter: current, zeroHash: zeroHash)
            } catch {
                let versions = backups.map { DiscardedVersion(path: $0.path, original: $0.original, trashed: $0.trashed, restoredState: try? Self.state(of: $0.original)) }
                let current = (try? await GitService.checked(root.path, ["ls-files", "--stage", "-z", "--"] + paths)) ?? index
                throw FileDiscardRecovery(file: DiscardedFile(repository: root, original: original, versions: versions, indexBefore: indexChanged ? index : current, indexAfter: current, zeroHash: zeroHash), reason: error.localizedDescription)
            }
        }.value
    }

    /// Restores working contents and only the affected index entries, preserving later edits elsewhere.
    func restore(_ file: DiscardedFile) async throws {
        try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            guard (try? file.repository.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  file.repository.resolvingSymlinksInPath().standardizedFileURL == file.repository else {
                throw ControlError("The original repository location changed. Restore the file from Trash in Finder.")
            }
            let paths = file.versions.map(\.path)
            let index = try await GitService.checked(file.repository.path, ["ls-files", "--stage", "-z", "--"] + paths)
            guard index == file.indexAfter else { throw ControlError("Staging changed for this file. Undo would overwrite newer staged changes.") }
            for version in file.versions {
                let original = try Self.fileURL(path: version.path, repositoryDirectory: file.repository.path, allowMissing: true)
                guard original == version.original, try Self.state(of: original) == version.restoredState else {
                    throw ControlError("The file changed after discarding. Move or rename the newer version before undoing the discard.")
                }
                if let saved = version.trashed { _ = try manager.attributesOfItem(atPath: saved.path) }
            }
            // Git's index lock is acquired before changing working files, so a locked index leaves Undo retryable.
            var completed = Set<String>()
            do {
                if file.indexBefore != file.indexAfter { try await Self.setIndex(file.indexBefore, paths: paths, root: file.repository, zeroHash: file.zeroHash) }
                for version in file.versions {
                    if version.restoredState != nil { try manager.removeItem(at: version.original) }
                    if let saved = version.trashed {
                        try manager.createDirectory(at: version.original.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try manager.moveItem(at: saved, to: version.original)
                    }
                    completed.insert(version.path)
                }
            } catch {
                let pending = file.versions.filter { !completed.contains($0.path) }
                let paths = pending.map(\.path)
                let versions = pending.map { DiscardedVersion(path: $0.path, original: $0.original, trashed: $0.trashed, restoredState: try? Self.state(of: $0.original)) }
                let current = (try? await GitService.checked(file.repository.path, ["ls-files", "--stage", "-z", "--"] + paths)) ?? Self.indexEntries(file.indexAfter, paths: Set(paths))
                throw FileDiscardRecovery(file: DiscardedFile(repository: file.repository, original: file.original, versions: versions, indexBefore: Self.indexEntries(file.indexBefore, paths: Set(paths)), indexAfter: current, zeroHash: file.zeroHash), reason: error.localizedDescription)
            }
        }.value
    }

    private static func indexEntries(_ data: Data, paths: Set<String>) -> Data {
        var result = Data()
        for record in data.split(separator: 0) {
            if let tab = record.firstIndex(of: 9), paths.contains(String(decoding: record[record.index(after: tab)...], as: UTF8.self)) {
                result.append(contentsOf: record)
                result.append(0)
            }
        }
        return result
    }

    private static func setIndex(_ entries: Data, paths: [String], root: URL, zeroHash: String) async throws {
        var input = Data(paths.map { "0 " + zeroHash + "\t" + $0 + "\0" }.joined().utf8)
        input.append(entries)
        let output = try await CommandRunner.run("/usr/bin/git", ["--no-optional-locks", "--literal-pathspecs", "-C", root.path, "update-index", "-z", "--index-info"], input: input)
        guard output.status == 0 else { throw ControlError(String(decoding: output.error, as: UTF8.self)) }
    }

    private static func state(of file: URL) throws -> DiscardedFileState? {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: file.path) }
        catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return nil }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
            return DiscardedFileState(kind: "link", digest: ControlPaths.digest(Data(try FileManager.default.destinationOfSymbolicLink(atPath: file.path).utf8)), permissions: 0)
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw ControlError("Choose a file, not a directory.") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty { digest.update(data: chunk) }
        return DiscardedFileState(kind: "file", digest: digest.finalize().map { String(format: "%02x", $0) }.joined(), permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0)
    }
}

extension WorkspaceStore {
    var fileActionsDisabled: Bool { fileActionInProgress || syncingRepositoryID != nil }
    var canUndoDiscard: Bool { !discardedFiles.isEmpty && !fileActionsDisabled }

    var undoDiscardTitle: String {
        discardedFiles.last.map { "Undo Discard Changes “\($0.original.lastPathComponent)”" } ?? "Undo Discard Changes"
    }

    func discardFile(path: String, originalPath: String? = nil, repositoryDirectory: String) async {
        guard !fileActionsDisabled else { return }
        fileActionInProgress = true
        fileActionError = nil
        defer { fileActionInProgress = false }
        do {
            let file = try await fileDiscardService.discard(path: path, originalPath: originalPath, repositoryDirectory: repositoryDirectory)
            discardedFiles.append(file)
            await refresh()
        } catch let error as FileDiscardRecovery {
            discardedFiles.append(error.file)
            fileActionError = error.localizedDescription
            await refresh()
        } catch { fileActionError = error.localizedDescription }
    }

    func undoFileDiscard() async {
        guard !fileActionsDisabled, let file = discardedFiles.last else { return }
        fileActionInProgress = true
        fileActionError = nil
        defer { fileActionInProgress = false }
        do {
            try await fileDiscardService.restore(file)
            discardedFiles.removeLast()
            await refresh()
        } catch let error as FileDiscardRecovery {
            discardedFiles[discardedFiles.count - 1] = error.file
            fileActionError = error.localizedDescription
            await refresh()
        } catch { fileActionError = error.localizedDescription }
    }
}
