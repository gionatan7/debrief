import Foundation
import WebKit
import XCTest
@testable import Debrief

/// Opt-in release measurements use disposable repositories and the real WebKit renderer.
@MainActor final class PerformanceTests: XCTestCase {
    func testReviewPipelinePerformance() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DEBRIEF_PERF"] == "1")
        let fixture = try await Fixture()
        let original = (0..<1800).map { "export const value\($0) = \($0); // unchanged source context\n" }.joined()
        for index in 0..<6 { try fixture.write("src/file\(index).ts", original) }
        try await fixture.commit()
        for index in 0..<6 {
            try fixture.write("src/file\(index).ts", original.replacingOccurrences(of: "value900 = 900", with: "value900 = \(2000 + index)"))
        }
        let repository = try await fixture.repository()
        let store = WorkspaceStore()
        store.repositories = [repository]
        store.selectedRepositoryID = repository.id
        await store.loadFiles()
        var documents: [DiffDocument] = []
        var firstReads: [Double] = []
        var repeatedReads: [Double] = []
        for pass in 0..<2 {
            for file in store.files {
                store.selectedChangeID = FileChange.ID(path: file.path, comparison: .unstaged)
                let start = ContinuousClock.now
                await store.loadDiff()
                let elapsed = milliseconds(since: start)
                if pass == 0 { firstReads.append(elapsed) } else { repeatedReads.append(elapsed) }
                documents.append(try XCTUnwrap(store.document))
            }
        }
        report("git_first_open", samples: firstReads)
        report("git_revisit", samples: repeatedReads)
        var referenceReads: [Double] = []
        var directReads: [Double] = []
        for file in store.files {
            let start = ContinuousClock.now
            let metadata = try await GitService.checked(repository.directory, ["ls-files", "-s", "-z", "--", file.path])
            let hash = try XCTUnwrap(String(decoding: metadata, as: UTF8.self).split(separator: " ").dropFirst().first)
            _ = try await GitService.checked(repository.directory, ["cat-file", "-s", String(hash)])
            _ = try await GitService.checked(repository.directory, ["cat-file", "blob", String(hash)])
            referenceReads.append(milliseconds(since: start))
            let directStart = ContinuousClock.now
            _ = try await GitService.checked(repository.directory, ["cat-file", "blob", ":" + file.path])
            directReads.append(milliseconds(since: directStart))
        }
        report("reference_git_three_processes", samples: referenceReads)
        report("git_direct_blob", samples: directReads)
        let largeStore = WorkspaceStore()
        largeStore.files = (0..<10000).map { ChangedFile(path: "src/file\($0).ts", worktreeStatus: "M") }
        largeStore.selectedChangeID = FileChange.ID(path: "src/file9999.ts", comparison: .unstaged)
        var checksum = 0
        let lookupStart = ContinuousClock.now
        for _ in 0..<500 { checksum += largeStore.selectedFile?.path.count ?? 0 }
        XCTAssertGreaterThan(checksum, 0)
        report("selection_lookup_10000_files", samples: [milliseconds(since: lookupStart) / 500])

        var renderers = [("", try XCTUnwrap(Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Resources")))]
        if let baseline = ProcessInfo.processInfo.environment["DEBRIEF_BASELINE_RENDERER"] {
            renderers.insert(("reference_", URL(fileURLWithPath: baseline)), at: 0)
        }
        for (prefix, url) in renderers {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700), configuration: configuration)
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            defer { view.stopLoading() }
            var ready = false
            for _ in 0..<100 {
                if (try? await evaluate("return String(!!window.debrief)", in: view)) == "true" { ready = true; break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(ready)
            guard ready else { return }
            for unified in [false, true] {
                var rendering: [Double] = []
                var bridge: [Double] = []
                for document in documents {
                    let payload: [String: Any] = ["path": document.path, "original": document.original, "modified": document.modified,
                                                  "unified": unified, "wrap": false, "collapseUnchanged": true, "dark": true, "theme": "dark"]
                    let data = try JSONSerialization.data(withJSONObject: payload)
                    let start = ContinuousClock.now
                    let elapsed = try await evaluate("const start = performance.now(); window.debrief.render(JSON.parse(payload)); document.querySelector('.cm-editor').getBoundingClientRect(); return String(performance.now() - start)",
                                                     arguments: ["payload": String(decoding: data, as: UTF8.self)], in: view)
                    bridge.append(milliseconds(since: start))
                    rendering.append(try XCTUnwrap(Double(elapsed)))
                }
                report(prefix + (unified ? "unified_render_layout" : "split_render_layout"), samples: rendering)
                report(prefix + (unified ? "unified_bridge_roundtrip" : "split_bridge_roundtrip"), samples: bridge)
            }
        }
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
    }

    private func report(_ name: String, samples: [Double]) {
        let sorted = samples.sorted()
        print("PERF \(name) median_ms=\(String(format: "%.3f", sorted[sorted.count / 2])) max_ms=\(String(format: "%.3f", sorted.last ?? 0)) n=\(samples.count)")
    }

    private func evaluate(_ script: String, arguments: [String: Any] = [:], in view: WKWebView) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { result in
                switch result {
                case .success(let value): continuation.resume(returning: value as? String ?? "")
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }
}
