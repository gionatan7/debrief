import Darwin
import Foundation
import OSLog

/// Private, bounded diagnostics. Only the app starts a session; the CLI can inspect logs while it is closed.
public final class DiagnosticLog: @unchecked Sendable {
    public static let shared = DiagnosticLog()
    public static let maximumBytes = 256 * 1024
    public static let retentionDays = 7
    private static let segmentBytes = (maximumBytes - 4096) / 2
    private static let logger = Logger(subsystem: "dev.gionatan.debrief", category: "diagnostics")

    public struct Session: Codable, Sendable {
        public let id: String
        public let processID: Int32
        public let startedAt: String
        public var endedAt: String?
        public var quitRequest: String?
    }

    public struct Status: Encodable, Sendable {
        public let directory: String
        public let bytes: Int
        public let maximumBytes: Int
        public let retentionDays: Int
        public let session: Session?
        public let sessionState: String
    }

    public struct Snapshot: Encodable, Sendable {
        public let text: String
        public let truncated: Bool
    }

    public let directory: URL
    private let queue = DispatchQueue(label: "dev.gionatan.debrief.diagnostics", qos: .utility)
    private let now: @Sendable () -> Date
    private let formatter = ISO8601DateFormatter()
    private var session: Session?
    private var active = false
    private var recentErrors: [String: Date] = [:]
    private var errorMinute: Int = 0
    private var errorCount = 0
    private var suppressed = 0

    public init(dataDirectory: URL = ControlPaths.directory, now: @escaping @Sendable () -> Date = { Date() }) {
        directory = dataDirectory.appendingPathComponent("Diagnostics", isDirectory: true)
        self.now = now
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    /// Writes a launch receipt and detects a previous session without a normal termination receipt.
    public func beginSession(fields: [String: String] = [:]) {
        queue.sync {
            guard !active else { return }
            perform {
                try withFiles {
                    try cleanup()
                    if let previous = try readSession(), previous.endedAt == nil,
                       kill(previous.processID, 0) != 0, errno == ESRCH {
                        try append("session.previous_unclean", fields: ["previousSession": previous.id, "processID": String(previous.processID)])
                    }
                    session = Session(id: UUID().uuidString, processID: getpid(), startedAt: formatter.string(from: now()))
                    try saveSession()
                    active = true
                    try append("session.started", fields: fields)
                }
            }
        }
    }

    public func event(_ name: String, fields: [String: String] = [:]) {
        queue.sync {
            guard active else { return }
            perform { try withFiles { try cleanup(); try append(name, fields: fields) } }
        }
    }

    /// Errors are asynchronous, deduplicated for a minute, and limited to six persisted records per minute.
    public func error(_ name: String, fields: [String: String] = [:]) {
        queue.async { [self] in
            guard active else { return }
            let date = now(), minute = Int(now().timeIntervalSince1970 / 60)
            let key = name + fields.keys.sorted().map { $0 + "=" + (fields[$0] ?? "") }.joined(separator: "|")
            recentErrors = recentErrors.filter { date.timeIntervalSince($0.value) < 60 }
            if minute != errorMinute { errorMinute = minute; errorCount = 0 }
            guard errorCount < 6, recentErrors[key] == nil else { suppressed += 1; return }
            errorCount += 1
            recentErrors[key] = date
            var values = fields
            if suppressed > 0 { values["suppressed"] = String(suppressed); suppressed = 0 }
            perform { try withFiles { try cleanup(); try append(name, fields: values, level: "error") } }
        }
    }

    public func requestQuit(source: String, peerProcessID: Int32? = nil) {
        queue.sync {
            guard active else { return }
            perform {
                try withFiles {
                    session?.quitRequest = source
                    try saveSession()
                    var fields = ["source": source]
                    if let peerProcessID { fields["peerProcessID"] = String(peerProcessID) }
                    try append("session.quit_requested", fields: fields)
                }
            }
        }
    }

    public func endSession() {
        queue.sync {
            guard active else { return }
            perform {
                try withFiles {
                    session?.endedAt = formatter.string(from: now())
                    try append("session.ended", fields: ["source": session?.quitRequest ?? "appkit"])
                    try saveSession()
                }
            }
            active = false
        }
    }

    public func status() throws -> Status {
        try queue.sync {
            guard FileManager.default.fileExists(atPath: directory.path) else { return statusValue(bytes: 0, session: nil) }
            return try withFiles { try cleanup(); return try statusLocked() }
        }
    }

    public func read(limit: Int = 16 * 1024) throws -> Snapshot {
        guard (1...65536).contains(limit) else { throw ControlError("Log read limit must be 1–65536 bytes.") }
        return try queue.sync {
            guard FileManager.default.fileExists(atPath: directory.path) else { return Snapshot(text: "", truncated: false) }
            return try withFiles {
                try cleanup()
                var data = Data()
                for name in ["previous.jsonl", "current.jsonl"] {
                    if let url = try existingFile(name) { data.append(try Data(contentsOf: url)) }
                }
                let truncated = data.count > limit
                if truncated {
                    data = Data(data.suffix(limit))
                    if let end = data.firstIndex(of: 10) { data.removeSubrange(...end) }
                }
                return Snapshot(text: String(decoding: data, as: UTF8.self), truncated: truncated)
            }
        }
    }

    /// Clears log records while preserving the current session's termination receipt.
    @discardableResult public func clear() throws -> Status {
        try queue.sync {
            guard FileManager.default.fileExists(atPath: directory.path) else { return statusValue(bytes: 0, session: nil) }
            return try withFiles {
                for name in ["previous.jsonl", "current.jsonl"] {
                    if let url = try existingFile(name) { try FileManager.default.removeItem(at: url) }
                }
                recentErrors.removeAll(); suppressed = 0; errorCount = 0
                return try statusLocked()
            }
        }
    }

    private func statusLocked() throws -> Status {
        var bytes = 0
        for name in ["current.jsonl", "previous.jsonl", "session.json", "session.pending"] {
            if let url = try existingFile(name) { bytes += try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        }
        return statusValue(bytes: bytes, session: try readSession())
    }

    private func statusValue(bytes: Int, session: Session?) -> Status {
        let state: String
        if let session { state = session.endedAt != nil ? "clean" : (kill(session.processID, 0) == 0 ? "running" : "unclean") }
        else { state = "unknown" }
        return Status(directory: directory.path, bytes: bytes, maximumBytes: Self.maximumBytes, retentionDays: Self.retentionDays, session: session, sessionState: state)
    }

    private func append(_ event: String, fields: [String: String], level: String = "notice") throws {
        var row: [String: String] = ["time": formatter.string(from: now()), "event": String(event.prefix(80)), "level": level, "session": session?.id ?? "", "processID": String(getpid())]
        for key in fields.keys.sorted().prefix(8) { row[String(key.prefix(40))] = String((fields[key] ?? "").prefix(128)) }
        var data = try JSONEncoder().encode(row)
        if data.count > 1023 {
            row = ["time": formatter.string(from: now()), "event": String(event.prefix(80)), "level": level, "session": session?.id ?? "", "truncated": "true"]
            data = try JSONEncoder().encode(row)
        }
        data.append(10)
        let current = directory.appendingPathComponent("current.jsonl")
        if let url = try existingFile("current.jsonl"), (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) + data.count > Self.segmentBytes {
            if let previous = try existingFile("previous.jsonl") { try FileManager.default.removeItem(at: previous) }
            try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent("previous.jsonl"))
        }
        try write(data, to: current, append: true)
    }

    private func cleanup() throws {
        for name in ["current.jsonl", "previous.jsonl"] {
            if let url = try existingFile(name) {
                let values = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
                let date = values.creationDate ?? values.contentModificationDate ?? .distantPast
                if now().timeIntervalSince(date) >= Double(Self.retentionDays * 86400) || (values.fileSize ?? 0) > Self.segmentBytes {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
        if let pending = try existingFile("session.pending") { try FileManager.default.removeItem(at: pending) }
    }

    private func readSession() throws -> Session? {
        guard let url = try existingFile("session.json"), (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 2048 else { return nil }
        return try? JSONDecoder().decode(Session.self, from: Data(contentsOf: url))
    }

    private func saveSession() throws {
        guard let session else { return }
        let pending = directory.appendingPathComponent("session.pending")
        let data = try JSONEncoder().encode(session)
        guard data.count <= 2048 else { throw ControlError("Diagnostic session exceeds its size limit.") }
        try write(data, to: pending, append: false, durable: true)
        guard rename(pending.path, directory.appendingPathComponent("session.json").path) == 0 else { throw POSIXError(.EIO) }
    }

    private func existingFile(_ name: String) throws -> URL? {
        let url = directory.appendingPathComponent(name)
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return nil }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attributes[.referenceCount] as? NSNumber)?.intValue == 1 else { throw ControlError("Unexpected diagnostic file.") }
        return url
    }

    private func write(_ data: Data, to url: URL, append: Bool, durable: Bool = false) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | (append ? O_APPEND : 0), 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else { throw ControlError("Unexpected diagnostic file.") }
        if !append, ftruncate(descriptor, 0) != 0 { throw POSIXError(.EIO) }
        try handle.write(contentsOf: data)
        if durable { try handle.synchronize() }
    }

    private func withFiles<T>(_ body: () throws -> T) throws -> T {
        try ControlPaths.preparePrivateDirectory(directory.deletingLastPathComponent())
        try ControlPaths.preparePrivateDirectory(directory)
        let descriptor = open(directory.appendingPathComponent("diagnostics.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.EACCES) }
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG,
              flock(descriptor, LOCK_EX) == 0 else { throw ControlError("Diagnostic storage is unavailable.") }
        return try body()
    }

    private func perform(_ work: () throws -> Void) {
        do { try work() }
        catch { Self.logger.error("Diagnostic write failed (\((error as NSError).domain, privacy: .public):\((error as NSError).code))") }
    }
}
