import Foundation
import Darwin
import Testing
import DebriefControl

struct ControlTests {
    @Test func strictParsingAndPatchPagination() throws {
        let parsed = try CLIArguments.parse(["reviews", "patch", "0123456789abcdef", "--proposal", "fix", "--offset", "65536", "--limit", "128"])
        #expect(parsed.operation == "reviews.patch" && parsed.arguments["offset"] == "65536")
        #expect(try CLIArguments.parse(["diagnostics", "status"]).operation == "diagnostics.status")
        #expect(try CLIArguments.parse(["diagnostics", "read", "--limit", "4096"]).arguments["limit"] == "4096")
        #expect(try CLIArguments.parse(["diagnostics", "clear"]).operation == "diagnostics.clear")
        #expect(throws: (any Error).self) { try CLIArguments.parse(["view", "set", "--tree", "yes"]) }
        #expect(throws: (any Error).self) { try CLIArguments.parse(["status", "--unknown", "x"]) }
        #expect(throws: (any Error).self) { try CLIArguments.parse(["reviews", "files", "review", "--offset", "-1"]) }
        #expect(throws: (any Error).self) { try CLIArguments.parse(["view", "set", "--wrap", "true", "--wrap", "false"]) }
        #expect(try CLIArguments.parse(["view", "set", "--exclude-tests", "false"]).arguments["exclude-tests"] == "false")
        #expect(throws: (any Error).self) { try CLIArguments.parse(["view", "set", "--exclude-tests", "yes"]) }
    }

    @Test func privateSocketRoundTripAndExclusiveOwnership() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-control-" + UUID().uuidString)
        let socketDirectory = ControlPaths.socketDirectory(for: directory)
        defer { try? FileManager.default.removeItem(at: directory); try? FileManager.default.removeItem(at: socketDirectory) }
        var server: ControlServer? = try ControlServer(directory: directory) { request in
            if request.operation == "peer" { return ControlResponse(result: .number(Double(request.peerProcessID ?? -1))) }
            return ControlResponse(result: .string(request.operation))
        }
        var spoofed = ControlRequest("peer")
        spoofed.peerProcessID = -123
        #expect(try LocalControl.request(spoofed, directory: directory).result == .number(Double(getpid())))
        #expect(try LocalControl.request(ControlRequest("probe"), directory: directory).result == .string("probe"))
        #expect(throws: (any Error).self) { try ControlServer(directory: directory) { _ in ControlResponse(result: .null) } }
        #expect(try LocalControl.request(ControlRequest("still-owned"), directory: directory).result == .string("still-owned"))
        let attributes = try FileManager.default.attributesOfItem(atPath: socketDirectory.appendingPathComponent("control.sock").path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let alias = directory.deletingLastPathComponent().appendingPathComponent("Debrief-alias-" + UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: alias) }
        let aliasedData = alias.appendingPathComponent(directory.lastPathComponent)
        #expect(ControlPaths.socketDirectory(for: aliasedData) == socketDirectory)
        #expect(throws: (any Error).self) { try ControlServer(directory: aliasedData) { _ in ControlResponse(result: .null) } }
        #expect(server != nil)
        weak var previous = server
        server = nil
        #expect(previous == nil)
        let replacement = try ControlServer(directory: directory) { _ in ControlResponse(result: .string("replacement")) }
        #expect(try LocalControl.request(ControlRequest("probe"), directory: directory).result == .string("replacement"))
        withExtendedLifetime(replacement) {}
    }
}
