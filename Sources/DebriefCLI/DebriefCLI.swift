import AppKit
import Foundation
import DebriefControl

@main enum DebriefCLI {
    @MainActor static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.isEmpty || arguments == ["help"] || arguments == ["--help"] { print(CLIArguments.help); return }
        do {
            var request = try CLIArguments.parse(arguments)
            if ["reviews.capture", "reviews.update", "reviews.archive", "reviews.discard", "reviews.restore"].contains(request.operation), request.arguments["thread"] == nil,
               let thread = ProcessInfo.processInfo.environment["CODEX_THREAD_ID"], !thread.isEmpty { request.arguments["thread"] = thread }
            if ["reviews.submit", "reviews.attach", "repositories.import"].contains(request.operation), request.arguments["file"] == "-" {
                var input = Data()
                while let chunk = try FileHandle.standardInput.read(upToCount: min(8192, LocalControl.maximumMessage - input.count)), !chunk.isEmpty {
                    input.append(chunk)
                    if input.count >= LocalControl.maximumMessage - 4096 { break }
                }
                guard input.count < LocalControl.maximumMessage - 4096, let text = String(data: input, encoding: .utf8) else {
                    throw ControlError("stdin exceeds the message limit. Use an absolute JSON file path for larger submissions.")
                }
                request.arguments.removeValue(forKey: "file"); request.arguments["json"] = text
            }
            let response: ControlResponse
            switch request.operation {
            case "diagnostics.status": response = try ControlResponse(result: .encode(DiagnosticLog.shared.status()))
            case "diagnostics.read":
                response = try ControlResponse(result: .encode(DiagnosticLog.shared.read(limit: request.arguments["limit"].flatMap(Int.init) ?? 16384)))
            case "diagnostics.clear": response = try ControlResponse(result: .encode(DiagnosticLog.shared.clear()))
            case "launch", "restart":
                if request.operation == "restart" {
                    _ = try LocalControl.request(ControlRequest("quit"))
                    var stopped = false
                    for _ in 0..<100 {
                        try await Task.sleep(for: .milliseconds(100))
                        if (try? LocalControl.request(ControlRequest("status"))) == nil { stopped = true; break }
                    }
                    guard stopped else { throw ControlError("Debrief did not stop. Inspect the app before retrying.") }
                }
                if let running = try? LocalControl.request(ControlRequest("status")), running.ok { response = running }
                else {
                    let explicit = request.arguments["app"].map { URL(fileURLWithPath: $0) }
                    guard let bundle = explicit ?? Installation.appBundle ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.gionatan.debrief") else { throw ControlError("Debrief app not found. Use launch --app /path/to/Debrief.app.") }
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = true
                    var environment: [String: String] = [:]
                    for key in ["DEBRIEF_DATA_DIR"] {
                        if let value = ProcessInfo.processInfo.environment[key] { environment[key] = value }
                    }
                    configuration.environment = environment
                    configuration.createsNewApplicationInstance = environment["DEBRIEF_DATA_DIR"] != nil
                    let app = try await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
                    response = ControlResponse(result: .object(["state": .string("launch_requested"), "processID": .number(Double(app.processIdentifier))]))
                }
            case "install", "skill.path", "skill.install":
                guard let bundle = Installation.appBundle else { throw ControlError("Run the CLI bundled in Debrief.app for installation commands.") }
                let result: URL
                if request.operation == "skill.path" { result = Installation.skillURL(bundle: bundle) }
                else {
                    guard let path = request.arguments["directory"], path.hasPrefix("/") else { throw ControlError("--directory must name an existing absolute directory.") }
                    let directory = URL(fileURLWithPath: path)
                    result = request.operation == "install" ? try Installation.installCLI(bundle: bundle, directory: directory) : try Installation.installSkill(bundle: bundle, directory: directory)
                }
                response = ControlResponse(result: .object(["path": .string(result.path)]))
            default: response = try LocalControl.request(request)
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(response) + Data([10]))
            if !response.ok || (request.operation == "reviews.validate" && response.result?["complete"] == .bool(false)) { exit(1) }
        } catch {
            let response = ControlResponse.failure(error.localizedDescription, code: "usage_or_connection_error")
            if let data = try? JSONEncoder().encode(response) { FileHandle.standardError.write(data + Data([10])) }
            exit(2)
        }
    }
}
