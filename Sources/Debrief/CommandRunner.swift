// Runs argument-based subprocesses off the UI thread and drains both pipes.
import Foundation
import Darwin

struct CommandOutput: Sendable {
    let data: Data
    let error: Data
    let status: Int32
    var truncated = false
    var text: String { String(decoding: data, as: UTF8.self) }
}

enum CommandRunner {
    /// Executes a command without a shell, terminating it if the caller is cancelled.
    static func run(_ executable: String, _ arguments: [String], directory: String? = nil,
                    input: Data? = nil, maximumOutputSize: Int? = nil) async throws -> CommandOutput {
        let execution = CommandExecution(executable, arguments, directory: directory, input: input, maximumOutputSize: maximumOutputSize)
        let output = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { continuation.resume(returning: try execution.run()) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            execution.cancel()
        }
        try Task.checkCancellation()
        return output
    }
}

private final class ErrorCapture: @unchecked Sendable {
    // Written by the pipe reader; read only after its DispatchGroup finishes.
    var data = Data()
}

private final class CommandExecution: @unchecked Sendable {
    private static let baseEnvironment: [String: String] = {
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        return environment
    }()

    private let process = Process()
    private let lock = NSLock()
    private var cancelled = false
    private let input: Data?
    private let maximumOutputSize: Int?

    init(_ executable: String, _ arguments: [String], directory: String?, input: Data?, maximumOutputSize: Int?) {
        self.input = input
        self.maximumOutputSize = maximumOutputSize
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        process.environment = Self.baseEnvironment
        process.standardInput = FileHandle.nullDevice
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if process.isRunning { process.terminate() }
    }

    func run() throws -> CommandOutput {
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = input == nil ? nil : Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        if let stdin {
            // A cancelled child may close stdin before the writer runs. Report EPIPE instead of killing the app.
            guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            process.standardInput = stdin
        }
        lock.lock()
        if cancelled {
            lock.unlock()
            throw CancellationError()
        }
        do { try process.run() }
        catch {
            lock.unlock()
            throw error
        }
        lock.unlock()

        // stderr must drain concurrently: a full error pipe can block stdout forever.
        let group = DispatchGroup()
        let capture = ErrorCapture()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            capture.data = stderr.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if let stdin, let input {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
                group.leave()
            }
        }
        var data = Data()
        var truncated = false
        while true {
            let chunk = stdout.fileHandleForReading.readData(ofLength: 64 * 1024)
            if chunk.isEmpty { break }
            if let maximumOutputSize, data.count + chunk.count > maximumOutputSize {
                data.append(chunk.prefix(maximumOutputSize - data.count))
                truncated = true
                if process.isRunning { process.terminate() }
                break
            }
            data.append(chunk)
        }
        try? stdout.fileHandleForReading.close()
        // A termination callback avoids run-loop polling delays in Foundation's waitUntilExit.
        exited.wait()
        group.wait()
        return CommandOutput(data: data, error: capture.data, status: process.terminationStatus, truncated: truncated)
    }
}
