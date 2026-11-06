import Foundation
import CryptoKit

/// JSON values keep the transport independent of the app's presentation models.
public enum JSONValue: Codable, Sendable, Equatable {
    case object([String: JSONValue]), array([JSONValue]), string(String), number(Double), bool(Bool), null

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let result = try? value.decode(Bool.self) { self = .bool(result) }
        else if let result = try? value.decode(String.self) { self = .string(result) }
        else if let result = try? value.decode(Double.self) { self = .number(result) }
        else if let result = try? value.decode([JSONValue].self) { self = .array(result) }
        else { self = .object(try value.decode([String: JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .object(let result): try value.encode(result)
        case .array(let result): try value.encode(result)
        case .string(let result): try value.encode(result)
        case .number(let result): try value.encode(result)
        case .bool(let result): try value.encode(result)
        case .null: try value.encodeNil()
        }
    }
    public static func encode<T: Encodable>(_ value: T) throws -> Self {
        try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
    }
    public subscript(_ key: String) -> JSONValue? { if case .object(let map) = self { map[key] } else { nil } }
    public var string: String? { if case .string(let value) = self { value } else { nil } }
}

public struct ControlRequest: Codable, Sendable {
    public var version = 1
    public var operation: String
    public var arguments: [String: String]
    public var peerProcessID: Int32? = nil
    private enum CodingKeys: String, CodingKey { case version, operation, arguments }
    public init(_ operation: String, _ arguments: [String: String] = [:]) {
        self.operation = operation; self.arguments = arguments
    }
}

public struct ControlResponse: Codable, Sendable {
    public var ok: Bool
    public var result: JSONValue?
    public var error: String?
    public var code: String?
    public init(result: JSONValue = .null) { ok = true; self.result = result }
    public static func failure(_ message: String, code: String = "operation_failed") -> Self {
        var response = Self(); response.ok = false; response.error = message; response.code = code; return response
    }
}

public struct ControlError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum ControlPaths {
    public static var directory: URL {
        if let path = ProcessInfo.processInfo.environment["DEBRIEF_DATA_DIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Debrief", isDirectory: true)
    }
    public static func socketDirectory(for directory: URL) -> URL {
        // A short address also supports long user-selected data directories.
        let suffix = digest(Data(directory.standardizedFileURL.resolvingSymlinksInPath().path.utf8)).prefix(16)
        return URL(fileURLWithPath: "/tmp/debrief-\(getuid())-\(suffix)", isDirectory: true)
    }
    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    public static func preparePrivateDirectory(_ directory: URL) throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let attributes = try manager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o077 == 0 else {
            throw ControlError("Debrief's data and socket directories must be owned by this user and private (mode 700).")
        }
    }
}
