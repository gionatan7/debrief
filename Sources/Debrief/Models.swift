// Value types shared by repository discovery, Git, and the native UI.
import Foundation

struct WorkspaceProject: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let directory: String
}

struct Repository: Equatable, Identifiable, Sendable {
    var id: String { directory }
    let name: String
    let directory: String
    var gitDirectory: String = ""
    var branch = ""
    var head: String?
    var changes: [ChangedFile] = []
    var error: String?
}

struct ChangedFile: Equatable, Identifiable, Sendable {
    var id: String { path }
    let path: String
    var originalPath: String?
    var indexStatus: String = "."
    var worktreeStatus: String = "."
    var isSubmodule = false

    var name: String { (path as NSString).lastPathComponent }
    var parent: String { (path as NSString).deletingLastPathComponent }
    var isUntracked: Bool { indexStatus == "?" }
    var hasUntrackedContent: Bool { indexStatus == "?" || worktreeStatus == "?" }
    var isConflicted: Bool { indexStatus == "U" || worktreeStatus == "U" || ["AA", "DD"].contains(indexStatus + worktreeStatus) }
    var badge: String {
        if isConflicted { return "!" }
        if isUntracked { return "?" }
        return worktreeStatus == "." ? indexStatus : worktreeStatus
    }
}

enum Comparison: String, CaseIterable, Hashable, Identifiable, Sendable {
    case combined = "All changes"
    case unstaged = "Unstaged"
    case staged = "Staged"
    case baseline = "Since commit"

    var id: String { rawValue }
    var controlName: String {
        switch self { case .combined: "combined"; case .unstaged: "unstaged"; case .staged: "staged"; case .baseline: "baseline" }
    }
}

/// A path may have separate selectable changes in the index and working tree.
struct FileChange: Equatable, Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let path: String
        let comparison: Comparison
    }

    let file: ChangedFile
    let comparison: Comparison
    var id: ID { ID(path: file.path, comparison: comparison) }
    var status: String {
        if file.isConflicted { return "!" }
        let value = comparison == .staged ? file.indexStatus : comparison == .unstaged ? file.worktreeStatus : file.badge
        return value == "?" ? "U" : value
    }
}

struct ChangeSection: Equatable, Identifiable, Sendable {
    let comparison: Comparison
    let changes: [FileChange]
    var id: Comparison { comparison }
    var title: String { comparison == .staged ? "Staged Changes" : "Changes" }

    /// Partially staged files intentionally belong to both sections.
    static func sections(for files: [ChangedFile], comparison: Comparison) -> [ChangeSection] {
        let scopes: [Comparison] = comparison == .combined ? [.staged, .unstaged] : [comparison]
        return scopes.compactMap { scope in
            let changes = files.compactMap { file -> FileChange? in
                if scope == .staged && (file.indexStatus == "." || file.isUntracked) { return nil }
                if scope == .unstaged && file.worktreeStatus == "." { return nil }
                return FileChange(file: file, comparison: scope)
            }
            return changes.isEmpty ? nil : ChangeSection(comparison: scope, changes: changes)
        }
    }
}

/// Repository paths form independent trees for staged and unstaged changes.
struct ChangeTreeNode: Identifiable, Equatable, Sendable {
    enum ID: Hashable, Sendable {
        case file(FileChange.ID)
        case directory(FileChange.ID)
    }

    let path: String
    let comparison: Comparison
    let change: FileChange?
    var children: [ChangeTreeNode] = []
    var name: String { (path as NSString).lastPathComponent }
    var id: ID {
        if let change { return .file(change.id) }
        return .directory(FileChange.ID(path: path, comparison: comparison))
    }

    /// Keeps folders first and distinguishes a deleted file from its replacement directory.
    static func nodes(for changes: [FileChange], parent: String = "") -> [ChangeTreeNode] {
        let prefix = parent.isEmpty ? "" : parent + "/"
        let prefixLength = prefix.count
        let grouped = Dictionary(grouping: changes) { change in
            String(change.file.path.dropFirst(prefixLength).prefix(while: { $0 != "/" }))
        }
        return grouped.flatMap { name, changes -> [ChangeTreeNode] in
            let path = prefix + name
            var nodes = changes.filter { $0.file.path == path }.map {
                ChangeTreeNode(path: path, comparison: $0.comparison, change: $0)
            }
            let descendants = changes.filter { $0.file.path != path }
            if let first = descendants.first {
                nodes.append(ChangeTreeNode(path: path, comparison: first.comparison, change: nil,
                                            children: Self.nodes(for: descendants, parent: path)))
            }
            return nodes
        }.sorted {
            if ($0.change == nil) != ($1.change == nil) { return $0.change == nil }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.name < $1.name : order == .orderedAscending
        }
    }
}

struct DiffDocument: Equatable, Encodable, Sendable {
    let path: String
    var original = ""
    var modified = ""
    var originalLabel = "HEAD"
    var modifiedLabel = "Working tree"
    var notice: String?
    var originalDigest: String?
    var modifiedDigest: String?
}

struct RepositoryError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}
