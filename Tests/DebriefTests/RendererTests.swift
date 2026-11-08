// Verifies real WebKit document replacement and split/unified editor lifecycles.
import Foundation
import WebKit
import SwiftUI
import XCTest
@testable import Debrief

@MainActor final class RendererTests: XCTestCase {
    func testAddedAndDeletedFilesShowPlainSyntaxHighlightedContent() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(NoteProbe(), name: "bridge")
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.requestAnimationFrame = callback => window.setTimeout(() => callback(performance.now()), 16); window.cancelAnimationFrame = id => window.clearTimeout(id);",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700), configuration: configuration)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Resources"))
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        defer { view.stopLoading(); configuration.userContentController.removeScriptMessageHandler(forName: "bridge") }
        for _ in 0..<100 {
            if (try? await evaluate("return String(!!window.debrief)", in: view)) == "true" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let content = (1...120).map { "const value\($0) = \($0);\n" }.joined()
        for unified in [false, true] {
            for kind in ["added", "deleted"] {
                var payload: [String: Any] = ["path": "whole-file.ts", "original": kind == "deleted" ? content : "",
                    "modified": kind == "added" ? content : "", "changeKind": kind, "unified": unified,
                    "wrap": false, "collapseUnchanged": true, "dark": true, "theme": "cobalt2",
                    "hints": [["id": "note", "line": kind == "deleted" ? 1 : 8,
                               "originalLine": kind == "deleted" ? 8 : 1, "hasExplanation": true]]]
                _ = try await evaluate("window.debrief.render(payload); return ''", arguments: ["payload": payload], in: view)
                try await Task.sleep(for: .milliseconds(100))
                let actual = try await evaluate("return String(document.querySelectorAll('.cm-editor').length) + ':' + String(document.querySelectorAll('.cm-changedLine, .cm-changedText, .cm-deletedChunk, .cm-collapsedLines').length) + ':' + String(document.querySelector('.cm-content').textContent.includes('const value1 = 1;'))", in: view)
                XCTAssertEqual(actual, "1:0:true", "\(kind) must show only its existing version without diff decoration")
                let syntax = try await evaluate("return [...document.querySelectorAll('.cm-content span')].filter(e => e.textContent === 'const').some(e => getComputedStyle(e).color === 'rgb(255, 198, 0)') ? 'highlighted' : 'missing'", in: view)
                XCTAssertEqual(syntax, "highlighted")
                let note = try await evaluate("const note = document.querySelector('.cm-blockNote'); const line = document.querySelectorAll('.cm-line')[7]; return String(!!note && !!line && Math.abs(note.getBoundingClientRect().top-line.getBoundingClientRect().top)<line.clientHeight)", in: view)
                XCTAssertEqual(note, "true", "Notes must use the visible version's line numbers")
                _ = try await evaluate("window.plainEditor = document.querySelector('.cm-editor'); document.querySelector('.cm-scroller').scrollTop = 200; return ''", in: view)
                payload["unified"] = !unified
                payload["collapseUnchanged"] = false
                payload["theme"] = "light"
                let retained = try await evaluate("window.debrief.render(payload); window.debrief.navigate(1); return String(window.plainEditor === document.querySelector('.cm-editor')) + ':' + String(document.querySelector('.cm-scroller').scrollTop > 0)", arguments: ["payload": payload], in: view)
                XCTAssertEqual(retained, "true:true", "Options must preserve the plain editor and its scroll position")
                payload["changeKind"] = "modified"
                payload["unified"] = false
                let comparison = try await evaluate("window.debrief.render(payload); return String(document.querySelectorAll('.cm-editor').length) + ':' + String(document.querySelectorAll('.cm-changedLine').length > 0)", arguments: ["payload": payload], in: view)
                XCTAssertEqual(comparison, "2:true", "Filling or emptying an existing file must remain a normal comparison")
            }
        }
    }

    func testNewStagedFilesAppearWithTheirParentFoldersExpanded() async throws {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-staging-test-" + UUID().uuidString)
        let store = WorkspaceStore(dataDirectory: data)
        let repository = Repository(name: "Fixture", directory: "/fixture")
        store.repositories = [repository]; store.selectedRepositoryID = repository.id
        store.fileTree = true
        store.files = [ChangedFile(path: "existing.ts", worktreeStatus: "M")]
        store.selectedChangeID = FileChange.ID(path: "existing.ts", comparison: .unstaged)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ChangedFilesView(store: store))
        window.contentView = host
        defer { window.close(); try? FileManager.default.removeItem(at: data) }
        func table(in view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(table(in: host)?.numberOfRows, 2)
        store.files.append(ChangedFile(path: "new/nested/staged.ts", indexStatus: "A"))
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
            if table(in: host)?.numberOfRows == 6 { break }
        }
        XCTAssertEqual(table(in: host)?.numberOfRows, 6, "Both parent folders and the newly staged file must be visible")
        XCTAssertEqual(store.selectedFile?.path, "existing.ts", "Staging must not steal the current diff selection")
    }

    func testReviewLoadingKeepsTheRendererAndAppliesItsBackgroundBeforeRendering() async throws {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-surface-test-" + UUID().uuidString)
        let store = WorkspaceStore(dataDirectory: data)
        store.isLoadingReview = true
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ReviewDetail(store: store))
        window.contentView = host
        defer { window.close(); try? FileManager.default.removeItem(at: data) }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let webView = try XCTUnwrap(findWebView(in: host), "Loading must keep the code renderer mounted")
        for _ in 0..<100 {
            if (try? await evaluate("return String(!!window.debrief)", in: webView)) == "true" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let initial = try await evaluate("return getComputedStyle(document.documentElement).backgroundColor + ':' + getComputedStyle(document.body).backgroundColor + ':' + document.querySelectorAll('.cm-editor').length", in: webView)
        XCTAssertEqual(initial, "rgb(25, 53, 73):rgb(25, 53, 73):0", "The page must be themed before it receives its first diff")
        let background = try XCTUnwrap(webView.underPageBackgroundColor.usingColorSpace(.sRGB))
        XCTAssertEqual(background.redComponent, 25.0 / 255, accuracy: 0.001)
        XCTAssertEqual(background.greenComponent, 53.0 / 255, accuracy: 0.001)
        XCTAssertEqual(background.blueComponent, 73.0 / 255, accuracy: 0.001)
        store.theme = .dark
        try await Task.sleep(for: .milliseconds(100))
        let changed = try await evaluate("return getComputedStyle(document.documentElement).backgroundColor + ':' + getComputedStyle(document.body).backgroundColor", in: webView)
        XCTAssertEqual(changed, "rgb(30, 30, 30):rgb(30, 30, 30)", "Theme changes must also apply while no diff is available")
        store.activeReview = ReviewRecord(version: 1, id: "surface", title: "Surface fixture", repository: "/fixture", repositoryName: "Fixture",
            comparison: "combined", baseline: nil, head: nil, createdAt: "2026-01-01T00:00:00Z", fingerprint: "fixture", captureRequestDigest: "fixture",
            files: [], revision: 1, proposals: [], explanations: [], evidence: [], mutations: [])
        store.reviewDocument = DiffDocument(path: "first.ts", original: "before\n", modified: "after\n")
        store.isLoadingReview = false
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(findWebView(in: host) === webView)
        store.activeReview = nil; store.reviewDocument = nil; store.isLoadingReview = true
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(findWebView(in: host) === webView, "Switching repositories must retain the same renderer during loading")
        store.isLoadingReview = false
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(findWebView(in: host) === webView, "A repository without reviews must not tear down the renderer")
    }

    func testChangedFileTreeRemovesTheSelectedRowWhenSwitchingToAnEmptyRepository() async throws {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-row-test-" + UUID().uuidString)
        let store = WorkspaceStore(dataDirectory: data)
        let changed = Repository(name: "Changed", directory: "/changed"), empty = Repository(name: "Empty", directory: "/empty")
        store.repositories = [changed, empty]
        store.selectedRepositoryID = changed.id
        store.fileTree = true
        store.files = [ChangedFile(path: "dictionary/_common.xml", worktreeStatus: "M")]
        store.selectedChangeID = FileChange.ID(path: "dictionary/_common.xml", comparison: .unstaged)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ChangedFilesView(store: store))
        window.contentView = host
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
            if descendants(host).compactMap({ $0 as? NSTableView }).first?.numberOfRows == 3 { break }
        }
        XCTAssertEqual(descendants(host).compactMap { $0 as? NSTableView }.first?.numberOfRows, 3)
        store.selectedRepositoryID = empty.id
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(store.files.isEmpty && store.selectedChangeID == nil)
        XCTAssertEqual(descendants(host).compactMap { $0 as? NSTableView }.first?.numberOfRows, 0)
        let retainedRows = descendants(host).compactMap { $0 as? NSTableRowView }.filter { !$0.isHidden && !$0.visibleRect.isEmpty }
        XCTAssertTrue(retainedRows.isEmpty, "An empty repository must not retain a painted row from the previous tree")
    }

    func testNativePaneRetainsItsWebViewWhenSelectionChanges() async throws {
        let store = WorkspaceStore()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: DiffPane(store: store))
        window.contentView = host
        defer { window.close() }
        for index in 0..<4 {
            store.document = DiffDocument(path: "file\(index).ts", original: "const a = 1;\n", modified: "const a = 2;\n")
            store.unified = index % 2 == 1
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            let webView = try XCTUnwrap(findWebView(in: host))
            XCTAssertGreaterThan(webView.bounds.width, 600)
            XCTAssertGreaterThan(webView.bounds.height, 500)
            if index > 0 {
                let expected = store.unified ? "1" : "2"
                var count = ""
                for _ in 0..<100 {
                    count = try await evaluate("return String(document.querySelectorAll('.cm-editor').length)", in: webView)
                    if count == expected { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertEqual(count, expected)
            }
        }
        let original = (0..<200).map { "const value\($0) = \($0);\n" }.joined()
        store.document = DiffDocument(path: "context.ts", original: original,
                                      modified: original.replacingOccurrences(of: "const value100 = 100;", with: "const value100 = 200;"))
        let webView = try XCTUnwrap(findWebView(in: host))
        for unified in [false, true] {
            store.unified = unified
            for collapsed in [true, false, true] {
                store.collapseUnchanged = collapsed
                var matched = false
                for _ in 0..<40 {
                    try await Task.sleep(for: .milliseconds(50))
                    let result = try await evaluate("return String(document.querySelectorAll('.cm-editor').length) + ':' + String(document.querySelectorAll('.cm-collapsedLines').length > 0)", in: webView)
                    if result == "\(unified ? 1 : 2):\(collapsed)" { matched = true; break }
                }
                XCTAssertTrue(matched, "Native collapse toggle must reach the \(unified ? "unified" : "split") renderer")
            }
        }
    }

    func testBlockNotesAreClickableAndUpdateWithoutReplacingEditor() async throws {
        let probe = NoteProbe()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(probe, name: "bridge")
        configuration.userContentController.addUserScript(WKUserScript(source: "window.requestAnimationFrame = callback => window.setTimeout(() => callback(performance.now()), 16);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700), configuration: configuration)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Resources"))
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        defer { view.stopLoading(); configuration.userContentController.removeScriptMessageHandler(forName: "bridge") }
        for _ in 0..<100 {
            if (try? await evaluate("return String(!!window.debrief)", in: view)) == "true" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        for unified in [false, true] {
            var payload: [String: Any] = ["path": "notes.ts", "original": "const a = 1;\nconst b = 2;\n", "modified": "const a = 1;\nconst b = 3;\n", "unified": unified, "wrap": false, "collapseUnchanged": false, "dark": true, "theme": "cobalt2",
                                         "hints": [["id": "captured-block", "line": 2, "originalLine": 2, "hasExplanation": false]]]
            _ = try await evaluate("window.debrief.render(payload); window.testEditor = document.querySelector('.cm-editor'); return ''", arguments: ["payload": payload], in: view)
            try await Task.sleep(for: .milliseconds(100))
            let missing = try await evaluate("return [...document.querySelectorAll('.cm-blockNote')].map(b => b.textContent).join('')", in: view)
            XCTAssertEqual(missing, unified ? "?" : "??")
            payload["hints"] = [["id": "captured-block", "line": 2, "originalLine": 2, "hasExplanation": true]]
            _ = try await evaluate("window.debrief.render(payload); return ''", arguments: ["payload": payload], in: view)
            try await Task.sleep(for: .milliseconds(100))
            let present = try await evaluate("document.querySelector('.cm-blockNote').click(); return String(window.testEditor === document.querySelector('.cm-editor')) + ':' + [...document.querySelectorAll('.cm-blockNote')].map(b => b.textContent).join('')", in: view)
            XCTAssertEqual(present, unified ? "true:i" : "true:ii")
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(probe.blockID, "captured-block")
            let clickedAnchor = try XCTUnwrap(probe.anchor)
            XCTAssertGreaterThan(clickedAnchor.width, 0)
            XCTAssertGreaterThan(clickedAnchor.height, 0)
            XCTAssertGreaterThanOrEqual(clickedAnchor.minX, 0)
            XCTAssertLessThan(clickedAnchor.maxX, view.bounds.width)
            probe.hoverID = nil
            _ = try await evaluate("document.querySelector('.cm-blockNote').dispatchEvent(new Event('pointerenter')); return ''", in: view)
            for _ in 0..<40 {
                if probe.hoverID != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(probe.hoverID, "captured-block", "Hover must open the same explanation as a click")
            _ = try await evaluate("document.querySelector('.cm-blockNote').dispatchEvent(new Event('pointerleave')); return ''", in: view)
        }
    }

    func testGalleryAndProgressiveAnnotationsRetainTheDiffAndBothScrollPositions() async throws {
        let fixture = try await Fixture()
        let original = (0..<500).map { "const value\($0) = \($0); // " + String(repeating: "context ", count: 60) + "\n" }.joined()
        try fixture.write("file.ts", original); try await fixture.commit()
        try fixture.write("file.ts", original.replacingOccurrences(of: "value300 = 300", with: "value300 = 600"))
        let store = WorkspaceStore(dataDirectory: fixture.root.appendingPathComponent("Data"))
        try await store.openPath(fixture.workspace.path)
        let review = try await store.reviewLibrary.capture(repository: fixture.repository(), comparison: .combined, baseline: nil, title: "Scroll fixture", paths: nil, mutationID: UUID().uuidString)
        try await store.showReview(review.id)
        store.collapseUnchanged = false
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ReviewDetail(store: store))
        window.contentView = host
        defer { store.reviewTab = "diff"; window.close() }
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        let webView = try XCTUnwrap(findWebView(in: host))
        for _ in 0..<100 {
            if (try? await evaluate("return String(document.querySelectorAll('.cm-scroller').length)", in: webView)) == "2" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        _ = try await evaluate("const [left, right] = document.querySelectorAll('.cm-scroller'); left.scrollTop = 180; left.scrollLeft = 140; left.dispatchEvent(new Event('scroll')); right.dispatchEvent(new WheelEvent('wheel', {altKey: true})); right.scrollLeft = 320; right.dispatchEvent(new Event('scroll')); return ''", in: webView)
        try await Task.sleep(for: .milliseconds(100))
        let snapshot = try await evaluate("return JSON.stringify([...document.querySelectorAll('.cm-scroller')].map(s => [s.scrollTop, s.scrollLeft]))", in: webView)
        XCTAssertNotEqual(snapshot, "[[0,0],[0,0]]")
        store.reviewTab = "screenshots"
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(findWebView(in: host) === webView, "Opening the gallery must leave the diff mounted underneath")
        store.reviewTab = "diff"
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(findWebView(in: host) === webView)
        let restored = try await evaluate("return JSON.stringify([...document.querySelectorAll('.cm-scroller')].map(s => [s.scrollTop, s.scrollLeft]))", in: webView)
        XCTAssertEqual(restored, snapshot, "Closing screenshots must preserve each pane's exact X/Y offset")
        let blocks = review.files.flatMap(\.blocks)
        var published = try await store.reviewLibrary.submit(ReviewSubmission(version: 1, reviewID: review.id, expectedRevision: review.revision, mutationID: UUID().uuidString,
            proposals: [ProposedCommit(id: "known-plan", message: "fix: update the displayed value", purpose: "Publish the known plan before notes.", blockIDs: blocks.map(\.id), dependsOn: [])], explanations: [], merge: true))
        await store.reviewChanged(published)
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(findWebView(in: host) === webView)
        let afterProposals = try await evaluate("return JSON.stringify([...document.querySelectorAll('.cm-scroller')].map(s => [s.scrollTop, s.scrollLeft]))", in: webView)
        XCTAssertEqual(afterProposals, snapshot, "Publishing proposals must not reset the full captured diff")
        published = try await store.reviewLibrary.submit(ReviewSubmission(version: 1, reviewID: review.id, expectedRevision: published.revision, mutationID: UUID().uuidString,
            proposals: [], explanations: blocks.map { BlockExplanation(blockID: $0.id, kind: "bug", what: "Update the value.", why: "Correct its initial state.") }, merge: true))
        await store.reviewChanged(published)
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(findWebView(in: host) === webView)
        let afterNotes = try await evaluate("return JSON.stringify([...document.querySelectorAll('.cm-scroller')].map(s => [s.scrollTop, s.scrollLeft]))", in: webView)
        XCTAssertEqual(afterNotes, snapshot, "Arriving notes must preserve each pane's exact X/Y offset")
    }

    func testViewportCommentsFollowScrollingAndProgrammaticNavigation() async throws {
        let probe = NoteProbe()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(probe, name: "bridge")
        configuration.userContentController.addUserScript(WKUserScript(source: "window.requestAnimationFrame = callback => window.setTimeout(() => callback(performance.now()), 16);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700), configuration: configuration)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Resources"))
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        defer { view.stopLoading(); configuration.userContentController.removeScriptMessageHandler(forName: "bridge") }
        for _ in 0..<100 {
            if (try? await evaluate("return String(!!window.debrief)", in: view)) == "true" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let original = (1...500).map { "const value\($0) = \($0);\n" }.joined()
        let modified = original.replacingOccurrences(of: "value2 = 2", with: "value2 = 3").replacingOccurrences(of: "value480 = 480", with: "value480 = 481")
        for unified in [false, true] {
            for collapsed in [false, true] {
                probe.visibleBlockID = nil
                let payload: [String: Any] = ["path": "viewport-\(unified)-\(collapsed).ts", "original": original, "modified": modified,
                    "unified": unified, "wrap": false, "collapseUnchanged": collapsed, "dark": true, "theme": "cobalt2",
                    "hints": [["id": "first", "line": 2, "endLine": 2, "originalLine": 2, "hasExplanation": true],
                              ["id": "last", "line": 480, "endLine": 480, "originalLine": 480, "hasExplanation": true]]]
                _ = try await evaluate("window.debrief.render(payload); return ''", arguments: ["payload": payload], in: view)
                for _ in 0..<40 {
                    if probe.visibleBlockID != nil { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertEqual(probe.visibleBlockID, "first")
                _ = try await evaluate("window.debrief.revealLine(480); return ''", in: view)
                for _ in 0..<40 {
                    if probe.visibleBlockID == "last" { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertEqual(probe.visibleBlockID, "last", "Next-comment navigation must update the panel after scrolling the diff")
                _ = try await evaluate("const scroller = [...document.querySelectorAll('.cm-scroller')].at(-1); scroller.scrollTop = 0; scroller.dispatchEvent(new Event('scroll')); return ''", in: view)
                for _ in 0..<40 {
                    if probe.visibleBlockID == "first" { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertEqual(probe.visibleBlockID, "first", "Manual scrolling must restore the corresponding comment")
            }
        }
    }

    private func findWebView(in view: NSView) -> WKWebView? {
        if let view = view as? WKWebView { return view }
        return view.subviews.lazy.compactMap { self.findWebView(in: $0) }.first
    }

    func testSwitchingFilesAndLayoutsKeepsTheEditorMounted() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700), configuration: configuration)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Resources"))
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        var ready = false
        for _ in 0..<100 {
            if (try? await evaluate("return String(!!window.debrief)", in: view)) == "true" { ready = true; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(ready, "Bundled renderer must initialize in WebKit")
        guard ready else { return }
        for (index, unified) in [false, true, true, false, false].enumerated() {
            let payload: [String: Any] = ["path": "file\(index).ts", "original": "const a = 1;\n", "modified": "const a = 2;\n", "unified": unified, "wrap": false, "collapseUnchanged": true, "dark": true, "theme": "dark"]
            let result = try await evaluate("window.debrief.render(payload); return String(document.querySelectorAll('.cm-editor').length)", arguments: ["payload": payload], in: view)
            XCTAssertEqual(result, unified ? "1" : "2", "Editor must survive render \(index)")
        }
        let comment = String(repeating: "unchanged ", count: 20)
        let original = (0..<1500).map { "const value\($0) = \($0); // \(comment)\n" }.joined()
        let modified = original.replacingOccurrences(of: "const value10 = 10;", with: "const value10 = 20;")
            .replacingOccurrences(of: "const value1400 = 1400;", with: "const value1400 = 2400;")
        for unified in [false, true] {
            var payload: [String: Any] = ["path": "large.ts", "original": original, "modified": modified, "unified": unified, "wrap": false, "collapseUnchanged": true, "dark": true, "theme": "dark"]
            let chunks = try await evaluate("window.debrief.render(payload); window.testEditor = document.querySelector('.cm-editor'); return String(document.querySelectorAll('.cm-collapsedLines').length)", arguments: ["payload": payload], in: view)
            XCTAssertNotEqual(chunks, "0", "Distant changes must retain collapsed, unchanged regions")
            for collapsed in [false, true, false, true] {
                payload["collapseUnchanged"] = collapsed
                let result = try await evaluate("window.debrief.render(payload); return String(document.querySelectorAll('.cm-collapsedLines').length > 0) + ':' + String(window.testEditor === document.querySelector('.cm-editor'))", arguments: ["payload": payload], in: view)
                XCTAssertEqual(result, "\(collapsed):true", "Collapse toggles must preserve the existing editor")
                if !collapsed {
                    try await Task.sleep(for: .milliseconds(50))
                    let visibleScrollbars = try await evaluate("const metrics = [...document.querySelectorAll('.cm-scroller')].map(element => ({width: element.offsetWidth, clientWidth: element.clientWidth, scrollWidth: element.scrollWidth, height: element.offsetHeight, clientHeight: element.clientHeight, scrollHeight: element.scrollHeight})); return String(metrics.every(m => m.scrollHeight > m.clientHeight && m.scrollWidth > m.clientWidth && m.width - m.clientWidth >= 10 && m.height - m.clientHeight >= 10)) + ':' + JSON.stringify(metrics)", in: view)
                    XCTAssertTrue(visibleScrollbars.hasPrefix("true:"), "Overflowing comparisons must reserve visible, draggable scrollbars on both axes: \(visibleScrollbars)")
                    if !unified {
                        let synchronized = try await evaluate("const [left, right] = document.querySelectorAll('.cm-scroller'); left.scrollTop = 240; left.dispatchEvent(new Event('scroll')); return String(left.clientHeight < 700 && left.scrollTop > 0 && left.scrollTop === right.scrollTop)", in: view)
                        XCTAssertEqual(synchronized, "true", "Split panes must stay bounded and scroll vertically together")
                        let horizontal = try await evaluate("const [left, right] = document.querySelectorAll('.cm-scroller'); left.scrollLeft = 120; left.dispatchEvent(new Event('scroll')); return String(left.scrollLeft === 120 && right.scrollLeft === 120)", in: view)
                        XCTAssertEqual(horizontal, "true", "Horizontal scrolling should compare the same columns by default")
                        let independent = try await evaluate("const [left, right] = document.querySelectorAll('.cm-scroller'); left.dispatchEvent(new WheelEvent('wheel', {altKey: true})); left.scrollLeft = 280; left.scrollTop = 320; left.dispatchEvent(new Event('scroll')); const result = String(left.scrollLeft === 280 && right.scrollLeft === 120 && left.scrollTop === right.scrollTop); left.dispatchEvent(new WheelEvent('wheel', {altKey: false})); return result", in: view)
                        XCTAssertEqual(independent, "true", "Option-scroll should move one pane horizontally while preserving vertical sync")
                    }
                }
            }
            let expanded = try await evaluate("const before = document.querySelectorAll('.cm-collapsedLines').length; document.querySelector('.cm-collapsedLines').click(); return String(document.querySelectorAll('.cm-collapsedLines').length < before)", in: view)
            XCTAssertEqual(expanded, "true", "Individual unchanged regions must still expand on click")
        }
        let asymmetric: [String: Any] = ["path": "widths.ts", "original": "const value = 1; // " + String(repeating: "left ", count: 100),
                                          "modified": "const value = 2; // " + String(repeating: "right ", count: 300), "unified": false, "wrap": false, "collapseUnchanged": false, "dark": true, "theme": "dark"]
        _ = try await evaluate("window.debrief.render(payload); return ''", arguments: ["payload": asymmetric], in: view)
        try await Task.sleep(for: .milliseconds(100))
        let clamped = try await evaluate("const [left, right] = document.querySelectorAll('.cm-scroller'); window.expectedHorizontal = right.scrollWidth - right.clientWidth; right.scrollLeft = window.expectedHorizontal; right.dispatchEvent(new Event('scroll')); return String(left.scrollLeft < right.scrollLeft)", in: view)
        XCTAssertEqual(clamped, "true")
        try await Task.sleep(for: .milliseconds(100))
        let stable = try await evaluate("return String(document.querySelectorAll('.cm-scroller')[1].scrollLeft === window.expectedHorizontal)", in: view)
        XCTAssertEqual(stable, "true", "The shorter pane must not snap the longer pane back to its own horizontal limit")
        view.stopLoading()
    }

    func testThemesAndDocumentReplacementKeepCorrectContent() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700), configuration: configuration)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Resources"))
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        defer { view.stopLoading() }
        for _ in 0..<100 {
            if (try? await evaluate("return String(!!window.debrief)", in: view)) == "true" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        for unified in [false, true] {
            var payload: [String: Any] = ["path": "first.ts", "original": "const oldValue = 1;\n", "modified": "const freshValue = 2;\n", "unified": unified, "wrap": false, "collapseUnchanged": true, "dark": true, "theme": "cobalt2"]
            _ = try await evaluate("window.debrief.render(payload); window.testEditor = document.querySelector('.cm-editor'); return ''", arguments: ["payload": payload], in: view)
            let appearances = [("cobalt2", "rgb(25, 53, 73)"), ("light", "rgb(255, 255, 255)"), ("dark", "rgb(30, 30, 30)"), ("cobalt2", "rgb(25, 53, 73)")]
            for (theme, background) in appearances {
                payload["theme"] = theme
                let actual = try await evaluate("window.debrief.render(payload); return getComputedStyle(document.querySelector('.cm-editor')).backgroundColor + ':' + String(window.testEditor === document.querySelector('.cm-editor'))", arguments: ["payload": payload], in: view)
                XCTAssertEqual(actual, background + ":true")
                let pageBackground = try await evaluate("return getComputedStyle(document.documentElement).backgroundColor + ':' + getComputedStyle(document.body).backgroundColor", in: view)
                XCTAssertEqual(pageBackground, background + ":" + background)
            }
            try await Task.sleep(for: .milliseconds(100))
            let keyword = try await evaluate("return [...document.querySelectorAll('.cm-content span')].filter(e => e.textContent === 'const').map(e => getComputedStyle(e).color).join(',')", in: view)
            XCTAssertTrue(keyword.contains("rgb(255, 198, 0)"), "Cobalt2 TypeScript keywords must be highlighted")
            for (original, modified) in [("let secondOld = 3;\n", "let secondNew = 4;\n"), ("", "let addedOnly = 5;\n"), ("let removedOnly = 6;\n", ""), ("let same = 7;\n", "let same = 7;\n")] {
                payload["path"] = "second.ts"
                payload["original"] = original
                payload["modified"] = modified
                let actual = try await evaluate("window.debrief.render(payload); return String(window.testEditor === document.querySelector('.cm-editor')) + ':' + document.querySelector('#diff').textContent", arguments: ["payload": payload], in: view)
                XCTAssertFalse(actual.contains("freshValue"), "Previous files must not remain after switching files")
                XCTAssertFalse(actual.contains("oldValue"))
                for text in [original, modified] where !text.isEmpty {
                    XCTAssertTrue(actual.contains(text.trimmingCharacters(in: .newlines)), "Both versions must remain visible: \(actual)")
                }
            }
        }
    }

    func testWideScrollbarOverviewTracksChangesAndSupportsNavigation() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // Offscreen WebKit pauses animation frames; keep the test's layout clock running while the Mac is locked.
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.requestAnimationFrame = callback => window.setTimeout(() => callback(performance.now()), 16); window.cancelAnimationFrame = id => window.clearTimeout(id);",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700), configuration: configuration)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Resources"))
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        defer { view.stopLoading() }
        for _ in 0..<100 {
            if (try? await evaluate("return String(!!window.debrief)", in: view)) == "true" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let original = (0..<1800).map { "const value\($0) = \($0);\n" }.joined()
        let modified = original.replacingOccurrences(of: "const value200 = 200;\n", with: "const added = 1;\nconst value200 = 200;\n")
            .replacingOccurrences(of: "const value600 = 600;\n", with: "")
            .replacingOccurrences(of: "const value1400 = 1400;", with: "const value1400 = 2400;")
        for unified in [false, true] {
            var payload: [String: Any] = ["path": "overview.ts", "original": original, "modified": modified,
                                         "unified": unified, "wrap": false, "collapseUnchanged": false, "dark": true, "theme": "cobalt2"]
            _ = try await evaluate("window.debrief.render(payload); return ''", arguments: ["payload": payload], in: view)
            try await Task.sleep(for: .milliseconds(150))
            let metrics = try await evaluate("const rails = [...document.querySelectorAll('.cm-changeOverview')]; return String(rails.length) + ':' + String(rails.every(rail => rail.clientWidth === 8 && rail.clientHeight > 500 && rail.getAttribute('aria-label').startsWith('3 changed blocks'))) + ':' + String([...document.querySelectorAll('.cm-scroller')].every(s => s.offsetWidth - s.clientWidth >= 18))", in: view)
            XCTAssertEqual(metrics, "\(unified ? 1 : 2):true:true", "Each editor needs a wide scrollbar and an aligned three-change overview")
            let colors = try await evaluate("const canvas = document.querySelector('.cm-changeOverview canvas'); const data = canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height).data; const colors = new Set(); for (let i = 0; i < data.length; i += 4) if (data[i+3] === 255) colors.add(`${data[i]},${data[i+1]},${data[i+2]}`); return ['58,217,0','238,58,67','0,136,255'].map(c => colors.has(c)).join(':')", in: view)
            XCTAssertEqual(colors, "true:true:true", "The overview must paint additions, deletions, and modifications")
            _ = try await evaluate("const rail = document.querySelector('.cm-changeOverview'); rail.dispatchEvent(new KeyboardEvent('keydown', {key:'End', bubbles:true})); return ''", in: view)
            try await Task.sleep(for: .milliseconds(100))
            let atEnd = try await evaluate("const rail = document.querySelector('.cm-changeOverview'); const scroller = document.getElementById(rail.getAttribute('aria-controls')); return String(scroller.scrollTop > 0 && Math.abs(scroller.scrollTop - Number(rail.getAttribute('aria-valuemax'))) <= 1)", in: view)
            XCTAssertEqual(atEnd, "true", "Overview keyboard navigation must reach the end of the file")
            _ = try await evaluate("const rail = document.querySelector('.cm-changeOverview'); const canvas = rail.querySelector('canvas'); const pixels = canvas.getContext('2d').getImageData(0,0,canvas.width,canvas.height).data; let row = 0; for (let y=0; y<canvas.height; y++) { const i=(y*canvas.width+Math.floor(canvas.width/2))*4; if (pixels[i]===238 && pixels[i+1]===58 && pixels[i+2]===67) {row=y; break;} } const rect=rail.getBoundingClientRect(); rail.dispatchEvent(new PointerEvent('pointerdown', {button:0,clientX:rect.left+4,clientY:rect.top+(row+1)/canvas.height*rect.height,bubbles:true})); return ''", in: view)
            try await Task.sleep(for: .milliseconds(100))
            let jumped = try await evaluate("const s=document.querySelector('.cm-scroller'); return String(s.scrollTop > 0 && s.scrollTop < (s.scrollHeight-s.clientHeight)*0.6)", in: view)
            XCTAssertEqual(jumped, "true", "Clicking the deletion marker must jump back from the end to that change")
            for collapsed in [true, false] {
                payload["collapseUnchanged"] = collapsed
                payload["wrap"] = collapsed
                payload["theme"] = collapsed ? "light" : "cobalt2"
                _ = try await evaluate("window.debrief.render(payload); return ''", arguments: ["payload": payload], in: view)
                try await Task.sleep(for: .milliseconds(100))
                let aligned = try await evaluate("return String([...document.querySelectorAll('.cm-changeOverview')].every(rail => { const s=document.getElementById(rail.getAttribute('aria-controls')); return rail.clientHeight===s.clientHeight && Math.abs(rail.getBoundingClientRect().top-s.getBoundingClientRect().top)<1 && rail.getAttribute('aria-label').startsWith('3 changed blocks'); }))", in: view)
                XCTAssertEqual(aligned, "true", "The overview must stay aligned after theme, wrapping, and collapse changes")
                let markerColor = try await evaluate("return getComputedStyle(document.querySelector('.cm-editor')).getPropertyValue('--repo-overview-added').trim()", in: view)
                XCTAssertEqual(markerColor, collapsed ? "#287b30" : "#3ad900")
            }
            payload["modified"] = original
            _ = try await evaluate("window.debrief.render(payload); return ''", arguments: ["payload": payload], in: view)
            try await Task.sleep(for: .milliseconds(100))
            let cleared = try await evaluate("return String([...document.querySelectorAll('.cm-changeOverview')].every(rail => rail.getAttribute('aria-label').startsWith('0 changed blocks') && !rail.querySelector('canvas').getContext('2d').getImageData(0,0,rail.querySelector('canvas').width,rail.querySelector('canvas').height).data.some(value => value !== 0)))", in: view)
            XCTAssertEqual(cleared, "true", "Switching to identical versions must clear all overview markers")
        }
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

@MainActor private final class NoteProbe: NSObject, WKScriptMessageHandler {
    var blockID: String?
    var anchor: CGRect?
    var hoverID: String?
    var visibleBlockID: String?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        if type == "viewportBlock" { visibleBlockID = body["blockID"] as? String }
        if type == "blockHover" { hoverID = body["blockID"] as? String }
        if type == "block" {
            blockID = body["blockID"] as? String
            if let value = body["anchor"] as? [String: Double], let x = value["x"], let y = value["y"],
               let width = value["width"], let height = value["height"] {
                anchor = CGRect(x: x, y: y, width: width, height: height)
            }
        }
    }
}
