import Foundation
import Testing
@testable import Debrief

struct GitHubPullRequestTests {
    @Test func acceptsPullRequestLinksAndRejectsOtherEndpoints() throws {
        let link = try #require(GitHubPullRequestLink("https://github.com/example/my.repo/pull/42/files?view=split"))
        #expect(link.endpoint == "repos/example/my.repo/pulls/42")
        #expect(link.url.absoluteString == "https://github.com/example/my.repo/pull/42")
        for invalid in ["https://github.com.example.com/a/b/pull/1", "https://other@github.com/a/b/pull/1",
                        "https://github.com/a/%2e%2e/pull/1", "https://github.com/a%2fb/c/pull/1",
                        "https://github.com/a/b/issues/1", "https://github.com/a/b/pull/-1"] {
            #expect(GitHubPullRequestLink(invalid) == nil)
        }
    }

    @Test func decodesHostedMetadataAndFilesWithoutRequiringAPatch() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let metadata = try decoder.decode(GitHubPullRequest.Metadata.self, from: Data("""
        {"title":"Improve preview","state":"closed","draft":false,"merged":true,"changed_files":2,
         "additions":1,"deletions":1,"base":{"ref":"main","sha":"base","label":"team:main"},
         "head":{"ref":"feature","sha":"head","label":"fork:feature"}}
        """.utf8))
        let files = try decoder.decode([GitHubPullRequest.File].self, from: Data(#"""
        [{"filename":"new.png","previous_filename":"old.png","status":"renamed","additions":0,"deletions":0},
         {"filename":"code.swift","status":"modified","additions":1,"deletions":1,"patch":"@@ -1 +1 @@\n-old\n+new"}]
        """#.utf8))
        #expect(metadata.status == "Merged" && metadata.head.label == "fork:feature" && metadata.changedFiles == 2)
        #expect(files[0].previousFilename == "old.png" && files[0].patch == nil)
        #expect(files[1].patch?.contains("+new") == true)
    }
}
