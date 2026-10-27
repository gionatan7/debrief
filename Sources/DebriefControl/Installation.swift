import Foundation

/// User-triggered installation only creates new entries inside the selected existing directory.
public enum Installation {
    public static var appBundle: URL? {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let candidate = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return candidate.pathExtension == "app" ? candidate : nil
    }
    public static func installCLI(bundle: URL, directory: URL) throws -> URL {
        try existingDirectory(directory)
        let executable = bundle.appendingPathComponent("Contents/MacOS/debrief-cli")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw ControlError("The bundled CLI is missing.") }
        let destination = directory.appendingPathComponent("debrief")
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: destination.path)) == executable.path { return destination }
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: executable)
        return destination
    }
    public static func skillURL(bundle: URL) -> URL { bundle.appendingPathComponent("Contents/Resources/Skills/debrief") }
    public static func installSkill(bundle: URL, directory: URL) throws -> URL {
        try existingDirectory(directory)
        let source = skillURL(bundle: bundle)
        guard FileManager.default.fileExists(atPath: source.appendingPathComponent("SKILL.md").path) else { throw ControlError("The bundled skill is missing.") }
        let destination = directory.appendingPathComponent("debrief")
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }
    private static func existingDirectory(_ directory: URL) throws {
        guard directory.path.hasPrefix("/"), try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw ControlError("Choose an existing absolute directory. Existing commands or skill folders are never replaced.")
        }
    }
}
