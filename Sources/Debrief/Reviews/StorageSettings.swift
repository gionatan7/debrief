import SwiftUI
import DebriefControl

struct DebriefSettings: View {
    @Bindable var store: WorkspaceStore
    @Bindable var updates: AppUpdates
    var body: some View {
        TabView(selection: $store.settingsTab) {
            Form {
                Picker("Theme", selection: $store.theme) {
                    ForEach(ReviewTheme.allCases) { theme in Text(theme.title).tag(theme) }
                }
                Section("Line counts") {
                    Toggle("Exclude test files from totals", isOn: Binding(get: { store.excludesTestsFromTotals }, set: { store.excludeTestFilesFromLineCounts = $0 }))
                        .disabled(store.buildMode)
                        .help(store.buildMode ? "Build mode always excludes tests from totals. Your usual preference is restored when Build mode is off." : "Exclude conventional test paths from Changes and proposed commit totals. Individual file counts stay visible.")
                }
            }.formStyle(.grouped).tabItem { Label("Appearance", systemImage: "paintpalette") }.tag("appearance")
            ReviewLibrarySettings(store: store).tabItem { Label("Reviews", systemImage: "text.bubble") }.tag("reviews")
            ReviewStorageSettings(store: store).tabItem { Label("Storage", systemImage: "externaldrive") }.tag("storage")
            CommandLineSettings().tabItem { Label("Agent control", systemImage: "terminal") }.tag("agent")
            Form {
                Toggle("Automatically check for updates", isOn: $updates.checksAutomatically)
                    .disabled(!updates.isAvailable)
                Button("Check for Updates…") { updates.check() }
                    .disabled(!updates.canCheck)
                if !updates.isAvailable {
                    Text("Update checking is unavailable.").foregroundStyle(.secondary)
                }
            }.formStyle(.grouped).tabItem { Label("Updates", systemImage: "arrow.clockwise") }.tag("updates")
        }.frame(width: 590, height: 570)
    }
}

struct ReviewStorageSettings: View {
    @Bindable var store: WorkspaceStore
    @State private var imagesAutomatic = false
    @State private var textAutomatic = false
    @State private var imageDays = 30
    @State private var textDays = 90
    @State private var repository = ""
    @State private var olderThan = 0
    @State private var pendingPolicy: RetentionPolicy?
    @State private var policyPlan: StoragePlan?
    @State private var confirmPolicy = false

    private var policy: RetentionPolicy { RetentionPolicy(imageDays: imagesAutomatic ? imageDays : nil, textDays: textAutomatic ? textDays : nil) }
    private var filtered: [StorageEntry] { (store.storageInventory?.entries ?? []).filter { repository.isEmpty || $0.repository == repository } }

    var body: some View {
        Form {
            Section("Automatic cleanup") {
                RetentionRow(title: "Images", automatic: $imagesAutomatic, days: $imageDays)
                RetentionRow(title: "Text", automatic: $textAutomatic, days: $textDays)
                Text("Images expire from import; text expires from capture. Text includes proposals, explanations, captions and file snapshots. Removing text deletes the review and its remaining images.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("Runs at launch and hourly while Debrief is open.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Save") { previewPolicy() }
                        .disabled(store.storageBusy || store.storageInventory == nil || policy == store.storageInventory?.policy || !validDays)
                }
            }
            Section("Storage") {
                Picker("Repository", selection: $repository) {
                    Text("All repositories").tag("")
                    ForEach(Array(Set((store.storageInventory?.entries ?? []).map(\.repository))).sorted(), id: \.self) { path in
                        Text((path as NSString).lastPathComponent).tag(path)
                    }
                }
                LabeledContent("Images") { Text(bytes(filtered.reduce(0) { $0 + $1.imageBytes })) }
                LabeledContent("Text") { Text(bytes(filtered.reduce(0) { $0 + $1.textBytes })) }
                LabeledContent("Reviews") { Text("\(filtered.count)") }
                if let pending = store.storageInventory?.pendingBytes, pending > 0 {
                    LabeledContent("Pending deletion") { Text(bytes(pending)) }
                }
                Picker("Purge age", selection: $olderThan) {
                    Text("Any age").tag(0); Text("Older than 30 days").tag(30)
                    Text("Older than 90 days").tag(90); Text("Older than a year").tag(365)
                }
                HStack {
                    StoragePurgeButton(store: store, title: "Purge images…", filter: filter(.images))
                    StoragePurgeButton(store: store, title: "Purge reviews…", filter: filter(.text))
                    Spacer()
                    Button { NSWorkspace.shared.selectFile(store.reviewLibrary.directory.path, inFileViewerRootedAtPath: "") } label: { Image(systemName: "folder") }
                        .help("Reveal review storage in Finder").accessibilityLabel("Reveal review storage in Finder")
                    Button { Task { await store.refreshStorage() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("Refresh storage usage").accessibilityLabel("Refresh storage usage")
                }
            }
            DiagnosticStorageSettings()
            if let error = store.storageError { Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
            else if let feedback = store.storageFeedback { Text(feedback).font(.caption).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .task {
            await store.refreshStorage()
            let saved = store.storageInventory?.policy ?? RetentionPolicy()
            imagesAutomatic = saved.imageDays != nil; imageDays = saved.imageDays ?? 30
            textAutomatic = saved.textDays != nil; textDays = saved.textDays ?? 90
        }
        .alert("Apply retention and clean up?", isPresented: $confirmPolicy) {
            Button("Save and clean up", role: .destructive) {
                if let value = pendingPolicy, let plan = policyPlan { save(value, plan: plan) }
            }
            Button("Cancel", role: .cancel) { pendingPolicy = nil; policyPlan = nil }
        } message: {
            if let plan = policyPlan { Text("This removes \(plan.reviews.count) reviews and \(plan.imageCount) images (\(bytes(plan.bytes))) now. Repository files are kept.") }
        }
    }

    private var validDays: Bool { (!imagesAutomatic || (1...36500).contains(imageDays)) && (!textAutomatic || (1...36500).contains(textDays)) }
    private func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
    private func filter(_ scope: StorageScope) -> StorageFilter { StorageFilter(scope: scope, repository: repository.isEmpty ? nil : repository, olderThanDays: olderThan == 0 ? nil : olderThan) }
    private func previewPolicy() {
        let value = policy
        Task {
            do {
                let plan = try await store.reviewLibrary.cleanupPlan(policy: value)
                if plan.isEmpty { save(value, plan: plan) }
                else { pendingPolicy = value; policyPlan = plan; confirmPolicy = true }
            } catch { store.storageError = error.localizedDescription }
        }
    }
    private func save(_ value: RetentionPolicy, plan: StoragePlan) {
        Task {
            do {
                // Apply the confirmed preview before saving; changed targets require a new preview.
                _ = try await store.applyStorage(plan)
                try await store.reviewLibrary.setRetention(value)
                await store.refreshStorage()
            } catch { store.storageError = error.localizedDescription }
            pendingPolicy = nil; policyPlan = nil
        }
    }
}

private struct DiagnosticStorageSettings: View {
    @State private var status: DiagnosticLog.Status?
    @State private var error: String?

    var body: some View {
        Section("Diagnostics") {
            LabeledContent("Local logs") {
                Text(status.map { ByteCountFormatter.string(fromByteCount: Int64($0.bytes), countStyle: .file) } ?? "—")
            }
            Text("Up to 256 KB. Files expire after 7 days. Repeated errors are suppressed.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Show logs in Finder") { NSWorkspace.shared.open(DiagnosticLog.shared.directory) }
                    .disabled(status == nil)
                Button("Clear logs") {
                    Task {
                        do { status = try await Task.detached(priority: .utility) { try DiagnosticLog.shared.clear() }.value; error = nil }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(status == nil)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
        }
        .task {
            do { status = try await Task.detached(priority: .utility) { try DiagnosticLog.shared.status() }.value }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct RetentionRow: View {
    let title: String
    @Binding var automatic: Bool
    @Binding var days: Int
    var body: some View {
        HStack {
            Text(title).frame(width: 55, alignment: .leading)
            Picker(title + " retention", selection: $automatic) {
                Text("Never (manual)").tag(false)
                Text("After").tag(true)
            }.labelsHidden().frame(width: 180)
            if automatic {
                TextField("Days", value: $days, format: .number.grouping(.never)).labelsHidden().frame(width: 66)
                    .accessibilityLabel(title + " retention days")
                Stepper(title + " retention days", value: $days, in: 1...36500).labelsHidden()
                Text("days").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

struct StoragePurgeButton: View {
    @Bindable var store: WorkspaceStore
    let title: String
    let filter: StorageFilter
    @State private var plan: StoragePlan?
    @State private var confirming = false
    var body: some View {
        Button(title, role: .destructive) {
            Task {
                do {
                    let preview = try await store.reviewLibrary.purgePlan(filter)
                    if preview.isEmpty { store.storageFeedback = "No matching data to purge." }
                    else { plan = preview; confirming = true }
                } catch { store.storageError = error.localizedDescription }
            }
        }
        .disabled(store.storageBusy)
        .alert(filter.scope == .images ? "Purge images?" : "Purge reviews?", isPresented: $confirming) {
            Button("Purge", role: .destructive) {
                if let plan { Task { do { _ = try await store.applyStorage(plan) } catch { store.storageError = error.localizedDescription } } }
            }
            Button("Cancel", role: .cancel) { plan = nil }
        } message: {
            if let plan {
                Text("Permanently remove \(plan.reviews.count) reviews and \(plan.imageCount) images (\(ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file))). \(filter.scope == .images ? "Explanations, proposals, captions and snapshots are kept." : "This includes explanations, proposals, snapshots and all remaining images.") Repository files are kept.")
            }
        }
    }
}

struct ReviewStorageMenu: View {
    @Bindable var store: WorkspaceStore
    let reviewID: String
    @State private var plan: StoragePlan?
    @State private var confirming = false
    var body: some View {
        Menu {
            ReviewLifecycleActions(store: store, reviewID: reviewID)
            Divider()
            Button("Purge images…", role: .destructive) { preview(.images) }
            Button("Purge review…", role: .destructive) { preview(.text) }
        } label: { Image(systemName: "ellipsis.circle") }
        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Review actions")
        .disabled(store.storageBusy)
        .alert("Purge review data?", isPresented: $confirming) {
            Button("Purge", role: .destructive) {
                if let plan { Task { do { _ = try await store.applyStorage(plan) } catch { store.storageError = error.localizedDescription } } }
            }
            Button("Cancel", role: .cancel) { plan = nil }
        } message: {
            if let plan { Text("Permanently remove \(plan.reviews.count) reviews and \(plan.imageCount) images (\(ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file))). \(plan.reviews.isEmpty ? "Review text and captions are kept." : "All text and remaining images in this review are removed.") Repository files are kept.") }
        }
    }
    private func preview(_ scope: StorageScope) {
        Task {
            do {
                let value = try await store.reviewLibrary.purgePlan(StorageFilter(scope: scope, reviewID: reviewID))
                if value.isEmpty { store.storageFeedback = "No matching data to purge." }
                else { plan = value; confirming = true }
            } catch { store.storageError = error.localizedDescription }
        }
    }
}
