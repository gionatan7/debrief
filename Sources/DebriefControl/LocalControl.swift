import Darwin
import Foundation

/// Bounded JSON messages over a local socket; both peers must be the current user.
public enum LocalControl {
    public static let maximumMessage = 1_048_576

    private static func address(_ path: String) throws -> sockaddr_un {
        var value = sockaddr_un()
        value.sun_family = sa_family_t(AF_UNIX)
        value.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: value.sun_path) else { throw ControlError("Socket address is too long.") }
        withUnsafeMutableBytes(of: &value.sun_path) { $0.copyBytes(from: bytes) }
        return value
    }

    static func configure(_ descriptor: Int32) throws {
        var enabled: Int32 = 1
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw ControlError("Couldn't configure the local connection.") }
    }
    static func checkPeer(_ descriptor: Int32) throws {
        var user: uid_t = 0, group: gid_t = 0
        guard getpeereid(descriptor, &user, &group) == 0, user == geteuid() else { throw ControlError("Only the same macOS user may control Debrief.") }
    }
    static func receive(_ descriptor: Int32) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let length = read(descriptor, &buffer, buffer.count)
            if length < 0 && errno == EINTR { continue }
            guard length > 0 else { throw ControlError("Connection ended or timed out. A submitted change may have completed; inspect its state before retrying.") }
            result.append(contentsOf: buffer.prefix(length))
            guard result.count <= maximumMessage else { throw ControlError("Response exceeds 1 MiB. Request a smaller page.") }
            if let end = result.firstIndex(of: 10) {
                guard end == result.index(before: result.endIndex) else { throw ControlError("Expected one JSON message per connection.") }
                return Data(result[..<end])
            }
        }
    }
    static func send(_ data: Data, _ descriptor: Int32) throws {
        guard data.count < maximumMessage else { throw ControlError("Message exceeds 1 MiB. Request a smaller page.") }
        try (data + Data([10])).withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let length = write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if length < 0 && errno == EINTR { continue }
                guard length > 0 else { throw ControlError("Couldn't deliver the response. Inspect state before retrying a mutation.") }
                offset += length
            }
        }
    }
    public static func request(_ request: ControlRequest, directory: URL = ControlPaths.directory) throws -> ControlResponse {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ControlError("Couldn't create a local connection.") }
        defer { close(descriptor) }
        try configure(descriptor)
        var target = try address(ControlPaths.socketDirectory(for: directory).appendingPathComponent("control.sock").path)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            if errno == EACCES || errno == EPERM { throw ControlError("Permission denied. Request execution approval outside the agent sandbox; do not bypass it or rebuild as a workaround.") }
            throw ControlError("Debrief is unavailable. Run debrief launch, then status. App and CLI must use the same DEBRIEF_DATA_DIR.")
        }
        try checkPeer(descriptor)
        try send(JSONEncoder().encode(request), descriptor)
        return try JSONDecoder().decode(ControlResponse.self, from: receive(descriptor))
    }

    static func listen(at url: URL) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ControlError("Couldn't create Debrief's control socket.") }
        do {
            try configure(descriptor)
            var target = try address(url.path)
            let bound = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard bound == 0, chmod(url.path, 0o600) == 0, Darwin.listen(descriptor, 8) == 0 else {
                throw ControlError("Couldn't bind the private control socket. Another instance may own this data directory.")
            }
            return descriptor
        } catch { close(descriptor); throw error }
    }

    static func isStale(_ url: URL) throws -> Bool {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ControlError("Couldn't inspect the existing socket.") }
        defer { close(descriptor) }
        try configure(descriptor)
        var target = try address(url.path)
        let result = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if result == 0 { return false }
        guard errno == ECONNREFUSED else { throw ControlError("The existing socket could not be verified as stale. Nothing was removed.") }
        return true
    }
}

/// Socket IO stays off the main actor; app actions execute through one shared async handler.
public final class ControlServer: @unchecked Sendable {
    private let descriptor: Int32
    private let socketURL: URL
    private let inode: UInt64
    private let lockDescriptor: Int32
    private let connections = DispatchSemaphore(value: 8)

    public init(directory: URL, handler: @escaping @Sendable (ControlRequest) async -> ControlResponse) throws {
        try ControlPaths.preparePrivateDirectory(directory)
        let socketDirectory = ControlPaths.socketDirectory(for: directory)
        try ControlPaths.preparePrivateDirectory(socketDirectory)
        // Hold exclusive ownership through stale cleanup and the entire server lifetime.
        let lock = open(socketDirectory.appendingPathComponent("control.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw ControlError("Couldn't open the private control lock.") }
        var owned = false
        defer { if !owned { close(lock) } }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_uid == geteuid(), (info.st_mode & S_IFMT) == S_IFREG,
              (info.st_mode & 0o077) == 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw ControlError("Debrief is already running with this data directory, or its control lock is unavailable.")
        }
        socketURL = socketDirectory.appendingPathComponent("control.sock")
        if FileManager.default.fileExists(atPath: socketURL.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: socketURL.path)
            guard attributes[.type] as? FileAttributeType == .typeSocket,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                throw ControlError("An unexpected file occupies the control socket address.")
            }
            if try !LocalControl.isStale(socketURL) {
                throw ControlError("Debrief is already running with this data directory.")
            }
            try FileManager.default.removeItem(at: socketURL)
        }
        descriptor = try LocalControl.listen(at: socketURL)
        inode = (try FileManager.default.attributesOfItem(atPath: socketURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        lockDescriptor = lock
        owned = true
        let descriptor = descriptor, connections = connections
        DispatchQueue.global(qos: .utility).async {
            while true {
                let client = accept(descriptor, nil, nil)
                if client < 0 { if errno == EINTR { continue }; break }
                connections.wait()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { close(client); connections.signal() }
                    do {
                        try LocalControl.configure(client)
                        try LocalControl.checkPeer(client)
                        var request = try JSONDecoder().decode(ControlRequest.self, from: LocalControl.receive(client))
                        var peer: pid_t = 0
                        var size = socklen_t(MemoryLayout<pid_t>.size)
                        if getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0 { request.peerProcessID = peer }
                        let authenticatedRequest = request
                        let box = ResponseBox()
                        let ready = DispatchSemaphore(value: 0)
                        Task { box.response = await handler(authenticatedRequest); ready.signal() }
                        ready.wait()
                        let encoder = JSONEncoder()
                        let encoded = try encoder.encode(box.response ?? .failure("Missing response."))
                        if encoded.count >= LocalControl.maximumMessage {
                            try LocalControl.send(encoder.encode(ControlResponse.failure("Response exceeds 1 MiB. Use a smaller page.", code: "page_too_large")), client)
                        } else { try LocalControl.send(encoded, client) }
                    } catch {
                        if let data = try? JSONEncoder().encode(ControlResponse.failure(error.localizedDescription, code: "connection_error")) { try? LocalControl.send(data, client) }
                    }
                }
            }
        }
    }
    deinit {
        shutdown(descriptor, SHUT_RDWR); close(descriptor)
        let current = (try? FileManager.default.attributesOfItem(atPath: socketURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        if current == inode { try? FileManager.default.removeItem(at: socketURL) }
        flock(lockDescriptor, LOCK_UN)
        close(lockDescriptor)
    }
}

private final class ResponseBox: @unchecked Sendable {
    // The producer finishes before the IO thread's semaphore wait returns.
    var response: ControlResponse?
}
