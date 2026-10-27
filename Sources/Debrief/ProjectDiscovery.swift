// Imports Taskport projects and discovers canonical repositories in workspaces.
import Foundation

enum ProjectDiscovery {
    private struct TaskportResponse: Decodable {
        let ok: Bool
        let projects: [WorkspaceProject]?
        let error: String?
    }

    private struct Workspace: Decodable {
        struct Folder: Decodable { let path: String?; let name: String? }
        let folders: [Folder]
    }

    /// Uses the installed CLI; never reads or rewrites Taskport's private storage.
    static func taskportProjects() async throws -> [WorkspaceProject] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = directories.map { $0 + "/taskport" } + [home + "/.local/bin/taskport"]
        guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw RepositoryError(message: "Taskport CLI not found. Open a folder, or install the CLI from Taskport Settings.")
        }
        let result = try await CommandRunner.run(executable, ["status"])
        let responseData = result.data.isEmpty ? result.error : result.data
        let response = try JSONDecoder().decode(TaskportResponse.self, from: responseData)
        guard response.ok else { throw RepositoryError(message: response.error ?? "Taskport is unavailable. Open Taskport and refresh.") }
        return response.projects ?? []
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
            let workspace = try decoder.decode(Workspace.self, from: Data(contentsOf: workspaceURL))
            for folder in workspace.folders {
                guard let path = folder.path else { continue }
                let url = URL(fileURLWithPath: path, relativeTo: directory).standardizedFileURL.resolvingSymlinksInPath()
                candidates.append((url, folder.name ?? (path == "." ? directory.lastPathComponent : (path as NSString).lastPathComponent)))
            }
        }
        let excluded: Set<String> = ["node_modules", "vendor", "build", "Build", "dist", "runtime", "target"]
        for child in children where !excluded.contains(child.lastPathComponent) {
            guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if manager.fileExists(atPath: child.appendingPathComponent(".git").path) {
                candidates.append((child.resolvingSymlinksInPath(), child.lastPathComponent))
            } else if child.pathExtension != "app", let grandchildren = try? manager.contentsOfDirectory(at: child, includingPropertiesForKeys: [], options: [.skipsHiddenFiles]) {
                for url in grandchildren where manager.fileExists(atPath: url.appendingPathComponent(".git").path) {
                    candidates.append((url.resolvingSymlinksInPath(), url.lastPathComponent))
                }
            }
        }
        var seen = Set<String>()
        var repositories: [Repository] = []
        for (url, name) in candidates {
            try Task.checkCancellation()
            guard manager.fileExists(atPath: url.path), let root = try await GitService.root(at: url.path), seen.insert(root).inserted else { continue }
            repositories.append(Repository(name: name, directory: root))
        }
        return repositories
    }
}
