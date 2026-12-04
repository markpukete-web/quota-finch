import Foundation
import UsageBarDomain

/// One file per provider. Not one keyed document: a single corrupt document would
/// stop every provider loading, which is the isolation this exists to provide.
///
/// A record's provider identity comes from its **filename**, and the body must
/// agree. Trusting the body alone would let a valid `claude.json` claiming Codex
/// populate the Codex slot, with directory enumeration order deciding the winner.
public final class FileProviderStateStore: ProviderStateStore, @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()
    private var states: [ProviderID: ProviderPollingState] = [:]
    private var persistError: String?

    public init(directory: URL, now: Date = Date()) throws {
        self.directory = directory
        try SecureFileStore.prepareDirectory(directory)
        self.states = try Self.readAll(from: directory, now: now)
    }

    /// A method, read under the lock. A `private(set) public var` would let a
    /// caller read it without one.
    public func lastPersistError() -> String? {
        lock.lock(); defer { lock.unlock() }
        return persistError
    }

    private static func url(for provider: ProviderID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(provider.rawValue).json")
    }

    private static func readAll(from directory: URL, now: Date) throws -> [ProviderID: ProviderPollingState] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)

        var loaded: [ProviderID: ProviderPollingState] = [:]
        for name in names where name.hasSuffix(".json") {
            // Identity comes from the filename, validated through the same grammar
            // every other identifier uses.
            let base = String(name.dropLast(".json".count))
            guard let expected = try? ProviderID(validating: base) else { continue }

            let url = directory.appendingPathComponent(name)
            guard
                let data = try? Data(contentsOf: url),
                let state = try? CacheCoding.decoder().decode(ProviderPollingState.self, from: data),
                state.provider == expected
            else { continue }

            loaded[expected] = state.sanitizedForLoad(now: now)
        }
        return loaded
    }

    public func load(_ provider: ProviderID) -> ProviderPollingState? {
        lock.lock(); defer { lock.unlock() }
        return states[provider]
    }

    public func loadAll() -> [ProviderID: ProviderPollingState] {
        lock.lock(); defer { lock.unlock() }
        return states
    }

    /// The write happens **under the lock**, so two concurrent saves for one
    /// provider cannot land on disk in the opposite order to the in-memory update.
    /// These files are tiny and written rarely; correctness beats the contention
    /// saved by releasing early.
    public func save(_ state: ProviderPollingState) throws {
        lock.lock()
        defer { lock.unlock() }
        states[state.provider] = state
        do {
            let data = try CacheCoding.encoder().encode(state)
            try SecureFileStore.write(data, to: Self.url(for: state.provider, in: directory))
            persistError = nil
        } catch {
            // Surfaced, not swallowed — but the in-memory state above still
            // stands, so backoff keeps working for this process.
            persistError = error.localizedDescription
            throw error
        }
    }
}
