import Foundation
import DebriefControl

struct DiscardedFile: Sendable {
    let repository: URL
    let original: URL
    let trashed: URL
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

    /// Resolves containing symlinks, preserving a final symlink so only the link is discarded.
    static func fileURL(path: String, repositoryDirectory: String) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard repositoryDirectory.hasPrefix("/"), !path.isEmpty, !path.hasPrefix("/"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git" }) else {
            throw ControlError("Choose a file inside the repository.")
        }
        let root = URL(fileURLWithPath: repositoryDirectory).resolvingSymlinksInPath().standardizedFileURL
        let candidate = root.appendingPathComponent(path)
        let parent = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard (parent.path == root.path || parent.path.hasPrefix(root.path + "/")),
              !parent.pathComponents.contains(where: { $0.lowercased() == ".git" }) else {
            throw ControlError("Choose a file inside the repository, outside Git metadata.")
        }
        let file = parent.appendingPathComponent(candidate.lastPathComponent)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let type = attributes[.type] as? FileAttributeType, [.typeRegular, .typeSymbolicLink].contains(type) else {
            throw ControlError("Discard is available for files, not directories or repositories.")
        }
        return file
    }

    func discard(path: String, repositoryDirectory: String) async throws -> DiscardedFile {
        try await Task.detached(priority: .userInitiated) {
            let file = try Self.fileURL(path: path, repositoryDirectory: repositoryDirectory)
            let root = URL(fileURLWithPath: repositoryDirectory).resolvingSymlinksInPath().standardizedFileURL
            return DiscardedFile(repository: root, original: file, trashed: try moveToTrash(file))
        }.value
    }

    /// Moves the exact Trash item back without overwriting a replacement or following new symlinks.
    func restore(_ file: DiscardedFile) async throws {
        try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            guard (try? file.repository.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  file.repository.resolvingSymlinksInPath().standardizedFileURL == file.repository,
                  file.original.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == file.original.deletingLastPathComponent().standardizedFileURL else {
                throw ControlError("The original repository location changed. Restore the file from Trash in Finder.")
            }
            guard (try? manager.attributesOfItem(atPath: file.original.path)) == nil else {
                throw ControlError("A file already exists at \(file.original.path). Move or rename it before undoing the discard.")
            }
            _ = try manager.attributesOfItem(atPath: file.trashed.path)
            try manager.createDirectory(at: file.original.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.moveItem(at: file.trashed, to: file.original)
        }.value
    }
}

extension WorkspaceStore {
    var fileActionsDisabled: Bool { fileActionInProgress || syncingRepositoryID != nil }
    var canUndoDiscard: Bool { !discardedFiles.isEmpty && !fileActionsDisabled }

    var undoDiscardTitle: String {
        discardedFiles.last.map { "Undo Discard “\($0.original.lastPathComponent)”" } ?? "Undo Discard"
    }

    func discardFile(path: String, repositoryDirectory: String) async {
        guard !fileActionsDisabled else { return }
        fileActionInProgress = true
        fileActionError = nil
        defer { fileActionInProgress = false }
        do {
            let file = try await fileDiscardService.discard(path: path, repositoryDirectory: repositoryDirectory)
            discardedFiles.append(file)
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
        } catch { fileActionError = error.localizedDescription }
    }
}
