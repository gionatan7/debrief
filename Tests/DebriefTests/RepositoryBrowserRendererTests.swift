import SwiftUI
import XCTest
@testable import Debrief

@MainActor final class RepositoryBrowserRendererTests: XCTestCase {
    func testRepositoryNavigationPreservesListScrollPosition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-browser-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(dataDirectory: root)
        store.ready = true
        store.projectOrganization.grouped = false
        store.repositoryCatalog = (1...60).map { number in
            let name = String(format: "Repository %02d", number)
            let path = root.appendingPathComponent(name).path
            return RepositoryCatalogEntry(id: path, name: name, directory: path,
                                          worktrees: [RepositoryWorktree(directory: path, branch: "main")], registrationID: path)
        }
        store.projects = store.repositoryCatalog.map { WorkspaceProject(id: $0.id, name: $0.name, directory: $0.directory) }
        store.selectedProjectID = store.projects[20].id

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkspaceView(store: store))
        window.contentView = host
        defer { window.close() }

        func repositoryTable(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, table.numberOfRows == 60 { return table }
            return view.subviews.lazy.compactMap { repositoryTable(in: $0) }.first
        }
        func settle() async throws {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            if repositoryTable(in: host) != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let scroll = try XCTUnwrap(repositoryTable(in: host)?.enclosingScrollView)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 417.5))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        let originalOffset = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(originalOffset, 300)

        for _ in 0..<3 {
            store.browsingProjects = false
            try await settle()
            store.browsingProjects = true
            try await settle()
            let returnedScroll = try XCTUnwrap(repositoryTable(in: host)?.enclosingScrollView)
            XCTAssertEqual(returnedScroll.contentView.bounds.minY, originalOffset, accuracy: 0.5,
                           "Returning from a repository must preserve the list's exact scroll position")
        }
    }
}
