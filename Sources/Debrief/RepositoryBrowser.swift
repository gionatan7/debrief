import SwiftUI

struct RepositoryBrowser: View {
    @Bindable var store: WorkspaceStore
    @Environment(\.reviewPalette) private var palette
    @State private var filter = ""
    @State private var groupName = ""
    @State private var editingGroupID: String?
    @State private var editingGroup = false
    @State private var editingProject: RepositoryCatalogEntry?
    @State private var removingProject: RepositoryCatalogEntry?
    @State private var projectActionError: String?
    @State private var collapsedRepositories: Set<String> = []
    @State private var collapsedGroups: Set<String> = []

    private var collapsibleRepositoryIDs: Set<String> {
        Set(store.repositoryCatalog.filter { $0.worktrees.count > 1 && matchesFilter($0) }.map(\.id))
    }

    private var collapsibleGroupIDs: Set<String> {
        store.projectOrganization.grouped ? Set(store.projectOrganization.groups.map(\.id)) : []
    }

    private var allCollapsed: Bool {
        guard collapsibleGroupIDs.isSubset(of: collapsedGroups) else { return false }
        // Worktrees inside closed groups do not change the visible expand/collapse action.
        return store.organizedRepositoryCatalog(groupID: nil)
            .filter { $0.worktrees.count > 1 && matchesFilter($0) }
            .allSatisfy { collapsedRepositories.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).frame(width: 16)
                TextField("Filter repositories", text: $filter).textFieldStyle(.plain)
                if !filter.isEmpty {
                    Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(ToolbarCommandStyle())
                        .accessibilityLabel("Clear repository filter")
                }
                Menu {
                    Picker("Sort repositories", selection: Binding(get: { store.projectOrganization.sorting }, set: store.setProjectSorting)) {
                        Text("Manual").tag("manual")
                        Text("Name").tag("name")
                        Text("Recent activity").tag("recent")
                    }
                    .pickerStyle(.inline).labelsHidden()
                    Divider()
                    Toggle("Group repositories", isOn: Binding(get: { store.projectOrganization.grouped }, set: store.setProjectsGrouped))
                    Divider()
                    Button("New group…") { editingGroupID = nil; groupName = ""; editingGroup = true }
                } label: {
                    HStack(spacing: 4) {
                        ZStack {
                            Image(systemName: "line.3.horizontal.decrease").opacity(store.isLoadingProjectActivity ? 0 : 1)
                            if store.isLoadingProjectActivity { ProgressView().controlSize(.mini) }
                        }
                        ToolbarChevron()
                    }
                    .font(.system(size: ToolbarControlSize.compact.fontSize, weight: .medium))
                    .frame(width: 30, height: ToolbarControlSize.compact.height).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel("Repository sorting and groups")
                BrowserDisclosureButton(isCollapsed: allCollapsed,
                    isEnabled: !collapsibleRepositoryIDs.isEmpty || !collapsibleGroupIDs.isEmpty,
                    identifier: "toggle-all-repositories") {
                    if allCollapsed {
                        collapsedRepositories.subtract(collapsibleRepositoryIDs)
                        collapsedGroups.subtract(collapsibleGroupIDs)
                    } else {
                        collapsedRepositories.formUnion(collapsibleRepositoryIDs)
                        collapsedGroups.formUnion(collapsibleGroupIDs)
                    }
                }
            }.padding(.leading, 26).padding(.trailing, 10).frame(height: 46)
            Divider()
            List {
                if store.projectOrganization.grouped {
                    ForEach(store.projectOrganization.groups) { group in
                        DisclosureGroup(isExpanded: Binding(get: { !collapsedGroups.contains(group.id) }, set: { expanded in
                            if expanded { collapsedGroups.remove(group.id) } else { collapsedGroups.insert(group.id) }
                        })) {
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
                if store.isLoadingProjects && store.repositoryCatalog.isEmpty { ProgressView().controlSize(.small) }
                else if store.repositoryCatalog.isEmpty { Text("Add a repository").foregroundStyle(.secondary) }
            }
        }
        .alert(editingGroupID == nil ? "New group" : "Rename group", isPresented: $editingGroup) {
            TextField("Group name", text: $groupName)
            Button("Save") { store.saveProjectGroup(id: editingGroupID, name: groupName) }
                .disabled(groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { }
        }
        .sheet(item: $editingProject) { RepositoryEditor(store: store, project: $0) }
        .confirmationDialog("Remove \(removingProject?.displayName ?? "repository") from Debrief?", isPresented: Binding(get: { removingProject != nil }, set: { if !$0 { removingProject = nil } }), titleVisibility: .visible) {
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
    }

    private func projectRows(groupID: String?) -> some View {
        let members = store.organizedRepositoryCatalog(groupID: groupID).filter(matchesFilter)
        let selectedRepositoryID = store.selectedCatalogRepository?.id
        let selectedWorktreeID = store.selectedCatalogWorktree?.id
        return ForEach(members) { entry in
            let main = entry.worktrees.first(where: \.isMain) ?? entry.worktrees.first
            let selectedParent = collapsedRepositories.contains(entry.id) && selectedRepositoryID == entry.id
            Group {
                if entry.worktrees.count > 1, let main {
                    DisclosureGroup(isExpanded: Binding(get: { !collapsedRepositories.contains(entry.id) }, set: { value in
                        if value { collapsedRepositories.remove(entry.id) } else { collapsedRepositories.insert(entry.id) }
                    })) {
                        let labels = DirectoryNames.labels(for: entry.worktrees.map(\.directory))
                        ForEach(store.recentWorktrees(in: entry)) { tree in
                            worktreeRow(tree, title: labels[tree.directory] ?? tree.directory, selected: selectedWorktreeID == tree.id)
                                .contextMenu {
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: tree.directory)]) }
                                    Button("Copy path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(tree.directory, forType: .string) }
                                }
                        }
                    } label: {
                        Button { openWorktree(main.id) } label: {
                            rowLabel(entry.displayName, symbol: "shippingbox", selected: selectedParent)
                        }
                        .buttonStyle(.plain)
                        .help("Open main worktree: \(main.directory)")
                        .accessibilityLabel(entry.displayName)
                        .accessibilityValue(selectedParent ? "Selected repository. Opens main worktree." : "Opens main worktree")
                        .accessibilityAddTraits(selectedParent ? .isSelected : [])
                        .accessibilityIdentifier("open-repository-\(entry.id)")
                    }
                    .listRowBackground(selectedParent ? Color(reviewHex: palette.selection) : .clear)
                } else if let tree = entry.worktrees.first {
                    worktreeRow(tree, title: entry.displayName, symbol: "shippingbox", selected: selectedWorktreeID == tree.id)
                }
            }
            .contextMenu {
                Button("Open") { if let main { openWorktree(main.id) } }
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

    private func worktreeRow(_ tree: RepositoryWorktree, title: String, symbol: String = "folder", selected: Bool) -> some View {
        Button { openWorktree(tree.id) } label: {
            rowLabel(title, symbol: symbol, branch: tree.branch.isEmpty ? "detached" : tree.branch, selected: selected)
        }
        .buttonStyle(.plain).help(tree.directory)
        .listRowBackground(selected ? Color(reviewHex: palette.selection) : .clear)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("open-worktree-\(tree.id)")
    }

    private func rowLabel(_ title: String, symbol: String, branch: String? = nil, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(selected ? Color(reviewHex: palette.accent) : .secondary)
            Text(title).fontWeight(selected ? .semibold : .regular).lineLimit(1).truncationMode(.tail).layoutPriority(1)
            Spacer(minLength: 0)
            if let branch { Text(branch).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1) }
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color(reviewHex: palette.accent)).opacity(selected ? 1 : 0)
                .accessibilityHidden(true)
        }
        .font(.system(size: 13)).padding(.vertical, 5).contentShape(Rectangle())
    }

    private func matchesFilter(_ entry: RepositoryCatalogEntry) -> Bool {
        filter.isEmpty || entry.displayName.localizedStandardContains(filter) || entry.name.localizedStandardContains(filter)
            || entry.worktrees.contains { $0.directory.localizedStandardContains(filter) || $0.branch.localizedStandardContains(filter) }
    }

    private func openWorktree(_ id: String) {
        Task { do { try await store.selectWorktree(id) } catch { projectActionError = error.localizedDescription } }
    }
}

private struct RepositoryEditor: View {
    let store: WorkspaceStore
    let project: RepositoryCatalogEntry
    @Environment(\.dismiss) private var dismiss
    @State private var directory: String
    @State private var label: String
    @State private var saving = false
    @State private var saveError: String?

    init(store: WorkspaceStore, project: RepositoryCatalogEntry) {
        self.store = store
        self.project = project
        // The sheet owns a one-time draft; cancellation leaves the catalog untouched.
        _directory = State(initialValue: project.directory)
        _label = State(initialValue: project.label ?? "")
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
                TextField("Label (optional)", text: $label, prompt: Text(project.name))
            }
            if let saveError { Text(saveError).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") {
                    saving = true
                    Task {
                        do {
                            try await store.updateProject(project.registrationID, name: project.name, directory: directory, label: label)
                            await store.refreshRepositoryCatalog(force: true)
                            dismiss()
                        }
                        catch { saveError = error.localizedDescription; saving = false }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(directory.isEmpty)
            }
        }.padding(20).frame(width: 520).disabled(saving)
    }
}
