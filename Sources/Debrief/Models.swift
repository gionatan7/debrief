// Value types shared by repository discovery, Git, and the native UI.
import Foundation
import Darwin

struct FileMetadataStamp: Equatable, Hashable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modifiedSec: Int
    let modifiedNsec: Int
    let changedSec: Int
    let changedNsec: Int

    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSec = info.st_mtimespec.tv_sec
        modifiedNsec = info.st_mtimespec.tv_nsec
        changedSec = info.st_ctimespec.tv_sec
        changedNsec = info.st_ctimespec.tv_nsec
    }
}

struct WorkspaceProject: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let directory: String
    var commonDirectory: String? = nil
    var label: String? = nil
}

enum DirectoryNames {
    /// Adds only enough parent components to distinguish repeated directory names.
    static func labels(for directories: [String]) -> [String: String] {
        let components = Dictionary(uniqueKeysWithValues: Set(directories).map {
            ($0, URL(fileURLWithPath: $0).standardized.pathComponents.filter { $0 != "/" })
        })
        var depths = components.mapValues { _ in 1 }
        while true {
            let labels = Dictionary(uniqueKeysWithValues: components.map { path, parts in
                (path, parts.isEmpty ? "/" : parts.suffix(depths[path] ?? 1).joined(separator: "/"))
            })
            let collisions = Dictionary(grouping: components.keys, by: { labels[$0]!.lowercased() }).values.filter { $0.count > 1 }
            var advanced = false
            for paths in collisions {
                for path in paths where depths[path, default: 1] < components[path]!.count {
                    depths[path, default: 1] += 1
                    advanced = true
                }
            }
            if !advanced { return labels }
        }
    }
}

struct Repository: Equatable, Identifiable, Sendable {
    var id: String { directory }
    var name: String
    let directory: String
    var gitDirectory: String = ""
    var gitCommonDirectory: String = ""
    var indexStamp: FileMetadataStamp? = nil
    var branch = ""
    var head: String?
    var upstream: String?
    var ahead = 0
    var behind = 0
    var isDetached = false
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
    var indexObjectID: String?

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
    case branch = "Branch changes"
    case baseline = "Since commit"

    var id: String { rawValue }
    var controlName: String {
        switch self { case .combined: "combined"; case .unstaged: "unstaged"; case .staged: "staged"; case .branch: "branch"; case .baseline: "baseline" }
    }
    var usesBase: Bool { self == .branch || self == .baseline }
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
    var title: String { comparison == .staged ? "Staged" : "Changes" }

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

    struct Row: Identifiable, Equatable, Sendable {
        let id: ChangeTreeNode.ID
        let path: String
        let comparison: Comparison
        let change: FileChange?
        let depth: Int
        var name: String { (path as NSString).lastPathComponent }
    }

    /// Collapsed descendants are removed from the list, even when one remains selected in the diff.
    static func visibleRows(in nodes: [ChangeTreeNode], expanded: Set<ID>) -> [Row] {
        var rows: [Row] = []
        var pending = nodes.reversed().map { ($0, 0) }
        while let (node, depth) = pending.popLast() {
            rows.append(Row(id: node.id, path: node.path, comparison: node.comparison, change: node.change, depth: depth))
            if expanded.contains(node.id) {
                for child in node.children.reversed() { pending.append((child, depth + 1)) }
            }
        }
        return rows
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

struct FileBrowserDisclosureState {
    var expandedFolders: Set<ChangeTreeNode.ID> = []
    var collapsedSections: Set<Comparison> = []
    private var stagedPaths: Set<String> = []
    private var stagedRepositoryID: String?

    /// Reveal newly staged paths without changing either section's explicit collapse state.
    mutating func observeStagedFiles(_ paths: Set<String>, repositoryID: String?, reveal: Bool) {
        let previous = stagedRepositoryID == repositoryID ? stagedPaths : []
        stagedPaths = paths
        stagedRepositoryID = repositoryID
        guard reveal else { return }
        for file in paths.subtracting(previous) {
            var parent = (file as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                expandedFolders.insert(.directory(FileChange.ID(path: parent, comparison: .staged)))
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
    }

    mutating func resetFolders() {
        expandedFolders.removeAll()
        stagedPaths.removeAll()
        stagedRepositoryID = nil
    }
}

enum DiffChangeKind: String, Encodable, Sendable {
    case modified, added, deleted

    init(originalExists: Bool, modifiedExists: Bool) {
        self = !originalExists && modifiedExists ? .added : originalExists && !modifiedExists ? .deleted : .modified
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
    var images: ImageComparison?
    var changeKind: DiffChangeKind = .modified
    var markdownBefore: MarkdownImageSource?
    var markdownAfter: MarkdownImageSource?
}

struct BuildLineEstimate: Equatable, Encodable, Sendable {
    var delta = 0
    var isPending = false
    var isUnavailable = false
    var isPartial = false

    var label: String {
        if isPending && !isPartial { return "~…" }
        if isUnavailable && !isPartial { return "~ N/A" }
        return "~\(abs(delta))"
    }
    var accessibilityLabel: String {
        if isPartial { return "Partial estimated build NLOC: \(abs(delta)) lines \(delta < 0 ? "removed" : "added") net. Excludes files that are pending or unavailable." }
        if isPending { return "Calculating build NLOC estimate" }
        if isUnavailable { return "Build NLOC estimate unavailable" }
        return "Estimated build NLOC: \(abs(delta)) lines \(delta < 0 ? "removed" : "added") net"
    }
}

struct LineChangeStats: Equatable, Encodable, Sendable {
    var additions = 0
    var deletions = 0
    var isBinary = false
    var isApproximate = false
    var isPending = false
    var isUnavailable = false
    var buildEstimate: BuildLineEstimate?
    var delta: Int { additions - deletions }
    var hasChanges: Bool { !isBinary && (additions > 0 || deletions > 0) }

    func withBuildEstimate(_ measurement: LineChangeStats?) -> LineChangeStats {
        var result = self
        result.isBinary = isBinary || measurement?.isBinary == true
        guard !result.isBinary else { return result }
        result.buildEstimate = BuildLineEstimate(delta: measurement?.delta ?? 0,
            isPending: measurement == nil || measurement?.isPending == true,
            isUnavailable: measurement?.isUnavailable == true)
        return result
    }

    static func total<S: Sequence>(_ values: S) -> LineChangeStats where S.Element == LineChangeStats {
        var hasKnownBuildDelta = false
        var total = values.reduce(into: LineChangeStats()) { result, value in
            result.additions += value.additions
            result.deletions += value.deletions
            result.isApproximate = result.isApproximate || value.isApproximate
            result.isPending = result.isPending || value.isPending
            result.isUnavailable = result.isUnavailable || value.isUnavailable
            if let estimate = value.buildEstimate {
                hasKnownBuildDelta = hasKnownBuildDelta || estimate.isPartial || (!estimate.isPending && !estimate.isUnavailable)
                var combined = result.buildEstimate ?? BuildLineEstimate()
                combined.delta += estimate.delta
                combined.isPending = combined.isPending || estimate.isPending
                combined.isUnavailable = combined.isUnavailable || estimate.isUnavailable
                result.buildEstimate = combined
            }
        }
        if var estimate = total.buildEstimate {
            estimate.isPartial = hasKnownBuildDelta && (estimate.isPending || estimate.isUnavailable)
            total.buildEstimate = estimate
        }
        return total
    }
}

enum TestFilePath {
    /// Recognizes conventional test directories and filenames without inspecting file contents.
    static func matches(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        guard let filename = components.last else { return false }
        if components.dropLast().contains(where: { component in
            let name = component.lowercased()
            return ["test", "tests", "__tests__", "spec", "specs", "__snapshots__", "__mocks__", "testdata", "e2e", "cypress"].contains(name)
                || component.hasSuffix("Tests")
                || ["-tests", "_tests", ".tests"].contains(where: name.hasSuffix)
        }) { return true }
        let parts = filename.lowercased().split(separator: ".")
        if parts.dropLast().contains(where: { $0 == "test" || $0 == "tests" || $0 == "spec" || $0 == "specs" }) { return true }
        let stem = (String(filename) as NSString).deletingPathExtension
        let lowerStem = stem.lowercased()
        return lowerStem.hasPrefix("test_") || lowerStem.hasPrefix("spec_")
            || ["_test", "_tests", "_spec", "_specs", "_unittest", "_browsertest", "-test", "-tests", "-spec", "-specs"].contains(where: lowerStem.hasSuffix)
            || ["Test", "Tests", "Spec", "Specs"].contains(where: stem.hasSuffix)
    }
}

struct RepositoryError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}
