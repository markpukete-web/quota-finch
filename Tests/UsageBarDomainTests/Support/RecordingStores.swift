import Foundation
import UsageBarDomain

public final class RecordingProviderStateStore: ProviderStateStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ProviderID: ProviderPollingState] = [:]
    public var saveCount = 0
    public var loadCount = 0
    public var loadAllCount = 0
    public var shouldThrowOnSave = false
    public var savedStates: [ProviderPollingState] = []

    public init(initial: [ProviderID: ProviderPollingState] = [:]) {
        self.storage = initial
    }

    public func load(_ provider: ProviderID) -> ProviderPollingState? {
        lock.lock()
        defer { lock.unlock() }
        loadCount += 1
        return storage[provider]
    }

    public func loadAll() -> [ProviderID: ProviderPollingState] {
        lock.lock()
        defer { lock.unlock() }
        loadAllCount += 1
        return storage
    }

    public func save(_ state: ProviderPollingState) throws {
        lock.lock()
        defer { lock.unlock() }
        saveCount += 1
        savedStates.append(state)
        if shouldThrowOnSave {
            throw POSIXError(.EIO)
        }
        storage[state.provider] = state
    }
}

public final class RecordingProviderSnapshotStore: ProviderSnapshotStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ProviderID: ProviderSnapshot] = [:]
    public var saveCount = 0
    public var loadCount = 0
    public var loadAllCount = 0
    public var shouldThrowOnSave = false
    public var savedSnapshots: [ProviderSnapshot] = []

    public init(initial: [ProviderID: ProviderSnapshot] = [:]) {
        self.storage = initial
    }

    public func load(_ provider: ProviderID) -> ProviderSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        loadCount += 1
        return storage[provider]
    }

    public func loadAll() -> [ProviderID: ProviderSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        loadAllCount += 1
        return storage
    }

    public func save(_ snapshot: ProviderSnapshot) throws {
        lock.lock()
        defer { lock.unlock() }
        saveCount += 1
        savedSnapshots.append(snapshot)
        if shouldThrowOnSave {
            throw POSIXError(.EIO)
        }
        storage[snapshot.provider] = snapshot
    }
}
