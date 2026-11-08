import Foundation
import CoreGraphics
import ImageIO
import Testing
import DebriefControl
@testable import Debrief

struct ReviewTests {
    private func proposal(_ record: ReviewRecord, blocks: [String]? = nil, id: String = "fix") -> ProposedCommit {
        ProposedCommit(id: id, message: "fix: preserve captured edits", purpose: "Keep the exact authored changes reviewable.",
                       blockIDs: blocks ?? record.files.flatMap(\.blocks).map(\.id), dependsOn: [])
    }
    private func submission(_ record: ReviewRecord, proposals: [ProposedCommit], mutation: String = UUID().uuidString) -> ReviewSubmission {
        ReviewSubmission(version: 1, reviewID: record.id, expectedRevision: record.revision, mutationID: mutation, proposals: proposals,
                         explanations: record.files.flatMap(\.blocks).map {
                             BlockExplanation(blockID: $0.id, kind: "bug", what: "Preserve the captured content and file state.", why: "Prevent the reviewed proposal from diverging from the authored change.")
                         })
    }

    @Test(arguments: [false, true]) func cancelledValidationDoesNotReportReviewFailures(withProposal: Bool) async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "before\n")
        try await fixture.commit()
        try fixture.write("file.ts", "after\n")
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let record = try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil,
                                               title: "Cancellation fixture", paths: nil, mutationID: UUID().uuidString)
        if withProposal { _ = try await library.submit(submission(record, proposals: [proposal(record)])) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await library.validate(record.id)
        }
        do {
            _ = try await task.value
            Issue.record("Cancellation must propagate instead of becoming a failed replay or unavailable repository.")
        } catch is CancellationError { }
    }

    @Test func captureCoverageEvidenceIdempotencyAndFreshness() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.ts", "const value = 1;\n")
        try await fixture.commit()
        try fixture.write("file.ts", "const value = 2;\n")
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let captureID = UUID().uuidString
        let repository = try await fixture.repository()
        let originalStatus = try await fixture.git(["status", "--porcelain=v1"])
        let record = try await library.capture(repository: repository, comparison: .combined, baseline: nil, title: "Fixture review", paths: nil, mutationID: captureID)
        let duplicate = try await library.capture(repository: repository, comparison: .combined, baseline: nil, title: "Fixture review", paths: nil, mutationID: captureID)
        #expect(record.id == duplicate.id)
        let initial = try await library.validate(record.id)
        #expect(!initial.complete && initial.unexplainedBlockIDs.count == 1)
        let input = submission(record, proposals: [proposal(record)])
        let submitted = try await library.submit(input)
        let reloaded = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        #expect(try await reloaded.submit(input).revision == submitted.revision)
        let validation = try await library.validate(record.id)
        #expect(validation.sequence == "patches_apply_in_order")
        #expect(validation.complete && validation.issues.isEmpty, "A fully explained review needs no screenshots")
        let state = try #require(validation.proposalStates.first)
        let imageURL = fixture.root.appendingPathComponent("test-image.png")
        let pixels: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 255]
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let target = try #require(CGImageDestinationCreateWithURL(imageURL as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: "incidental metadata"]] as CFDictionary)
        #expect(CGImageDestinationFinalize(target))
        // Fail the rebuildable index write: the authoritative record and image must still commit together.
        let summary = fixture.root.appendingPathComponent("Data/Reviews/\(record.id)/summary.json")
        try FileManager.default.removeItem(at: summary)
        try FileManager.default.createDirectory(at: summary, withIntermediateDirectories: false)
        let evidence = EvidenceInput(reviewID: record.id, expectedRevision: submitted.revision, mutationID: UUID().uuidString, proposalID: "fix", path: imageURL.path, caption: "Image import fixture", stateID: state.after, scope: "proposal", phase: "after", capturedAt: nil, blockIDs: [try #require(record.files.first?.blocks.first).id])
        var invalid = evidence
        invalid.blockIDs = ["not-a-captured-block"]
        await #expect(throws: (any Error).self) { try await library.attach(invalid) }
        let attached = try await library.attach(evidence)
        #expect(attached.evidence.first?.blockIDs == evidence.blockIDs)
        try FileManager.default.removeItem(at: imageURL)
        #expect(try await library.attach(evidence).revision == attached.revision)
        let freshLibrary = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        #expect(try await freshLibrary.load(record.id).evidence.first?.blockIDs == evidence.blockIDs)
        #expect(try await freshLibrary.list().first?.revision == attached.revision)
        let complete = try await freshLibrary.validate(record.id)
        #expect(complete.complete, "\(complete.issues)")
        #expect(complete.evidenceStatus[try #require(attached.evidence.first).id] == "matches_captured_state_agent_supplied")
        #expect(try await fixture.git(["status", "--porcelain=v1"]) == originalStatus)
        let url = try await freshLibrary.evidenceURL(record.id, evidenceID: #require(attached.evidence.first).id)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        #expect((properties?[kCGImagePropertyPNGDictionary] as? [CFString: Any])?[kCGImagePropertyPNGDescription] == nil)
        let file = fixture.workspace.appendingPathComponent("file.ts")
        let date = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]
        try fixture.write("file.ts", "const value = 3;\n")
        if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path) }
        let stale = try await freshLibrary.validate(record.id)
        #expect(stale.sourceState == "stale" && !stale.complete)
        #expect(try await freshLibrary.content(record.id, #require(record.files.first).id, side: "after") == "const value = 2;\n")
        do { _ = try await freshLibrary.submit(submission(record, proposals: [proposal(record)])); Issue.record("Accepted stale revision") }
        catch { #expect(error.localizedDescription.contains("revision")) }
    }

    @Test func replayShiftsBlocksInEitherProposalOrder() async throws {
        let fixture = try await Fixture()
        let original = (1...40).map { "line \($0)\n" }.joined()
        try fixture.write("file.txt", original)
        try await fixture.commit()
        try fixture.write("file.txt", original.replacingOccurrences(of: "line 4\n", with: "line 4\ninserted\n").replacingOccurrences(of: "line 32\n", with: "replacement\n"))
        for reverse in [false, true] {
            let library = ReviewLibrary(directory: fixture.root.appendingPathComponent(reverse ? "Reverse" : "Forward"))
            let record = try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Order fixture", paths: nil, mutationID: UUID().uuidString)
            let blocks = try #require(record.files.first).blocks
            #expect(blocks.count == 2)
            let ordered = reverse ? Array(blocks.reversed()) : blocks
            let proposals = ordered.enumerated().map { proposal(record, blocks: [$0.element.id], id: "step-\($0.offset)") }
            _ = try await library.submit(submission(record, proposals: proposals))
            let result = try await library.validate(record.id)
            #expect(result.sequence == "patches_apply_in_order", "\(result.issues)")
            #expect(result.issues.allSatisfy { $0.contains("screenshot") })
        }
    }

    @Test func replayStructuralAndLineEndingCases() async throws {
        let fixture = try await Fixture()
        try fixture.write("crlf.txt", "one\r\ntwo\r\nthree\r\n")
        try fixture.write("no-newline.txt", "first\nlast")
        try fixture.write("remove-empty.txt", "")
        try fixture.write("executable.sh", "echo hello\n")
        try fixture.write("old\nname.txt", "rename\n")
        try fixture.write("regular", "target")
        try FileManager.default.createSymbolicLink(atPath: fixture.workspace.appendingPathComponent("link").path, withDestinationPath: "target")
        try await fixture.commit()
        try fixture.write("crlf.txt", "one\r\nchanged\r\nthree\r\n")
        try fixture.write("no-newline.txt", "first\nchanged")
        try FileManager.default.removeItem(at: fixture.workspace.appendingPathComponent("remove-empty.txt"))
        try fixture.write("add-empty.txt", "")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.workspace.appendingPathComponent("executable.sh").path)
        try await fixture.git(["mv", "--", "old\nname.txt", "new\nname.txt"])
        try FileManager.default.removeItem(at: fixture.workspace.appendingPathComponent("regular"))
        try FileManager.default.createSymbolicLink(atPath: fixture.workspace.appendingPathComponent("regular").path, withDestinationPath: "new-target")
        try FileManager.default.removeItem(at: fixture.workspace.appendingPathComponent("link"))
        try fixture.write("link", "regular now\n")
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let record = try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Structural fixture", paths: nil, mutationID: UUID().uuidString)
        _ = try await library.submit(submission(record, proposals: [proposal(record)]))
        let result = try await library.validate(record.id)
        #expect(result.sourceState == "matches")
        #expect(result.sequence == "patches_apply_in_order", "\(result.issues)")
        #expect(result.issues.allSatisfy { $0.contains("screenshot") }, "\(result.issues)")
        let patch = try await library.exportPatch(record.id, proposalID: "fix")
        #expect(patch.contains("new file mode 120000") && patch.contains("deleted file mode 120000"))
        for (path, kind) in [("add-empty.txt", DiffChangeKind.added), ("remove-empty.txt", .deleted), ("crlf.txt", .modified)] {
            let file = try #require(record.files.first { $0.path == path })
            for proposalID in [nil, "fix"] as [String?] {
                let document = try await library.document(reviewID: record.id, fileID: file.id, proposalID: proposalID)
                #expect(document.changeKind == kind)
            }
        }
        #expect(ReviewText.lines("a\r\nb\r\n") == ["a\r\n", "b\r\n"])
    }

    @Test func stagedAndUnstagedCaptureStaySeparate() async throws {
        let fixture = try await Fixture()
        try fixture.write("file.txt", "before\n")
        try await fixture.commit()
        try fixture.write("file.txt", "staged\n")
        try await fixture.git(["add", "--", "file.txt"])
        try fixture.write("file.txt", "working\n")
        for comparison in [Comparison.staged, .unstaged] {
            let library = ReviewLibrary(directory: fixture.root.appendingPathComponent(comparison.rawValue))
            let record = try await library.capture(repository: fixture.repository(), comparison: comparison, baseline: nil, title: "Comparison fixture", paths: nil, mutationID: UUID().uuidString)
            let file = try #require(record.files.first)
            #expect(try await library.content(record.id, file.id, side: "before") == (comparison == .staged ? "before\n" : "staged\n"))
            #expect(try await library.content(record.id, file.id, side: "after") == (comparison == .staged ? "staged\n" : "working\n"))
            _ = try await library.submit(submission(record, proposals: [proposal(record)]))
            let result = try await library.validate(record.id)
            #expect(result.sourceState == "matches" && result.sequence == "patches_apply_in_order", "\(result.issues)")
        }
    }

    @Test func directoryReplacementAndUnavailableSource() async throws {
        let fixture = try await Fixture()
        try fixture.write("item", "old file\n")
        try await fixture.commit()
        try FileManager.default.removeItem(at: fixture.workspace.appendingPathComponent("item"))
        try fixture.write("item/child.txt", "new child\n")
        let library = ReviewLibrary(directory: fixture.root.appendingPathComponent("Data"))
        let record = try await library.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Replacement fixture", paths: nil, mutationID: UUID().uuidString)
        _ = try await library.submit(submission(record, proposals: [proposal(record)]))
        let result = try await library.validate(record.id)
        #expect(result.sequence == "patches_apply_in_order", "\(result.issues)")
        try FileManager.default.moveItem(at: fixture.workspace, to: fixture.root.appendingPathComponent("moved"))
        #expect(try await library.validate(record.id).sourceState == "unavailable")
    }
}
