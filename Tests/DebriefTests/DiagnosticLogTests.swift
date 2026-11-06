import Foundation
import Testing
@testable import DebriefControl

private final class DiagnosticClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date()
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; date.addTimeInterval(seconds) }
}

struct DiagnosticLogTests {
    @Test func offlineAccessAndClearPreserveTheTerminationReceipt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-diagnostics-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = DiagnosticLog(dataDirectory: root)
        #expect(try log.status().bytes == 0)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        log.beginSession(fields: ["version": "test"])
        log.requestQuit(source: "control", peerProcessID: 123)
        log.endSession()
        let offline = DiagnosticLog(dataDirectory: root)
        #expect(try offline.status().sessionState == "clean")
        #expect(try offline.status().session?.quitRequest == "control")
        #expect(try offline.read().text.contains("peerProcessID"))
        #expect(try offline.read().text.contains("session.ended"))
        #expect(throws: (any Error).self) { try offline.read(limit: 65537) }
        let cleared = try offline.clear()
        #expect(cleared.sessionState == "clean" && cleared.bytes < DiagnosticLog.maximumBytes)
        #expect(try offline.read().text.isEmpty)
    }

    @Test func rotationBoundsTotalBytesAndOldFilesExpire() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-diagnostics-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = DiagnosticClock(), log = DiagnosticLog(dataDirectory: root, now: { clock.now() })
        log.beginSession()
        let row = Data(("{\"event\":\"seed\",\"padding\":\"" + String(repeating: "x", count: 80) + "\"}\n").utf8)
        var seed = Data()
        for _ in 0..<((DiagnosticLog.maximumBytes - 4096) / 2 - 128) / row.count { seed.append(row) }
        for index in 0..<2 {
            try seed.write(to: log.directory.appendingPathComponent("current.jsonl"))
            log.event("rotation.test", fields: ["sequence": String(index), "padding": String(repeating: "x", count: 128)])
        }
        #expect(FileManager.default.fileExists(atPath: log.directory.appendingPathComponent("previous.jsonl").path))
        #expect(try log.status().bytes <= DiagnosticLog.maximumBytes)
        let tail = try log.read(limit: 1024)
        #expect(tail.truncated && tail.text.utf8.count <= 1024 && tail.text.contains("rotation.test"))
        clock.advance(8 * 86400)
        #expect(try log.read().text.isEmpty)
        #expect(try log.status().bytes < 4096)
    }

    @Test func repeatedErrorsHaveABoundedWriteRate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-diagnostics-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = DiagnosticClock(), log = DiagnosticLog(dataDirectory: root, now: { clock.now() })
        log.beginSession()
        for _ in 0..<50 { log.error("git.failed", fields: ["status": "128"]) }
        for value in 0..<20 { log.error("error.\(value)") }
        let text = try log.read().text
        let records = try text.split(separator: "\n").map { try JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
        #expect(records.filter { $0["level"] == "error" }.count == 6)
        clock.advance(61)
        log.error("git.failed", fields: ["status": "128"])
        #expect(try log.read().text.contains("suppressed"))
    }

    @Test func anUnfinishedSessionIsRecordedOnTheNextLaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-diagnostics-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = DiagnosticLog(dataDirectory: root)
        first.beginSession()
        let previous = SessionFixture(id: UUID().uuidString, processID: Int32.max, startedAt: ISO8601DateFormatter().string(from: Date()))
        try JSONEncoder().encode(previous).write(to: first.directory.appendingPathComponent("session.json"))
        let second = DiagnosticLog(dataDirectory: root)
        second.beginSession()
        let text = try second.read().text
        #expect(text.contains("session.previous_unclean") && text.contains(previous.id))
        second.endSession()
        #expect(try second.status().sessionState == "clean")
    }

    @Test func diagnosticFilesCannotFollowLinksOutsideTheirDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Debrief-diagnostics-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = DiagnosticLog(dataDirectory: root)
        log.beginSession()
        let target = root.appendingPathComponent("kept.txt"), current = log.directory.appendingPathComponent("current.jsonl")
        try Data("kept".utf8).write(to: target)
        try FileManager.default.removeItem(at: current)
        try FileManager.default.createSymbolicLink(at: current, withDestinationURL: target)
        log.event("must.not.write")
        #expect(throws: (any Error).self) { try log.clear() }
        #expect(try String(contentsOf: target, encoding: .utf8) == "kept")
    }

    private struct SessionFixture: Encodable {
        let id: String
        let processID: Int32
        let startedAt: String
    }
}
