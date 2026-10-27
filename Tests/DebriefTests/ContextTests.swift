import Foundation
import Testing
import DebriefControl
@testable import Debrief

@MainActor struct ContextTests {
    @Test func plainFileAndWholeChangesIncludeSeparateStagedAndUnstagedDiffs() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "const value = 1;\n")
        try await fixture.commit()
        try fixture.write("file.ts", "const value = 2;\n")
        try await fixture.git(["add", "file.ts"])
        try fixture.write("file.ts", "const value = 3;\n")
        try fixture.write("new.ts", "export const added = true;\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        let staged = try #require(store.changeSections.first(where: { $0.comparison == .staged })?.changes.first)
        await store.selectChange(staged.id)
        let file = try await store.contextPrompt(scope: "file")
        #expect(file.text.contains("const value = 1;") && file.text.contains("const value = 2;"))
        #expect(!file.text.contains("const value = 3;"))
        #expect(!file.text.contains(fixture.workspace.path) && !file.text.contains("Debrief-context-"))
        let all = try await store.contextPrompt(scope: "changes")
        #expect(all.fileCount == 2 && !all.truncated)
        #expect(all.text.contains("[staged, M]") && all.text.contains("[unstaged, M]"))
        #expect(all.text.contains("const value = 3;") && all.text.contains("export const added = true;"))
        #expect(store.activeReview == nil)
        let control = AppControl(store: store, startServer: false)
        let prepared = await control.respond(ControlRequest("context.prepare", ["scope": "file"]))
        let id = try #require(prepared.result?["contextID"]?.string)
        let first = await control.respond(ControlRequest("context.read", ["context": id, "offset": "0", "limit": "16"]))
        #expect(first.ok && first.result?["nextOffset"] == .number(16))
        let preview = await control.respond(ControlRequest("storage.purge", ["scope": "text", "all": "true"]))
        #expect(preview.ok)
        let refused = await control.respond(ControlRequest("storage.purge", ["scope": "text", "all": "true", "confirm": "true", "plan-id": "wrong"]))
        #expect(!refused.ok)
    }

    @Test func capturedBlockPromptIncludesWhatWhyAndPurgeClearsPreparedContext() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n")
        try await fixture.commit()
        try fixture.write("file.ts", "after\n")
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        var record = try await store.reviewLibrary.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Context fixture", paths: nil, mutationID: UUID().uuidString)
        let block = try #require(record.files.first?.blocks.first)
        record = try await store.reviewLibrary.submit(ReviewSubmission(version: 1, reviewID: record.id, expectedRevision: record.revision, mutationID: UUID().uuidString,
            proposals: [ProposedCommit(id: "change", message: "fix: explain the fixture", purpose: "Keep the captured change understandable.", blockIDs: [block.id], dependsOn: [])],
            explanations: [BlockExplanation(blockID: block.id, kind: "bug", what: "Replace the initial text.", why: "Exercise the block prompt's reason field.")]))
        try await store.showReview(record.id)
        let prompt = try await store.contextPrompt(scope: "block", blockID: block.id)
        #expect(prompt.text.contains("BEFORE:\nbefore") && prompt.text.contains("AFTER:\nafter"))
        #expect(prompt.text.contains("What: Replace the initial text.") && prompt.text.contains("Why: Exercise"))
        #expect(!prompt.text.contains(fixture.workspace.path))
        let control = AppControl(store: store, startServer: false)
        _ = await control.respond(ControlRequest("context.prepare", ["scope": "changes"]))
        #expect(store.preparedContext != nil)
        let plan = try await store.reviewLibrary.purgePlan(StorageFilter(scope: .text, reviewID: record.id))
        _ = try await store.applyStorage(plan)
        #expect(store.activeReview == nil && store.preparedContext == nil && !store.reviewMode)
        #expect(!store.files.isEmpty)
    }

    @Test func boundedPromptsMarkTruncationWithoutSplittingUnicode() {
        var prompt = ContextPrompt()
        prompt.append(String(repeating: "é🪴\n", count: 100000))
        #expect(prompt.truncated && prompt.text.utf8.count <= ContextPrompt.maximumBytes)
        #expect(!prompt.text.contains("�"))
    }
}
