import SwiftUI

struct ProjectBrowser: View {
    @Bindable var store: WorkspaceStore
    @State private var filter = ""
    @State private var groupName = ""
    @State private var editingGroupID: String?
    @State private var editingGroup = false
    @State private var editingProject: WorkspaceProject?
    @State private var removingProject: WorkspaceProject?
    @State private var projectActionError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter projects", text: $filter).textFieldStyle(.plain)
                Menu {
                    Picker("Sort projects", selection: Binding(get: { store.projectOrganization.sorting }, set: store.setProjectSorting)) {
                        Text("Manual").tag("manual")
                        Text("Name").tag("name")
                        Text("Recent activity").tag("recent")
                    }
                    Toggle("Group projects", isOn: Binding(get: { store.projectOrganization.grouped }, set: store.setProjectsGrouped))
                    Divider()
                    Button("New group…") { editingGroupID = nil; groupName = ""; editingGroup = true }
                } label: {
                    ZStack {
                        Image(systemName: "line.3.horizontal.decrease").opacity(store.isLoadingProjectActivity ? 0 : 1)
                        if store.isLoadingProjectActivity { ProgressView().controlSize(.mini) }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Project sorting and groups")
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
                else if store.projects.isEmpty { Text("Open a project folder").foregroundStyle(.secondary) }
            }
        }
        .alert(editingGroupID == nil ? "New group" : "Rename group", isPresented: $editingGroup) {
            TextField("Group name", text: $groupName)
            Button("Save") { store.saveProjectGroup(id: editingGroupID, name: groupName) }
                .disabled(groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { }
        }
        .sheet(item: $editingProject) { ProjectEditor(store: store, project: $0) }
        .confirmationDialog("Remove \(removingProject?.name ?? "project") from Debrief?", isPresented: Binding(get: { removingProject != nil }, set: { if !$0 { removingProject = nil } }), titleVisibility: .visible) {
            if let project = removingProject {
                Button("Remove Project", role: .destructive) {
                    Task { do { try await store.removeProject(project.id) } catch { projectActionError = error.localizedDescription } }
                }
            }
            Button("Cancel", role: .cancel) { removingProject = nil }
        } message: { Text("The folder and saved reviews are kept.") }
        .alert("Couldn’t update project", isPresented: Binding(get: { projectActionError != nil }, set: { if !$0 { projectActionError = nil } })) {
            Button("OK") { projectActionError = nil }
        } message: { Text(projectActionError ?? "") }
        .task { await store.refreshProjectActivity() }
    }

    private func projectRows(groupID: String?) -> some View {
        let members = store.organizedProjects(groupID: groupID).filter { filter.isEmpty || $0.name.localizedStandardContains(filter) || $0.directory.localizedStandardContains(filter) }
        return ForEach(members) { project in
            Button { Task { await store.selectProject(project.id) } } label: {
                HStack(spacing: 9) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    Text(project.name).lineLimit(1)
                    Spacer(minLength: 0)
                    if store.selectedProjectID == project.id { Image(systemName: "checkmark").foregroundStyle(.secondary) }
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.tertiary)
                }.font(.system(size: 13)).padding(.vertical, 5).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(project.directory)
            .contextMenu {
                Button("Open") { Task { await store.selectProject(project.id) } }
                Button("Edit Project…") { editingProject = project }
                Button("Reveal in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.directory) }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(project.directory, forType: .string)
                }
                Divider()
                Menu("Group") {
                    Button("Ungrouped") { store.assignProject(project.directory, groupID: nil) }
                    ForEach(store.projectOrganization.groups) { group in
                        Button(group.name) { store.assignProject(project.directory, groupID: group.id) }
                    }
                }
                if store.projectOrganization.sorting == "manual", let index = members.firstIndex(where: { $0.id == project.id }) {
                    Button("Move up") { store.moveProjects(members, from: IndexSet(integer: index), to: index - 1) }.disabled(index == 0)
                    Button("Move down") { store.moveProjects(members, from: IndexSet(integer: index), to: index + 2) }.disabled(index + 1 == members.count)
                }
                Divider()
                Button("Remove Project…", role: .destructive) { removingProject = project }
            }
        }.onMove { offsets, destination in
            if filter.isEmpty { store.moveProjects(members, from: offsets, to: destination) }
        }
    }
}

private struct ProjectEditor: View {
    let store: WorkspaceStore
    let project: WorkspaceProject
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var directory: String
    @State private var saving = false
    @State private var saveError: String?

    init(store: WorkspaceStore, project: WorkspaceProject) {
        self.store = store
        self.project = project
        // The sheet owns a one-time draft; cancellation leaves the catalog untouched.
        _name = State(initialValue: project.name)
        _directory = State(initialValue: project.directory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Project").font(.headline)
            Form {
                TextField("Name", text: $name)
                HStack {
                    TextField("Folder", text: $directory)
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
                        do { try await store.updateProject(project.id, name: name, directory: directory); dismiss() }
                        catch { saveError = error.localizedDescription; saving = false }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || directory.isEmpty)
            }
        }.padding(20).frame(width: 520).disabled(saving)
    }
}
