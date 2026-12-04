import Foundation
import UsageBarDomain

/// Conforms to `ProviderSnapshotStore`, so the domain coordinator can use it
/// without importing `UsageBarRuntime`.
///
/// One file per provider, so a corrupt Codex cache cannot stop Claude and
/// Antigravity loading.
public final class FileSnapshotCache: ProviderSnapshotStore, @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()
    private var snapshots: [ProviderID: ProviderSnapshot] = [:]
    private var persistError: String?

    public init(directory: URL) throws {
        self.directory = directory
        try SecureFileStore.prepareDirectory(directory)
        self.snapshots = try Self.readAll(from: directory)
    }

    public func lastPersistError() -> String? {
        lock.lock(); defer { lock.unlock() }
        return persistError
    }

    private static func url(for provider: ProviderID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(provider.rawValue).json")
    }

    public static func hasDuplicateWindowIDs(_ windows: [UsageWindow]) -> Bool {
        var seen = Set<WindowID>()
        for window in windows {
            if !seen.insert(window.id).inserted {
                return true
            }
        }
        return false
    }

    private static func readAll(from directory: URL) throws -> [ProviderID: ProviderSnapshot] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)

        var loaded: [ProviderID: ProviderSnapshot] = [:]
        for name in names where name.hasSuffix(".json") {
            let base = String(name.dropLast(".json".count))
            guard let expected = try? ProviderID(validating: base) else { continue }

            let url = directory.appendingPathComponent(name)
            guard
                let data = try? Data(contentsOf: url),
                let snapshot = try? CacheCoding.decoder().decode(ProviderSnapshot.self, from: data),
                snapshot.provider == expected,
                !hasDuplicateWindowIDs(snapshot.windows)
            else { continue }

            loaded[expected] = snapshot
        }
        return loaded
    }

    public func load(_ provider: ProviderID) -> ProviderSnapshot? {
        lock.lock(); defer { lock.unlock() }
        return snapshots[provider]
    }

    public func loadAll() -> [ProviderID: ProviderSnapshot] {
        lock.lock(); defer { lock.unlock() }
        return snapshots
    }

    public func save(_ snapshot: ProviderSnapshot) throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            guard !Self.hasDuplicateWindowIDs(snapshot.windows) else {
                throw ReadFailure.invalidPayload("Cannot save snapshot with duplicate window IDs")
            }
            // Encode first, then keep what the encoding actually represents — so the
            // live value and the value a restart would load are identical. Storing the
            // unrounded original would let a number change under the UI at restart.
            let data = try CacheCoding.encoder().encode(snapshot)
            let normalised = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: data)
            try SecureFileStore.write(data, to: Self.url(for: snapshot.provider, in: directory))
            snapshots[snapshot.provider] = normalised
            persistError = nil
        } catch {
            persistError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw error
        }
    }
}
