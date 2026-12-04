import Foundation
import os

/// Thread-safe process-local tracker for system sleep state.
///
/// Implements the September 19 dark-wake behavior contract:
/// - Process launch seeds state as `awake` (allowing startup reads despite uncertain sleep state).
/// - System will-sleep sets state to `sleeping`.
/// - System did-wake sets state to `awake`.
public final class SystemSleepState: Sendable {
    private let isSleeping: OSAllocatedUnfairLock<Bool>

    public init(initiallySleeping: Bool = false) {
        self.isSleeping = OSAllocatedUnfairLock(initialState: initiallySleeping)
    }

    /// Returns true if automatic reads are allowed (i.e. system is awake).
    public var automaticReadsAllowed: Bool {
        !isSleeping.withLock { $0 }
    }

    /// Sets the state to sleeping. Synchronous, does not await.
    public func systemWillSleep() {
        isSleeping.withLock { $0 = true }
    }

    /// Sets the state to awake. Synchronous, does not await.
    public func systemDidWake() {
        isSleeping.withLock { $0 = false }
    }
}
