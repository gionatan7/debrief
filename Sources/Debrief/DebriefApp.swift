// A native, single-window home for reviewing local repository changes.
import SwiftUI
import AppKit
import DebriefControl

@MainActor final class DebriefAppDelegate: NSObject, NSApplicationDelegate {
    let store: WorkspaceStore
    let updates = AppUpdates()
    private let control: AppControl

    private var windowFocusObserver: NSObjectProtocol?

    override init() {
        let modified = Bundle.main.executableURL.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        DiagnosticLog.shared.beginSession(fields: ["version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
                                                  "binaryModifiedAt": modified.map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"])
        let store = WorkspaceStore()
        self.store = store
        control = AppControl(store: store)
        super.init()
        windowFocusObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak store] _ in
            Task { @MainActor [weak store] in store?.handleApplicationDidBecomeActive() }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        updates.start()
        DiagnosticLog.shared.event("app.ready")
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        store.handleApplicationDidBecomeActive()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        DiagnosticLog.shared.event("window.last_closed")
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let present = store.presentMainWindow else { return true }
        present()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        DiagnosticLog.shared.endSession()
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
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { delegate.updates.check() }
                    .disabled(!delegate.updates.canCheck)
            }
            CommandGroup(replacing: .newItem) {
                Button("Browse Repositories") { store.showProjects() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Add Repository…") { store.addRepository() }
                    .keyboardShortcut("o")
                Button("Open Pull Request…") { store.showingPullRequest = true }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Reload Repositories") { Task { await store.reloadRepositories() } }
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
        Settings { DebriefSettings(store: store, updates: delegate.updates) }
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
