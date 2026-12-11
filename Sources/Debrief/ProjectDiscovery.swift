// Discovers canonical repositories in locally registered workspaces.
import Foundation
import Darwin

enum ProjectDiscovery {
    private struct Workspace: Decodable {
        struct Folder: Decodable { let path: String?; let name: String? }
        let folders: [Folder]
    }

    private static let excluded: Set<String> = [
        "node_modules", "vendor", "build", "Build", "dist", "runtime", "target",
        ".gradle", ".idea", ".next", ".cache", "DerivedData", "Pods"
    ]

    /// Reads JSONC workspace folders and shallow child repositories, following explicit symlinks.
    static func repositories(in project: WorkspaceProject) async throws -> [Repository] {
        let directory = URL(fileURLWithPath: project.directory).resolvingSymlinksInPath()
        var candidates: [(URL, String)] = [(directory, directory.lastPathComponent)]
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let children = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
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
        for child in children where !excluded.contains(child.lastPathComponent) {
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let target: URL
            if values?.isSymbolicLink == true {
                target = child.resolvingSymlinksInPath()
                guard (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            } else {
                guard values?.isDirectory == true else { continue }
                target = child
            }
            if access(target.path + "/.git", F_OK) == 0 {
                candidates.append((target, child.lastPathComponent))
            } else if target.pathExtension != "app",
                      let grandchildren = try? manager.contentsOfDirectory(at: target, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
                for url in grandchildren {
                    let gValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    let gTarget: URL
                    if gValues?.isSymbolicLink == true {
                        gTarget = url.resolvingSymlinksInPath()
                        guard (try? gTarget.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                    } else {
                        guard gValues?.isDirectory == true else { continue }
                        gTarget = url
                    }
                    if access(gTarget.path + "/.git", F_OK) == 0 {
                        candidates.append((gTarget, url.lastPathComponent))
                    }
                }
            }
        }
        // Validate candidates: check .git directly in Swift first (0 subprocesses), falling back to Git only when needed.
        var seen = Set<String>()
        var repositories: [Repository] = []
        for (url, name) in candidates {
            try Task.checkCancellation()
            let path = url.path
            guard access(path, F_OK) == 0 else { continue }
            if GitService.isCheckoutRoot(path) {
                if seen.insert(path).inserted { repositories.append(Repository(name: name, directory: path)) }
            } else if access(path + "/.git", F_OK) == 0, let root = try await GitService.root(at: path),
                      root == path, seen.insert(root).inserted {
                repositories.append(Repository(name: name, directory: root))
            }
        }
        return repositories
    }
}
