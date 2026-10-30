// Discovers canonical repositories in locally registered workspaces.
import Foundation

enum ProjectDiscovery {
    private struct Workspace: Decodable {
        struct Folder: Decodable { let path: String?; let name: String? }
        let folders: [Folder]
    }

    /// Reads JSONC workspace folders and shallow child repositories, following explicit symlinks.
    static func repositories(in project: WorkspaceProject) async throws -> [Repository] {
        let directory = URL(fileURLWithPath: project.directory).resolvingSymlinksInPath()
        var candidates: [(URL, String)] = [(directory, directory.lastPathComponent)]
        let manager = FileManager.default
        let children = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        for workspaceURL in children where workspaceURL.pathExtension == "code-workspace" {
            guard let data = try? Data(contentsOf: workspaceURL), let workspace = try? decoder.decode(Workspace.self, from: data) else { continue }
            for folder in workspace.folders {
                guard let path = folder.path else { continue }
                let url = URL(fileURLWithPath: path, relativeTo: directory).standardizedFileURL.resolvingSymlinksInPath()
                candidates.append((url, folder.name ?? (path == "." ? directory.lastPathComponent : (path as NSString).lastPathComponent)))
            }
        }
        let excluded: Set<String> = ["node_modules", "vendor", "build", "Build", "dist", "runtime", "target"]
        for child in children where !excluded.contains(child.lastPathComponent) {
            let target = child.resolvingSymlinksInPath()
            guard (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if manager.fileExists(atPath: target.appendingPathComponent(".git").path) {
                candidates.append((target, child.lastPathComponent))
            } else if target.pathExtension != "app", let grandchildren = try? manager.contentsOfDirectory(at: target, includingPropertiesForKeys: [], options: [.skipsHiddenFiles]) {
                for url in grandchildren where manager.fileExists(atPath: url.appendingPathComponent(".git").path) {
                    candidates.append((url.resolvingSymlinksInPath(), url.lastPathComponent))
                }
            }
        }
        var seen = Set<String>()
        var repositories: [Repository] = []
        for (url, name) in candidates {
            try Task.checkCancellation()
            guard manager.fileExists(atPath: url.path), let root = try await GitService.root(at: url.path),
                  root == url.path, seen.insert(root).inserted else { continue }
            repositories.append(Repository(name: name, directory: root))
        }
        return repositories
    }
}
