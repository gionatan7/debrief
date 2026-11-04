import SwiftUI

struct RepositoryBrowser: View {
    @Bindable var store: WorkspaceStore
    @State private var filter = ""
    @State private var groupName = ""
    @State private var editingGroupID: String?
    @State private var editingGroup = false
    @State private var editingProject: RepositoryCatalogEntry?
    @State private var removingProject: RepositoryCatalogEntry?
    @State private var projectActionError: String?
    @State private var collapsedRepositories: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter repositories", text: $filter).textFieldStyle(.plain)
                Menu {
                    Picker("Sort repositories", selection: Binding(get: { store.projectOrganization.sorting }, set: store.setProjectSorting)) {
                        Text("Manual").tag("manual")
                        Text("Name").tag("name")
                        Text("Recent activity").tag("recent")
                    }
                    Toggle("Group repositories", isOn: Binding(get: { store.projectOrganization.grouped }, set: store.setProjectsGrouped))
                    Divider()
                    Button("New group…") { editingGroupID = nil; groupName = ""; editingGroup = true }
                } label: {
                    ZStack {
                        Image(systemName: "line.3.horizontal.decrease").opacity(store.isLoadingProjectActivity ? 0 : 1)
                        if store.isLoadingProjectActivity { ProgressView().controlSize(.mini) }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Repository sorting and groups")
            }.padding(.horizontal, 16).frame(height: 42)
            Divider()
            List {
                if store.projectOrganization.grouped {
                    ForEach(store.projectOrganization.groups) { group in
                        DisclosureGroup {
                            projectRows(groupID: group.id)
                        } label: {
                            Label(group.name, systemImage: "folder").font(.system(size: 12, weight: .semibold))
                        }
                        .contextMenu {
                            Button("Rename group…") { editingGroupID = group.id; groupName = group.name; editingGroup = true }
                            Button("Remove group") { store.removeProjectGroup(group.id) }
                        }
                    }
                    if !store.projectOrganization.groups.isEmpty {
                        Section("Ungrouped") { projectRows(groupID: nil) }
                    } else { projectRows(groupID: nil) }
                } else { projectRows(groupID: nil) }
            }
            .listStyle(.sidebar).scrollContentBackground(.hidden).scrollIndicators(.visible)
            .overlay {
                if store.isLoadingProjects { ProgressView().controlSize(.small) }
                else if store.repositoryCatalog.isEmpty { Text("Open a repository").foregroundStyle(.secondary) }
            }
        }
        .alert(editingGroupID == nil ? "New group" : "Rename group", isPresented: $editingGroup) {
            TextField("Group name", text: $groupName)
            Button("Save") { store.saveProjectGroup(id: editingGroupID, name: groupName) }
                .disabled(groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { }
        }
        .sheet(item: $editingProject) { RepositoryEditor(store: store, project: $0) }
        .confirmationDialog("Remove \(removingProject?.name ?? "repository") from Debrief?", isPresented: Binding(get: { removingProject != nil }, set: { if !$0 { removingProject = nil } }), titleVisibility: .visible) {
            if let project = removingProject {
                Button("Remove Repository", role: .destructive) {
                    Task { do { try await store.removeCatalogRepository(project.id) } catch { projectActionError = error.localizedDescription } }
                }
            }
            Button("Cancel", role: .cancel) { removingProject = nil }
        } message: { Text("The folder and saved reviews are kept.") }
        .alert("Couldn’t update repository", isPresented: Binding(get: { projectActionError != nil }, set: { if !$0 { projectActionError = nil } })) {
            Button("OK") { projectActionError = nil }
        } message: { Text(projectActionError ?? "") }
        .task { await store.refreshRepositoryCatalog(); await store.refreshProjectActivity() }
    }

    private func projectRows(groupID: String?) -> some View {
        let members = store.organizedRepositoryCatalog(groupID: groupID).filter { entry in
            filter.isEmpty || entry.name.localizedStandardContains(filter) || entry.worktrees.contains { $0.directory.localizedStandardContains(filter) || $0.branch.localizedStandardContains(filter) }
        }
        return ForEach(members) { entry in
            Group {
                if entry.worktrees.count > 1 {
                    DisclosureGroup(isExpanded: Binding(get: { !collapsedRepositories.contains(entry.id) }, set: { value in
                        if value { collapsedRepositories.remove(entry.id) } else { collapsedRepositories.insert(entry.id) }
                    })) {
                        let labels = DirectoryNames.labels(for: entry.worktrees.map(\.directory))
                        ForEach(store.recentWorktrees(in: entry)) { tree in
                            worktreeRow(tree, title: labels[tree.directory] ?? tree.directory)
                                .contextMenu {
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: tree.directory)]) }
                                    Button("Copy path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(tree.directory, forType: .string) }
                                }
                        }
                    } label: {
                        Label(entry.name, systemImage: "shippingbox")
                            .font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.tail)
                    }
                } else if let tree = entry.worktrees.first {
                    worktreeRow(tree, title: entry.name)
                }
            }
            .contextMenu {
                Button("Open") { Task { try? await store.selectCatalogRepository(entry.id) } }
                Button("Edit Repository…") { editingProject = entry }
                Button("Show in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: entry.directory) }
                Button("Copy path") {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(entry.directory, forType: .string)
                }
                Divider()
                Menu("Group") {
                    Button("Ungrouped") { store.assignProject(entry.directory, groupID: nil) }
                    ForEach(store.projectOrganization.groups) { group in
                        Button(group.name) { store.assignProject(entry.directory, groupID: group.id) }
                    }
                }
                if store.projectOrganization.sorting == "manual", let index = members.firstIndex(where: { $0.id == entry.id }) {
                    let registrations = members.compactMap { item in store.projects.first { $0.id == item.registrationID } }
                    Button("Move up") { store.moveProjects(registrations, from: IndexSet(integer: index), to: index - 1) }.disabled(index == 0)
                    Button("Move down") { store.moveProjects(registrations, from: IndexSet(integer: index), to: index + 2) }.disabled(index + 1 == members.count)
                }
                Divider()
                Button("Remove Repository…", role: .destructive) { removingProject = entry }
            }
        }.onMove { offsets, destination in
            if filter.isEmpty {
                store.moveProjects(members.compactMap { item in store.projects.first { $0.id == item.registrationID } }, from: offsets, to: destination)
            }
        }
    }

    private func worktreeRow(_ tree: RepositoryWorktree, title: String) -> some View {
        Button { Task { do { try await store.selectWorktree(tree.id) } catch { projectActionError = error.localizedDescription } } } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                Text(title).lineLimit(1).truncationMode(.tail).layoutPriority(1)
                Spacer(minLength: 0)
                Text(tree.branch.isEmpty ? "detached" : tree.branch).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                if store.selectedRepositoryID == tree.id { Image(systemName: "checkmark").foregroundStyle(.secondary) }
            }.font(.system(size: 13)).padding(.vertical, 5).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(tree.directory)
        .accessibilityIdentifier("open-worktree-\(tree.id)")
    }
}

private struct RepositoryEditor: View {
    let store: WorkspaceStore
    let project: RepositoryCatalogEntry
    @Environment(\.dismiss) private var dismiss
    @State private var directory: String
    @State private var saving = false
    @State private var saveError: String?

    init(store: WorkspaceStore, project: RepositoryCatalogEntry) {
        self.store = store
        self.project = project
        // The sheet owns a one-time draft; cancellation leaves the catalog untouched.
        _directory = State(initialValue: project.directory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Repository").font(.headline)
            Form {
                HStack {
                    TextField("Repository location", text: $directory)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.directoryURL = URL(fileURLWithPath: directory)
                        if panel.runModal() == .OK, let url = panel.url { directory = url.path }
                    }
                }
            }
            if let saveError { Text(saveError).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") {
                    saving = true
                    Task {
                        do { try await store.updateProject(project.registrationID, name: project.name, directory: directory); await store.refreshRepositoryCatalog(force: true); dismiss() }
                        catch { saveError = error.localizedDescription; saving = false }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(directory.isEmpty)
            }
        }.padding(20).frame(width: 520).disabled(saving)
    }
}
