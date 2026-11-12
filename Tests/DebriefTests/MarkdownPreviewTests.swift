import Foundation
import Testing
@testable import Debrief

struct MarkdownPreviewTests {
    @Test func imagesUseTheMarkdownFilesOwnPathAndRevision() async throws {
        let fixture = try await Fixture()
        let before = "<svg xmlns='http://www.w3.org/2000/svg'><title>Before</title></svg>"
        let after = "<svg xmlns='http://www.w3.org/2000/svg'><title>After</title></svg>"
        try fixture.write("docs/README.md", "# Before")
        try fixture.write("assets/logo icon.svg", before)
        try await fixture.commit()
        let base = try #require(try await fixture.repository().head)
        try fixture.write("docs/README.md", "# After")
        try fixture.write("assets/logo icon.svg", after)
        try await fixture.commit()
        try fixture.write("assets/logo icon.svg", "<svg/>")

        let repository = try await fixture.repository()
        let document = try await GitService.document(ChangedFile(path: "docs/README.md"), in: repository,
                                                      comparison: .branch, baseline: base, includeUncommitted: false)
        let original = try #require(document.markdownBefore)
        let modified = try #require(document.markdownAfter)
        let reference = "../assets/logo%20icon.svg?raw=true"
        let beforeImage = try await original.image(reference)
        let afterImage = try await modified.image(reference)
        #expect(beforeImage?.0 == Data(before.utf8) && beforeImage?.1 == "image/svg+xml")
        #expect(afterImage?.0 == Data(after.utf8) && afterImage?.1 == "image/svg+xml")
        #expect(modified.imagePath("../../assets/logo.svg") == nil)
        #expect(modified.imagePath("https://example.invalid/logo.svg") == nil)
        #expect(modified.imagePath("/.git/logo.svg") == nil)
    }
}
