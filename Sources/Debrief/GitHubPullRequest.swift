import Foundation
import DebriefControl

struct GitHubPullRequestLink: Sendable, Equatable {
    let owner: String
    let repository: String
    let number: Int

    init?(_ text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "https", components.host?.lowercased() == "github.com",
              components.port == nil, components.user == nil, components.password == nil else { return nil }
        let pieces = components.percentEncodedPath.split(separator: "/")
        guard pieces.count >= 4, let owner = pieces[0].removingPercentEncoding,
              let repository = pieces[1].removingPercentEncoding, pieces[2] == "pull",
              let number = Int(pieces[3]), number > 0 else { return nil }
        let ownerCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
        let repositoryCharacters = ownerCharacters.union(CharacterSet(charactersIn: "_."))
        guard !owner.isEmpty, owner.unicodeScalars.allSatisfy(ownerCharacters.contains),
              !repository.isEmpty, repository != ".", repository != "..",
              repository.unicodeScalars.allSatisfy(repositoryCharacters.contains) else { return nil }
        self.owner = owner
        self.repository = repository
        self.number = number
    }

    var title: String { "\(owner)/\(repository)#\(number)" }
    var endpoint: String { "repos/\(owner)/\(repository)/pulls/\(number)" }
    var url: URL { URL(string: "https://github.com/\(owner)/\(repository)/pull/\(number)")! }
}

struct GitHubPullRequest: Sendable {
    struct Metadata: Decodable, Sendable {
        struct Revision: Decodable, Equatable, Sendable {
            let ref: String
            let sha: String
            let label: String
        }

        let title: String
        let state: String
        let draft: Bool
        let merged: Bool
        let base: Revision
        let head: Revision
        let changedFiles: Int
        let additions: Int
        let deletions: Int

        var status: String { merged ? "Merged" : state == "closed" ? "Closed" : draft ? "Draft" : "Open" }
    }

    struct File: Decodable, Identifiable, Sendable {
        var id: String { filename }
        let filename: String
        let previousFilename: String?
        let status: String
        let additions: Int
        let deletions: Int
        let patch: String?
    }

    let link: GitHubPullRequestLink
    let metadata: Metadata
    let files: [File]

    static func load(_ link: GitHubPullRequestLink) async throws -> Self {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 35
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var client = Client(session: session)
        let metadata: Metadata = try await client.get(link.endpoint)
        let expected = min(metadata.changedFiles, 3000)
        var files: [File] = []
        var filenames: Set<String> = []
        while files.count < expected {
            let page: [File] = try await client.get(link.endpoint + "/files?per_page=100&page=\(files.count / 100 + 1)")
            guard !page.isEmpty, page.allSatisfy({ filenames.insert($0.filename).inserted }) else {
                throw ControlError("The pull request files changed while loading. Reload to try again.")
            }
            files.append(contentsOf: page)
            if page.count < 100 { break }
        }
        if expected > 0 {
            let latest: Metadata = try await client.get(link.endpoint)
            guard latest.head == metadata.head, latest.base == metadata.base,
                  latest.changedFiles == metadata.changedFiles, files.count == expected else {
                throw ControlError("The pull request changed while loading. Reload to see the current version.")
            }
            return Self(link: link, metadata: latest, files: files)
        }
        return Self(link: link, metadata: metadata, files: files)
    }

    private struct Client {
        let session: URLSession
        private var authenticated = false
        private let maximumResponseSize = 12 * 1024 * 1024

        init(session: URLSession) { self.session = session }

        mutating func get<T: Decodable>(_ path: String) async throws -> T {
            let data: Data
            if authenticated { data = try await authenticatedGET(path) }
            else {
                var request = URLRequest(url: URL(string: "https://api.github.com/" + path)!)
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("Debrief", forHTTPHeaderField: "User-Agent")
                request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
                let (responseData, response) = try await session.data(for: request)
                guard let response = response as? HTTPURLResponse else {
                    throw ControlError("GitHub did not return a valid response.")
                }
                switch response.statusCode {
                case 200: data = responseData
                case 401, 403, 404, 429:
                    data = try await authenticatedGET(path)
                    authenticated = true
                default: throw ControlError("GitHub returned HTTP \(response.statusCode).")
                }
            }
            guard data.count <= maximumResponseSize else { throw ControlError("This GitHub response is too large to display.") }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(T.self, from: data)
        }

        private func authenticatedGET(_ path: String) async throws -> Data {
            let locations = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/opt/local/bin/gh"]
            guard let executable = locations.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw ControlError("GitHub denied access. For private pull requests, make sure GitHub CLI is installed and signed in with access.")
            }
            let output = try await withThrowingTaskGroup(of: CommandOutput.self) { group in
                group.addTask {
                    try await CommandRunner.run(executable, ["api", "--hostname", "github.com", "--method", "GET",
                        "-H", "Accept: application/vnd.github+json", "-H", "X-GitHub-Api-Version: 2022-11-28", path],
                        maximumOutputSize: maximumResponseSize)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(25))
                    throw ControlError("GitHub took too long to respond.")
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw CancellationError() }
                return result
            }
            guard !output.truncated else { throw ControlError("This GitHub response is too large to display.") }
            guard output.status == 0 else {
                throw ControlError("Couldn’t read this pull request. Confirm the URL and your GitHub CLI access.")
            }
            return output.data
        }
    }
}
