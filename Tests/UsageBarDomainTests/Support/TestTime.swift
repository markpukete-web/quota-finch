import Foundation
import UsageBarDomain

public final class TestWallClock: WallClock, @unchecked Sendable {
    private let lock = NSLock()
    private var currentDate: Date

    public init(_ initial: Date = Date()) {
        self.currentDate = initial
    }

    public var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return currentDate
    }

    public func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        currentDate = currentDate.addingTimeInterval(interval)
    }

    public func rewind(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        currentDate = currentDate.addingTimeInterval(-interval)
    }

    public func set(to date: Date) {
        lock.lock()
        defer { lock.unlock() }
        currentDate = date
    }
}

public final class TestSleeper: Sleeper, @unchecked Sendable {
    private struct PendingSleep {
        let id: UUID
        let deadline: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var currentTime: Duration = .zero
    private var pending: [PendingSleep] = []

    public init(initialTime: Duration = .zero) {
        self.currentTime = initialTime
    }

    public var now: Duration {
        lock.lock()
        defer { lock.unlock() }
        return currentTime
    }

    public var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    public func sleep(for duration: Duration) async throws {
        if duration <= .zero { return }

        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                defer { lock.unlock() }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let deadline = currentTime + duration
                pending.append(PendingSleep(id: id, deadline: deadline, continuation: continuation))
            }
        } onCancel: {
            self.cancel(id: id)
        }
    }

    private func cancel(id: UUID) {
        lock.lock()
        guard let index = pending.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let sleep = pending.remove(at: index)
        lock.unlock()
        sleep.continuation.resume(throwing: CancellationError())
    }

    public func advance(by duration: Duration) {
        lock.lock()
        currentTime = currentTime + duration
        let ready = pending.filter { $0.deadline <= currentTime }
        pending.removeAll { $0.deadline <= currentTime }
        lock.unlock()

        for sleep in ready {
            sleep.continuation.resume(returning: ())
        }
    }
}

/// Advances a `TestWallClock` 1.1 s on every sub-second sleep, so a loop that waits for the wall clock to pass a
/// deadline (the Antigravity readiness probe) ends without real waiting. Shared by the supervisor and force-refresh
/// tests.
final class PollingAdvanceSleeper: Sleeper, @unchecked Sendable {
    let clock: TestWallClock
    init(clock: TestWallClock) {
        self.clock = clock
    }
    func sleep(for duration: Duration) async throws {
        if duration < .seconds(1) {
            clock.advance(by: 1.1)
        } else {
            try await Task.sleep(for: duration)
        }
    }
}
