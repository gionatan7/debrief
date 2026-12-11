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
                    let start = ContinuousClock.now
                    let data = try JSONSerialization.data(withJSONObject: payload)
                    let elapsed = try await evaluate("const start = performance.now(); window.debrief.render(JSON.parse(payload)); document.querySelector('.cm-editor').getBoundingClientRect(); return String(performance.now() - start)",
                                                     arguments: ["payload": String(decoding: data, as: UTF8.self)], in: view)
                    bridge.append(milliseconds(since: start))
                    rendering.append(try XCTUnwrap(Double(elapsed)))
                }
                var directBridge: [Double] = []
                for document in documents.reversed() {
                    let payload: [String: Any] = ["path": document.path, "original": document.original, "modified": document.modified,
                                                  "unified": unified, "wrap": false, "collapseUnchanged": true, "dark": true, "theme": "dark"]
                    let start = ContinuousClock.now
                    _ = try await evaluate("window.debrief.render(payload); document.querySelector('.cm-editor').getBoundingClientRect(); return ''",
                                           arguments: ["payload": payload], in: view)
                    directBridge.append(milliseconds(since: start))
                }
                report(prefix + (unified ? "unified_render_layout" : "split_render_layout"), samples: rendering)
                report(prefix + (unified ? "unified_bridge_roundtrip" : "split_bridge_roundtrip"), samples: bridge)
                report(prefix + (unified ? "unified_direct_bridge_roundtrip" : "split_direct_bridge_roundtrip"), samples: directBridge)
            }
        }
    }

    func testWorktreeAndRefreshPerformance() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DEBRIEF_PERF"] == "1")
        // Build a realistic multi-worktree monorepo fixture with nested repos and many tracked/untracked files.
        let main = try await Fixture(name: "monorepo")
        let nestedA = try await Fixture(name: "plugin-a")
        let nestedB = try await Fixture(name: "plugin-b")
        let extra1 = try await Fixture(name: "service-1")
        let extra2 = try await Fixture(name: "service-2")

        let sourceBody = (0..<60).map { "export const line\($0): number = \($0); // module code\n" }.joined()
        for pkg in 0..<25 {
            for idx in 0..<40 {
                try main.write("packages/pkg\(pkg)/file\(idx).ts", sourceBody)
            }
        }
        // Extra top-level folders with depth-2 files (stresses ProjectDiscovery's depth-2 scan).
        for dir in 0..<15 {
            for idx in 0..<40 {
                try main.write("module\(dir)/item\(idx).java", "public class Item\(idx) { int v = \(idx); }\n")
            }
        }
        try await main.commit()

        for sub in [nestedA, nestedB] {
            for idx in 0..<120 {
                try sub.write("src/sub\(idx).ts", sourceBody)
            }
            try await sub.commit()
        }
        try FileManager.default.createSymbolicLink(at: main.workspace.appendingPathComponent("plugin-a"), withDestinationURL: nestedA.workspace)
        try FileManager.default.createSymbolicLink(at: main.workspace.appendingPathComponent("plugin-b"), withDestinationURL: nestedB.workspace)

        let wtA = main.root.appendingPathComponent("wt-feature-a")
        let wtB = main.root.appendingPathComponent("wt-feature-b")
        try await main.git(["worktree", "add", "-b", "feature-a", wtA.path])
        try await main.git(["worktree", "add", "-b", "feature-b", wtB.path])
        try FileManager.default.createSymbolicLink(at: wtA.appendingPathComponent("plugin-a"), withDestinationURL: nestedA.workspace)
        try FileManager.default.createSymbolicLink(at: wtA.appendingPathComponent("plugin-b"), withDestinationURL: nestedB.workspace)

        // Populate changes in main and wt-feature-a (both staged & unstaged + untracked).
        for idx in 0..<6 {
            try main.write("packages/pkg0/file\(idx).ts", sourceBody + "export const mainEdit = \(idx);\n")
        }
        try await main.git(["add", "packages/pkg0/file0.ts", "packages/pkg0/file1.ts", "packages/pkg0/file2.ts"])

        for idx in 0..<6 {
            let fileURL = wtA.appendingPathComponent("packages/pkg1/file\(idx).ts")
            try Data((sourceBody + "export const wtAEdit = \(idx);\n").utf8).write(to: fileURL)
        }
        try await main.git(["-C", wtA.path, "add", "packages/pkg1/file0.ts", "packages/pkg1/file1.ts", "packages/pkg1/file2.ts"])
        let untrackedText = (0..<250).map { "const untrackedLine\($0) = \($0);\n" }.joined()
        for idx in 0..<20 {
            let url = wtA.appendingPathComponent("untracked-gen/u\(idx).ts")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(untrackedText.utf8).write(to: url)
        }

        // Extra repos with 3 worktrees each for catalog/activity benchmark.
        for repo in [extra1, extra2] {
            try repo.write("index.ts", "export const ok = true;\n")
            try await repo.commit()
            for suffix in ["wt1", "wt2"] {
                let wt = repo.root.appendingPathComponent(suffix)
                try await repo.git(["worktree", "add", "-b", suffix, wt.path])
            }
        }

        // 1. ProjectDiscovery
        var discoverySamples: [Double] = []
        let project = WorkspaceProject(id: main.workspace.path, name: "monorepo", directory: main.workspace.path)
        for _ in 0..<5 {
            let start = ContinuousClock.now
            let found = try await ProjectDiscovery.repositories(in: project)
            discoverySamples.append(milliseconds(since: start))
            XCTAssertEqual(found.count, 3)
        }
        report("project_discovery_monorepo", samples: discoverySamples)

        // 2. GitService.status
        var statusSamples: [Double] = []
        let mainSeed = Repository(name: "monorepo", directory: main.workspace.path)
        for _ in 0..<5 {
            let start = ContinuousClock.now
            let status = try await GitService.status(mainSeed)
            statusSamples.append(milliseconds(since: start))
            XCTAssertFalse(status.changes.isEmpty)
        }
        report("git_status_single", samples: statusSamples)

        // 3. GitService.document (.staged — 2 blobs)
        let wtAStatus = try await GitService.status(Repository(name: "monorepo", directory: wtA.path))
        let stagedFiles = wtAStatus.changes.filter { $0.indexStatus != "." && !$0.isUntracked }
        var stagedDocSamples: [Double] = []
        for file in stagedFiles {
            for _ in 0..<2 {
                let start = ContinuousClock.now
                let doc = try await GitService.document(file, in: wtAStatus, comparison: .staged, baseline: nil)
                stagedDocSamples.append(milliseconds(since: start))
                XCTAssertFalse(doc.modified.isEmpty)
            }
        }
        report("document_staged_load", samples: stagedDocSamples)

        // 4. GitService.lineStatistics (.combined with 20 untracked files)
        var statsSamples: [Double] = []
        for _ in 0..<5 {
            let start = ContinuousClock.now
            let unstaged = try await GitService.lineStatistics(in: wtAStatus, comparison: .unstaged, baseline: nil, files: wtAStatus.changes)
            let staged = try await GitService.lineStatistics(in: wtAStatus, comparison: .staged, baseline: nil, files: wtAStatus.changes)
            statsSamples.append(milliseconds(since: start))
            XCTAssertFalse(unstaged.isEmpty)
            XCTAssertFalse(staged.isEmpty)
        }
        report("line_statistics_with_untracked", samples: statsSamples)

        // 5. WorkspaceStore setup & worktree switching
        let store = WorkspaceStore(dataDirectory: main.root.appendingPathComponent("Data"))
        try store.importProjects([
            WorkspaceProject(id: main.workspace.path, name: "monorepo", directory: main.workspace.path),
            WorkspaceProject(id: extra1.workspace.path, name: "service-1", directory: extra1.workspace.path),
            WorkspaceProject(id: extra2.workspace.path, name: "service-2", directory: extra2.workspace.path),
        ])
        let catalogStart = ContinuousClock.now
        await store.refreshRepositoryCatalog(force: true)
        let catalogMs = milliseconds(since: catalogStart)
        let activityStart = ContinuousClock.now
        await store.refreshProjectActivity(force: true)
        let activityMs = milliseconds(since: activityStart)
        report("catalog_refresh_3repos_9wt", samples: [catalogMs])
        report("activity_refresh_3repos_9wt", samples: [activityMs])

        try await store.selectWorktree(main.workspace.path)

        // Cold switch: main -> wtA
        let coldStart = ContinuousClock.now
        try await store.selectWorktree(wtA.path)
        let coldMs = milliseconds(since: coldStart)
        report("worktree_switch_cold", samples: [coldMs])
        XCTAssertEqual(store.selectedRepositoryID, wtA.path)

        // Warm switches: wtA -> main -> wtA -> main -> wtA
        var warmSamples: [Double] = []
        for target in [main.workspace.path, wtA.path, main.workspace.path, wtA.path] {
            let start = ContinuousClock.now
            try await store.selectWorktree(target)
            warmSamples.append(milliseconds(since: start))
            XCTAssertEqual(store.selectedRepositoryID, target)
            XCTAssertNotNil(store.document)
        }
        report("worktree_switch_warm", samples: warmSamples)

        // 6. No-op refresh
        var noopSamples: [Double] = []
        for _ in 0..<5 {
            let start = ContinuousClock.now
            await store.refresh()
            noopSamples.append(milliseconds(since: start))
        }
        report("refresh_noop", samples: noopSamples)

        // 7. Build Mode switch (switching worktrees with buildMode enabled)
        store.buildMode = true
        await store.buildCountsTask?.value
        var buildSwitchSamples: [Double] = []
        for target in [main.workspace.path, wtA.path] {
            let start = ContinuousClock.now
            try await store.selectWorktree(target)
            await store.buildCountsTask?.value
            buildSwitchSamples.append(milliseconds(since: start))
        }
        report("worktree_switch_build_mode", samples: buildSwitchSamples)
        store.buildMode = false

        // 8. External `git add` detected via watcher (kqueue + FSEvents)
        let stagePath = "packages/pkg1/file4.ts"
        let stageStart = ContinuousClock.now
        try await main.git(["-C", wtA.path, "add", stagePath])
        var detectedMs: Double = -1
        for _ in 0..<250 {
            if store.changeSections.first(where: { $0.comparison == .staged })?.changes.contains(where: { $0.file.path == stagePath }) == true {
                detectedMs = milliseconds(since: stageStart)
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        report("external_stage_watcher_latency", samples: [detectedMs])
        XCTAssertGreaterThan(detectedMs, 0, "Watcher should detect external git add")

        // 9. Focus refresh (`handleApplicationDidBecomeActive`) immediately picks up external staging
        store.ready = true
        let focusStagePath = "packages/pkg1/file5.ts"
        try await main.git(["-C", wtA.path, "add", focusStagePath])
        let focusStart = ContinuousClock.now
        store.handleApplicationDidBecomeActive()
        var focusMs: Double = -1
        for _ in 0..<250 {
            if store.changeSections.first(where: { $0.comparison == .staged })?.changes.contains(where: { $0.file.path == focusStagePath }) == true {
                focusMs = milliseconds(since: focusStart)
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        report("focus_refresh_after_external_stage", samples: [focusMs])
        XCTAssertGreaterThan(focusMs, 0, "Focus refresh should surface newly staged file quickly")

        // 10. Linked worktree external `git commit` detected via kqueue on common git dir refs
        let priorHead = store.repository?.head
        let commitStart = ContinuousClock.now
        try await main.git(["-C", wtA.path, "commit", "-m", "Watcher test commit"])
        var commitDetectedMs: Double = -1
        for _ in 0..<250 {
            if store.repository?.head != priorHead {
                commitDetectedMs = milliseconds(since: commitStart)
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        report("linked_wt_commit_watcher_latency", samples: [commitDetectedMs])
        XCTAssertGreaterThan(commitDetectedMs, 0, "Watcher should detect external commit in linked worktree")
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
