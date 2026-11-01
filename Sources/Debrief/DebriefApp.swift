// A native, single-window home for reviewing local repository changes.
import SwiftUI

@main
struct DebriefApp: App {
    @State private var store: WorkspaceStore
    private let control: AppControl

    init() {
        let store = WorkspaceStore()
        _store = State(initialValue: store)
        control = AppControl(store: store)
    }

    var body: some Scene {
        Window("Debrief", id: "main") {
            WorkspaceView(store: store)
                .frame(minWidth: 1040, minHeight: 620)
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
                Toggle("Collapse Unchanged Regions", isOn: $store.collapseUnchanged)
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
