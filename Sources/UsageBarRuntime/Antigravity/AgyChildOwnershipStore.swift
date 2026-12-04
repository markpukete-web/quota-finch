import Foundation
import UsageBarDomain

public struct AgyChildRecord: Codable, Equatable, Sendable {
    public let version: Int
    public let pid: pid_t
    public let startTimeMicros: Int64
    public let executablePath: String

    public init(pid: pid_t, startTimeMicros: Int64, executablePath: String) {
        self.version = 1
        self.pid = pid
        self.startTimeMicros = startTimeMicros
        self.executablePath = executablePath
    }
}

public protocol AgyChildOwnershipStoring: Sendable {
    func save(_ record: AgyChildRecord) throws
    func load() -> AgyChildRecord?
    func delete()
}

/// Persists the ownership record of the spawned `agy` child to `agy-child.json`.
///
/// Written with mode `0600` via `SecureFileStore` so other local users cannot inspect or mutate it.
/// If a record is malformed, has an unknown schema version, or fails decoding, it is discarded
/// and deleted immediately to prevent unauthorised or mistaken process signalling.
public final class AgyChildOwnershipStore: AgyChildOwnershipStoring, Sendable {
    private let fileURL: URL

    public init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("agy-child.json")
    }

    public func save(_ record: AgyChildRecord) throws {
        let encoder = JSONEncoder()
        let data = try encoder.encode(record)
        try SecureFileStore.write(data, to: fileURL)
    }

    public func load() -> AgyChildRecord? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let record = try JSONDecoder().decode(AgyChildRecord.self, from: data)
            guard record.version == 1 else {
                try? FileManager.default.removeItem(at: fileURL)
                return nil
            }
            return record
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
    }

    public func delete() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
