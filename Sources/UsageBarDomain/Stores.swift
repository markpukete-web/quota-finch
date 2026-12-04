import Foundation

/// Scheduling state that must survive a restart. Without it, quitting and
/// relaunching the LaunchAgent bypasses every `Retry-After` — the fail-open shape
/// the existing safety work exists to prevent.
///
/// **Carries no tokens, fingerprints, response bodies, account identifiers or
/// addresses.** Timestamps and a failure count.
public struct ProviderPollingState: Hashable, Sendable, Codable {
    public let provider: ProviderID
    /// Our generic backoff deadline.
    public var nextAttemptAt: Date?
    /// The provider's own Retry-After. Theirs, not ours.
    public var notBefore: Date?
    public var lastAttempt: Date?
    public var consecutiveFailures: Int

    public init(
        provider: ProviderID,
        nextAttemptAt: Date? = nil,
        notBefore: Date? = nil,
        lastAttempt: Date? = nil,
        consecutiveFailures: Int = 0
    ) {
        self.provider = provider
        self.nextAttemptAt = nextAttemptAt
        self.notBefore = notBefore
        self.lastAttempt = lastAttempt
        self.consecutiveFailures = consecutiveFailures
    }

    /// The later of the two: we may wait longer than a server asked, never less.
    public var effectiveDeadline: Date? {
        switch (nextAttemptAt, notBefore) {
        case (nil, nil): return nil
        case (let ours?, nil): return ours
        case (nil, let theirs?): return theirs
        case (let ours?, let theirs?): return max(ours, theirs)
        }
    }

    public static let maximumPlausibleDeadline: TimeInterval = 7 * 86_400
    public static let maximumFailureCount = 32

    /// Applied on every load from disk. A corrupt or hand-edited file must not be
    /// able to lock a provider out or feed nonsense into backoff arithmetic.
    public func sanitizedForLoad(now: Date) -> ProviderPollingState {
        func plausible(_ date: Date?) -> Date? {
            guard let date else { return nil }
            return date.timeIntervalSince(now) <= Self.maximumPlausibleDeadline ? date : nil
        }

        var copy = self
        copy.nextAttemptAt = plausible(nextAttemptAt)
        copy.notBefore = plausible(notBefore)
        // A future lastAttempt would hold the request floor closed across
        // restarts. Clamping to now costs one ordinary floor delay, which is the
        // safe direction to fail.
        if let lastAttempt, lastAttempt > now { copy.lastAttempt = now }
        copy.consecutiveFailures = min(max(consecutiveFailures, 0), Self.maximumFailureCount)
        return copy
    }
}

public protocol ProviderStateStore: Sendable {
    func load(_ provider: ProviderID) -> ProviderPollingState?
    func loadAll() -> [ProviderID: ProviderPollingState]
    func save(_ state: ProviderPollingState) throws
}

/// The coordinator lives in `UsageBarDomain` and cannot import `UsageBarRuntime`,
/// so the snapshot cache must be reachable through a domain protocol.
/// `FileSnapshotCache` conforms to this in Task 7.
public protocol ProviderSnapshotStore: Sendable {
    func load(_ provider: ProviderID) -> ProviderSnapshot?
    func loadAll() -> [ProviderID: ProviderSnapshot]
    func save(_ snapshot: ProviderSnapshot) throws
}

public final class InMemoryProviderStateStore: ProviderStateStore, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [ProviderID: ProviderPollingState] = [:]

    public init() {}

    public func load(_ provider: ProviderID) -> ProviderPollingState? {
        lock.lock(); defer { lock.unlock() }
        return states[provider]
    }

    public func loadAll() -> [ProviderID: ProviderPollingState] {
        lock.lock(); defer { lock.unlock() }
        return states
    }

    public func save(_ state: ProviderPollingState) throws {
        lock.lock(); defer { lock.unlock() }
        states[state.provider] = state
    }
}

public final class InMemoryProviderSnapshotStore: ProviderSnapshotStore, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [ProviderID: ProviderSnapshot] = [:]

    public init() {}

    public func load(_ provider: ProviderID) -> ProviderSnapshot? {
        lock.lock(); defer { lock.unlock() }
        return snapshots[provider]
    }

    public func loadAll() -> [ProviderID: ProviderSnapshot] {
        lock.lock(); defer { lock.unlock() }
        return snapshots
    }

    public func save(_ snapshot: ProviderSnapshot) throws {
        lock.lock(); defer { lock.unlock() }
        snapshots[snapshot.provider] = snapshot
    }
}
