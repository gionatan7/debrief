// A native, single-window home for reviewing local repository changes.
import SwiftUI
import AppKit
import OSLog

@MainActor final class DebriefAppDelegate: NSObject, NSApplicationDelegate {
    let store: WorkspaceStore
    private let control: AppControl
    private static let logger = Logger(subsystem: "dev.gionatan.debrief", category: "lifecycle")

    override init() {
        let store = WorkspaceStore()
        self.store = store
        control = AppControl(store: store)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.logger.notice("Application launched")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        Self.logger.notice("Last window closed; keeping application and CLI available")
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let present = store.presentMainWindow else { return true }
        present()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.logger.notice("Application terminating normally")
    }

    // AppKit delivers external URLs to the existing singleton window, including cold launches.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { store.receiveDeepLink(url) }
        store.presentMainWindow?()
        application.activate()
    }
}

@main
struct DebriefApp: App {
    @NSApplicationDelegateAdaptor(DebriefAppDelegate.self) private var delegate

    var body: some Scene {
        let store = delegate.store
        Window("Debrief", id: "main") {
            WorkspaceView(store: store)
                .frame(minWidth: 1040, minHeight: 620)
                .modifier(MainWindowPresentation(store: store))
        }
        .defaultSize(width: 1450, height: 880)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Browse Repositories") { store.showProjects() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Open Repository…") { store.openFolder() }
                    .keyboardShortcut("o")
                Button("Reload Repositories") { Task { await store.loadProjects(); await store.selectProject(store.selectedProjectID) } }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            CommandGroup(after: .newItem) {
                Divider()
                Button(store.undoDiscardTitle) { Task { await store.undoFileDiscard() } }
                    .disabled(!store.canUndoDiscard)
            }
            CommandMenu("Review") {
                Button("Refresh Changes") { Task { await store.refresh() } }
                    .keyboardShortcut("r")
                Toggle("Collapse Unchanged Regions", isOn: Binding(get: { store.collapseUnchanged }, set: { store.collapseUnchanged = $0 }))
                Divider()
                Button("Next Change") { store.navigate(1) }
                    .keyboardShortcut(.downArrow, modifiers: .option)
                Button("Previous Change") { store.navigate(-1) }
                    .keyboardShortcut(.upArrow, modifiers: .option)
                Divider()
                Button("Reveal in Finder") { store.revealFile() }
                    .disabled(store.selectedFile == nil)
            }
        }
        Settings { DebriefSettings(store: store) }
    }
}

private struct MainWindowPresentation: ViewModifier {
    let store: WorkspaceStore
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            let open = openWindow
            store.presentMainWindow = {
                open(id: "main")
                NSApplication.shared.activate()
            }
        }
    }
}
