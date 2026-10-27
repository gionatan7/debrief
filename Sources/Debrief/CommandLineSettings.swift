import SwiftUI
import DebriefControl

struct CommandLineSettings: View {
    @State private var message: String?
    var body: some View {
        Form {
            Section("Agent control") {
                LabeledContent("Command") { Text("debrief").font(.system(.body, design: .monospaced)) }
                Button("Install CLI…") { install(skill: false) }
                Button("Install agent skill…") { install(skill: true) }
                Button("Reveal bundled skill") {
                    NSWorkspace.shared.selectFile(Installation.skillURL(bundle: Bundle.main.bundleURL).path, inFileViewerRootedAtPath: "")
                }
                Text("Choose existing command and skill directories. Existing entries are kept.").font(.caption).foregroundStyle(.secondary)
            }
            if let message { Text(message).font(.caption).textSelection(.enabled) }
        }.formStyle(.grouped).frame(width: 440, height: 265)
    }
    private func install(skill: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = false
        panel.prompt = "Install"
        panel.message = skill ? "Choose your existing agent skills directory." : "Choose an existing directory on your PATH."
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        do {
            let result = skill ? try Installation.installSkill(bundle: Bundle.main.bundleURL, directory: directory) : try Installation.installCLI(bundle: Bundle.main.bundleURL, directory: directory)
            message = "Installed at \(result.path)"
        } catch { message = error.localizedDescription }
    }
}
