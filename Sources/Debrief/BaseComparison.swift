import Foundation
import DebriefControl

struct ComparisonPreference: Codable {
    var mode: String
    var base: String
    var includeUncommitted: Bool
}

struct ComparisonReference: Identifiable, Sendable {
    let id: String
    let reference: String
    let title: String
    let detail: String
    let kind: String
}

extension GitService {
    static func comparisonBase(_ scope: Comparison, reference: String, in repository: Repository) async throws -> String? {
        guard scope.usesBase else { return nil }
        let resolved = try await resolve(reference, in: repository)
        guard scope == .branch else { return resolved }
        guard let head = repository.head else { throw ControlError("Commit to this branch before comparing it.") }
        let data = try await checked(repository.directory, ["merge-base", "--all", resolved, head])
        let bases = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard bases.count == 1 else { throw ControlError("The branches need a unique common ancestor. Choose an exact commit with Since commit instead.") }
        return String(bases[0])
    }

    static func defaultComparisonBase(in repository: Repository) async -> String {
        if let output = try? await command(repository.directory, ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]), output.status == 0 {
            return output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for name in ["main", "master"] {
            if (try? await resolve("refs/heads/" + name, in: repository)) != nil { return "refs/heads/" + name }
        }
        return "HEAD"
    }

    static func comparisonReferences(in repository: Repository) async throws -> [ComparisonReference] {
        let data = try await checked(repository.directory, ["for-each-ref", "--sort=-committerdate", "--format=%(refname)%00%(objectname:short)%00%(subject)", "refs/heads", "refs/remotes", "refs/tags"])
        var values: [ComparisonReference] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: "\0", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3, !fields[0].hasSuffix("/HEAD") else { continue }
            let kind = fields[0].hasPrefix("refs/tags/") ? "Tag" : "Branch"
            let reference = fields[0].replacingOccurrences(of: "refs/heads/", with: "").replacingOccurrences(of: "refs/remotes/", with: "").replacingOccurrences(of: "refs/tags/", with: "")
            values.append(ComparisonReference(id: fields[0], reference: fields[0], title: reference, detail: fields[1] + " · " + fields[2], kind: kind))
        }
        let commits = try await command(repository.directory, ["log", "-80", "--format=%H%x00%h%x00%s", "--"])
        if commits.status == 0 {
            for line in commits.text.split(separator: "\n") {
                let fields = line.split(separator: "\0", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                if fields.count == 3 { values.append(ComparisonReference(id: fields[0], reference: fields[0], title: fields[2], detail: fields[1], kind: "Commit")) }
            }
        }
        return values
    }

    static func comparisonTarget(_ scope: Comparison, in repository: Repository, includeUncommitted: Bool? = nil) -> String? {
        guard scope.usesBase, !(includeUncommitted ?? (scope == .baseline)) else { return nil }
        return repository.head
    }
}

extension WorkspaceStore {
    var comparisonPreferenceKey: String? { repository.map { $0.directory + "\0" + $0.branch } }

    func restoreComparisonPreference() {
        guard let key = comparisonPreferenceKey, key != loadedComparisonPreference else { return }
        loadedComparisonPreference = key
        let saved = comparisonPreferences[key]
        comparison = Comparison.allCases.first { $0.controlName == saved?.mode } ?? .combined
        baselineReference = saved?.base ?? "HEAD~1"
        baselineInput = baselineReference
        includeUncommitted = saved?.includeUncommitted ?? false
    }

    func rememberComparisonPreference() {
        guard let key = comparisonPreferenceKey else { return }
        loadedComparisonPreference = key
        comparisonPreferences[key] = ComparisonPreference(mode: comparison.controlName, base: baselineReference, includeUncommitted: includeUncommitted)
        savePreferences()
    }
}
