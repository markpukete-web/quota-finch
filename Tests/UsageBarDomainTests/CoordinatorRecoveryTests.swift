import Foundation
import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

/// Ordinary waits support cancellation; all waits have an independent two-second escape. No test uses an
/// unbounded latch or relies on advancing the coordinator's own timeout to release a reader.
private final class RecoveryGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    var pending: Int { lock.lock(); defer { lock.unlock() }; return waiters.count }
    func open() {
        lock.lock(); opened = true; let list = Array(waiters.values); waiters.removeAll(); lock.unlock()
        list.forEach { $0.resume() }
    }
    private func finish(_ id: UUID, error: Error) {
        lock.lock(); let continuation = waiters.removeValue(forKey: id); lock.unlock()
        continuation?.resume(throwing: error)
    }
    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await register(id, checksCancellation: true)
        } onCancel: { self.finish(id, error: CancellationError()) }
    }
    // Only the stale-timer fixture uses this: cancellation must not release its deliberate
    // dispatch hold before the replacement exists. It still has the independent 2s escape.
    func waitIgnoringCancellation() async throws { try await register(UUID(), checksCancellation: false) }
    private func register(_ id: UUID, checksCancellation: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if checksCancellation && Task.isCancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
            if opened { lock.unlock(); continuation.resume(); return }
            waiters[id] = continuation; lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.finish(id, error: TestDeadline())
            }
        }
    }
}
private struct TestDeadline: Error {}
private struct UnknownReadError: Error {}

private final class RecoveryReader: UsageReader, @unchecked Sendable {
    struct Step {
        let result: Result<ProviderReading, Error>
        var gate: RecoveryGate? = nil
        var ignoreCancellation = false
    }
    let descriptor: ReaderDescriptor
    private let lock = NSLock()
    private let steps: [Step]
    private var count = 0
    var readCount: Int { lock.lock(); defer { lock.unlock() }; return count }
    init(_ descriptor: ReaderDescriptor, _ steps: [Step]) { self.descriptor = descriptor; self.steps = steps }
    private func next() -> Step {
        lock.lock(); defer { lock.unlock() }
        let index = count; count += 1
        // Finite fallback even if the production budget is disabled: never endlessly fail.
        return index < steps.count ? steps[index] : Step(result: .success(ProviderReading(windows: [], pools: [])))
    }
    func read() async throws -> ProviderReading {
        let step = next()
        if let gate = step.gate {
            do { try await gate.wait() }
            catch { if !step.ignoreCancellation { throw error } }
        }
        return try step.result.get()
    }
    func read(intent: Intent) async throws -> ProviderReading { try await read() }
}

private final class RecoverySleeper: Sleeper, @unchecked Sendable {
    let base = TestSleeper()
    private let lock = NSLock()
    private var values: [Duration] = []
    private var failFirst: Bool
    private let failureGate: RecoveryGate?
    init(failFirst: Bool = false, failureGate: RecoveryGate? = nil) {
        self.failFirst = failFirst; self.failureGate = failureGate
    }
    var durations: [Duration] { lock.lock(); defer { lock.unlock() }; return values }
    private func record(_ d: Duration) { lock.lock(); values.append(d); lock.unlock() }
    private func shouldFail() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let result = failFirst; failFirst = false; return result
    }
    func sleep(for duration: Duration) async throws {
        record(duration)
        if shouldFail() {
            if let failureGate { try await failureGate.waitIgnoringCancellation() }
            throw UnknownReadError()
        }
        try await base.sleep(for: duration)
    }
}

@MainActor
final class CoordinatorRecoveryTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    private let good = ProviderReading(windows: [], pools: [])
    private func descriptor(_ id: ProviderID = .claude, floor: TimeInterval = 10) throws -> ReaderDescriptor {
        let pool: QuotaPool? = {
            switch id {
            case .claude: return ClaudeUsageDecoder.subscriptionPoolID
            case .codex: return CodexUsageDecoder.subscriptionPoolID
            case .antigravity: return try? QuotaPool(validating: "gemini")
            default: return nil
            }
        }()
        return try ReaderDescriptor(
            provider: id,
            presentation: ProviderPresentation(
                displayName: "Test",
                compactLabel: "T",
                accessibilityName: "Test",
                corePool: pool
            ),
            source: SourceID(validating: "test.recovery"),
            sourceDisplayName: "Synthetic",
            cost: .free,
            pollInterval: 300,
            minimumInterval: floor
        )
    }
    @MainActor private final class Environment {
        let coordinator: UsageCoordinator
        let registry: ProviderRegistry
        let clock: TestWallClock
        let sleep: RecoverySleeper
        let diagnostics = RecordingDiagnostics()
        var owner: CoordinatorStatusItem?
        init(
            readers: [RecoveryReader],
            now: Date,
            state: ProviderPollingState? = nil,
            snapshot: ProviderSnapshot? = nil,
            sleep: RecoverySleeper = RecoverySleeper(),
            sleepState: SystemSleepState? = nil,
            notificationCenter: NotificationCenter = NotificationCenter()
        ) throws {
            self.sleep = sleep
            clock = TestWallClock(now)
            registry = try ProviderRegistry(readers: readers, pinned: readers.map { $0.descriptor.provider })
            let store = InMemoryProviderStateStore()
            if let state { try store.save(state) }
            let snapStore = InMemoryProviderSnapshotStore()
            if let snapshot { try snapStore.save(snapshot) }
            coordinator = try UsageCoordinator(
                registry: registry,
                stateStore: store,
                snapshotStore: snapStore,
                wallClock: clock,
                sleeper: SystemSleeper(),
                diagnostics: diagnostics,
                timeout: .seconds(3),
                automaticReadsAllowed: sleepState.map { s in { s.automaticReadsAllowed } }
            )
            owner = CoordinatorStatusItem(
                coordinator: coordinator,
                registry: registry,
                clock: clock,
                sleeper: sleep,
                notificationCenter: notificationCenter,
                systemSleepState: sleepState,
                createStatusItem: false,
                startTimer: false,
                startObservation: false
            )
        }
        func advance(_ seconds: TimeInterval) { clock.advance(by: seconds); sleep.base.advance(by: .seconds(seconds)) }
    }
    private func eventually(_ message: String = "condition", _ condition: @MainActor () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(1)
        while !(await condition()), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(1)) }
        guard await condition() else { XCTFail("Timed out waiting for \(message)"); throw TestDeadline() }
    }

    func testOwnedOverlapCoalescesAndHealthyReadStopsWithoutSecondRead() async throws {
        let gate = RecoveryGate()
        let reader = RecoveryReader(try descriptor(), [.init(result: .success(good), gate: gate)])
        let e = try Environment(readers: [reader], now: epoch)
        defer { gate.open(); e.owner = nil }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually("owned reader entered") { gate.pending == 1 }
        let generation = e.owner!.pendingRecoveryGeneration(for: .claude)
        e.owner!.refreshAfterConnectivityGap()
        XCTAssertEqual(e.owner!.pendingRecoveryGeneration(for: .claude), generation)
        XCTAssertEqual(e.owner!.pendingRecoveryBudget(for: .claude), 2)
        XCTAssertEqual(gate.pending, 1, "Coalescing must not cancel owned read")
        gate.open()
        try await eventually("healthy request finishes") { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertTrue(e.sleep.durations.isEmpty, "Healthy completion must not schedule unconditional retry")
    }

    private func betweenDenialAndSubscription(fails: Bool) async throws {
        let readGate = RecoveryGate(), subscribeGate = RecoveryGate()
        let first: Result<ProviderReading, Error> = fails ? .failure(ReadFailure.transport("external failure")) : .success(good)
        let reader = RecoveryReader(try descriptor(), [.init(result: first, gate: readGate)])
        let e = try Environment(readers: [reader], now: epoch)
        let external = Task { await e.coordinator.refreshOne(.claude, intent: .scheduled) }
        defer { external.cancel(); readGate.open(); subscribeGate.open(); e.owner = nil }
        try await eventually("external entered") { readGate.pending == 1 }
        e.owner!.recoveryBeforeObserve = { try? await subscribeGate.wait() }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually("denied but subscription held") { subscribeGate.pending == 1 }
        e.clock.advance(by: 20) // old event/attempt floor is already past; completion floor must start now
        readGate.open()
        let result = await external.value
        guard case .completed(let terminal) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(terminal.lastCompleted, epoch.addingTimeInterval(20))
        subscribeGate.open() // completion is proven committed BEFORE observe may register
        if fails {
            try await eventually("completion-floor timer") { e.sleep.base.pendingCount == 1 }
            XCTAssertEqual(e.sleep.durations, [.seconds(10)], "Must schedule once from eventual completion; admission must not mask an early timer")
            XCTAssertEqual(e.owner!.pendingRecoveryBudget(for: .claude), 2)
            e.advance(9); XCTAssertEqual(reader.readCount, 1)
            e.advance(1)
            try await eventually("recovery success") { !e.owner!.isRecoveryPending }
            XCTAssertEqual(reader.readCount, 2)
        } else {
            try await eventually("initial live observation clears request") { !e.owner!.isRecoveryPending }
            XCTAssertEqual(reader.readCount, 1)
            XCTAssertTrue(e.sleep.durations.isEmpty)
        }
    }
    func testInitialSnapshotSuccessBetweenDenialAndSubscription() async throws { try await betweenDenialAndSubscription(fails: false) }
    func testInitialSnapshotFailureBetweenDenialAndSubscriptionUsesCompletionFloor() async throws { try await betweenDenialAndSubscription(fails: true) }

    func testMovedExternalCompletionCausesRenewedDenialWithoutSpendingBudget() async throws {
        let externalGate = RecoveryGate()
        let reader = RecoveryReader(try descriptor(), [.init(result: .success(good)), .init(result: .failure(ReadFailure.transport("late")), gate: externalGate)])
        let e = try Environment(readers: [reader], now: epoch)
        defer { externalGate.open(); e.owner = nil }
        _ = await e.coordinator.refreshOne(.claude)
        e.owner!.refreshAfterConnectivityGap()
        try await eventually("initial floor sleep") { e.sleep.base.pendingCount == 1 }
        e.clock.advance(by: 10) // do not wake recovery timer yet
        let external = Task { await e.coordinator.refreshOne(.claude) }
        defer { external.cancel() }
        try await eventually("second external read") { externalGate.pending == 1 }
        e.clock.advance(by: 5); externalGate.open()
        _ = await external.value // new completion at t15 moves wake floor to25
        e.sleep.base.advance(by: .seconds(10)) // old timer wakes at wall15, is denied again
        try await eventually("renewed floor sleep") { e.sleep.durations.count == 2 && e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e.sleep.durations, [.seconds(10), .seconds(10)])
        XCTAssertEqual(e.owner!.pendingRecoveryBudget(for: .claude), 2)
        e.advance(9); XCTAssertEqual(reader.readCount, 2)
        e.advance(1)
        try await eventually("pending request survives denial") { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 3)
    }

    func testOwnedFailureSchedulesExactlyItsLaterCompletionFloor() async throws {
        let gate = RecoveryGate()
        let reader = RecoveryReader(try descriptor(), [.init(result: .failure(ReadFailure.invalidPayload("owned late failure")), gate: gate)])
        let e = try Environment(readers: [reader], now: epoch)
        defer { gate.open(); e.owner = nil }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually { gate.pending == 1 }
        e.clock.advance(by: 20); gate.open()
        try await eventually { e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e.sleep.durations, [.seconds(10)], "No early timer masked by later actor admission")
        XCTAssertEqual(e.owner!.pendingRecoveryBudget(for: .claude), 1)
        e.advance(10)
        try await eventually { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testPerProviderRateLimitAndHealthyProviderAreIndependent() async throws {
        let limited = RecoveryReader(try descriptor(.claude, floor: 10), [.init(result: .failure(ReadFailure.rateLimited(until: epoch.addingTimeInterval(40))))])
        let healthy = RecoveryReader(try descriptor(.antigravity, floor: 5), [.init(result: .success(good))])
        let e = try Environment(readers: [limited, healthy], now: epoch)
        defer { e.owner = nil }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually("rate-limit timer and healthy done") { e.sleep.base.pendingCount == 1 && !e.owner!.isRecoveryPending(for: .antigravity) }
        XCTAssertEqual(e.sleep.durations.last, .seconds(40))
        XCTAssertEqual(e.owner!.pendingRecoveryBudget(for: .claude), 1)
        e.advance(39); XCTAssertEqual(limited.readCount, 1); XCTAssertEqual(healthy.readCount, 1)
        e.advance(1)
        try await eventually { !e.owner!.isRecoveryPending }
        XCTAssertEqual(limited.readCount, 2); XCTAssertEqual(healthy.readCount, 1)
    }

    func testLargeProviderDeadlineUsesFiniteChunksWithoutShorteningRateLimit() async throws {
        let deadline = epoch.addingTimeInterval(10_000_000_000)
        let reader = RecoveryReader(try descriptor(), [.init(result: .failure(ReadFailure.rateLimited(until: deadline)))])
        let e = try Environment(readers: [reader], now: epoch)
        defer { e.owner = nil }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually { e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e.sleep.durations.last, .seconds(86_400))
        e.advance(86_400)
        try await eventually { e.sleep.durations.count == 2 && e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(reader.readCount, 1, "Chunk wake must not bypass true provider deadline")
        let state = await e.coordinator.states()[.claude]
        XCTAssertEqual(state?.notBefore, deadline)
    }

    func testExternalCancellationUsesCommittedIdleAndEventualCompletionFloor() async throws {
        let gate = RecoveryGate(), observed = RecoveryGate()
        let reader = RecoveryReader(try descriptor(), [.init(result: .success(good), gate: gate, ignoreCancellation: true)])
        let e = try Environment(readers: [reader], now: epoch)
        let external = Task { await e.coordinator.refreshOne(.claude) }
        defer { external.cancel(); gate.open(); observed.open(); e.owner = nil }
        try await eventually { gate.pending == 1 }
        e.owner!.recoveryDidObserve = { observed.open() }
        e.owner!.refreshAfterConnectivityGap()
        try await observed.wait() // actual registration, not a sleep guessing subscription order
        e.clock.advance(by: 20); external.cancel()
        let result = await external.value
        XCTAssertEqual(result, .cancelled, "Owner cancellation wins even if reader returns success")
        let state = await e.coordinator.states()[.claude]
        XCTAssertEqual(state?.status, .idle)
        try await eventually { e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e.sleep.durations.last, .seconds(10))
        e.advance(10)
        try await eventually { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testZeroFloorBudgetStopsBeforeFiniteHeldThirdRead() async throws {
        let third = RecoveryGate()
        let reader = RecoveryReader(try descriptor(floor: 0), [.init(result: .failure(ReadFailure.invalidPayload("one"))), .init(result: .failure(ReadFailure.invalidPayload("two"))), .init(result: .success(good), gate: third)])
        let e = try Environment(readers: [reader], now: epoch)
        defer { third.open(); e.owner = nil }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually("budget terminal or mutant third entry") { !e.owner!.isRecoveryPending || third.pending == 1 }
        XCTAssertEqual(reader.readCount, 2)
        XCTAssertFalse(e.owner!.isRecoveryPending)
        XCTAssertEqual(third.pending, 0, "Budget mutant has a finite held third read, never a hot failure loop")
    }

    func testFreshEventAfterSuccessQueuesNewFloorRespectingRequest() async throws {
        let reader = RecoveryReader(try descriptor(), [.init(result: .success(good))])
        let e = try Environment(readers: [reader], now: epoch)
        defer { e.owner = nil }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually { !e.owner!.isRecoveryPending }
        e.advance(3); e.owner!.refreshAfterConnectivityGap()
        try await eventually { e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e.sleep.durations.last, .seconds(7)); XCTAssertEqual(reader.readCount, 1)
        e.advance(7)
        try await eventually { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testOwnerDeallocatesWhileSubscribedExternalFlightRemainsHeld() async throws {
        let gate = RecoveryGate(), observed = RecoveryGate()
        let reader = RecoveryReader(try descriptor(), [.init(result: .success(good), gate: gate)])
        let e = try Environment(readers: [reader], now: epoch)
        let external = Task { await e.coordinator.refreshOne(.claude) }
        defer { external.cancel(); gate.open(); observed.open(); e.owner = nil }
        try await eventually { gate.pending == 1 }
        e.owner!.recoveryDidObserve = { observed.open() }
        e.owner!.refreshAfterConnectivityGap(); try await observed.wait()
        weak var owner = e.owner; e.owner = nil
        try await eventually("owner released during actual stream wait") { owner == nil }
        XCTAssertEqual(gate.pending, 1, "External read still held when owner teardown succeeds")
        gate.open(); _ = await external.value
    }

    func testDeinitCancelsRegisteredTimerBeforeAdvancingTime() async throws {
        let reader = RecoveryReader(try descriptor(), [])
        let e = try Environment(readers: [reader], now: epoch, state: ProviderPollingState(provider: .claude, lastAttempt: epoch))
        defer { e.owner = nil; e.sleep.base.advance(by: .seconds(100)) }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually { e.sleep.base.pendingCount == 1 }
        weak var owner = e.owner; e.owner = nil
        try await eventually { owner == nil }
        try await eventually("timer cancellation removes pending sleep without clock advance") { e.sleep.base.pendingCount == 0 }
        XCTAssertEqual(reader.readCount, 0)
    }

    func testCancellationAfterTimerResumePreventsDispatchWithLiveOwner() async throws {
        let reader = RecoveryReader(try descriptor(), [])
        let callback = RecoveryGate()
        let e = try Environment(readers: [reader], now: epoch, state: ProviderPollingState(provider: .claude, lastAttempt: epoch))
        defer { callback.open(); e.owner = nil }
        e.owner!.recoveryBeforeTimerDispatch = {
            withUnsafeCurrentTask { $0?.cancel() }
            callback.open()
        }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually { e.sleep.base.pendingCount == 1 }
        let timer = e.owner!.pendingRecoveryTimer(for: .claude)!
        e.advance(10); try await callback.wait()
        await timer.value
        XCTAssertNotNil(e.owner!.pendingRecoveryTimer(for: .claude), "Cancelled callback must not clear its handle or dispatch")
        XCTAssertEqual(reader.readCount, 0, "Live owner and matching generation do not mask the cancelled-task guard")
        e.owner!.clearRecovery(for: .claude)
    }

    func testStaleResumedTimerCannotDispatchReplacementGeneration() async throws {
        let reader = RecoveryReader(try descriptor(), [])
        let callback = RecoveryGate(), release = RecoveryGate()
        let e = try Environment(readers: [reader], now: epoch, state: ProviderPollingState(provider: .claude, lastAttempt: epoch))
        defer { callback.open(); release.open(); e.owner = nil }
        e.owner!.recoveryBeforeTimerDispatch = { callback.open(); try? await release.waitIgnoringCancellation() }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually { e.sleep.base.pendingCount == 1 }
        let oldTimer = e.owner!.pendingRecoveryTimer(for: .claude)!
        e.advance(10); try await callback.wait()
        let old = e.owner!.pendingRecoveryGeneration(for: .claude)
        _ = await e.coordinator.refreshOne(.claude) // new completion makes the replacement request wait
        e.owner!.clearRecovery(for: .claude)
        e.owner!.recoveryBeforeTimerDispatch = nil
        e.owner!.refreshAfterConnectivityGap()
        try await eventually { e.sleep.base.pendingCount == 1 }
        let replacement = e.owner!.pendingRecoveryGeneration(for: .claude)
        release.open()
        await oldTimer.value
        XCTAssertNotEqual(replacement, old)
        XCTAssertEqual(e.owner!.pendingRecoveryGeneration(for: .claude), replacement)
        XCTAssertNotNil(e.owner!.pendingRecoveryTimer(for: .claude), "Old callback cannot clear the replacement timer")
        XCTAssertEqual(reader.readCount, 1)
    }

    func testTypedDeniedResultCarriesAdmissionSnapshot() async throws {
        let reader = RecoveryReader(try descriptor(), [.init(result: .success(good))])
        let e = try Environment(readers: [reader], now: epoch)
        defer { e.owner = nil }
        let first = await e.coordinator.refreshOne(.claude)
        guard case .completed(let committed) = first else { return XCTFail("\(first)") }
        let denied = await e.coordinator.refreshOne(.claude, intent: .wake)
        XCTAssertEqual(denied, .denied(.minimumInterval(until: epoch.addingTimeInterval(10)), state: committed))
        XCTAssertEqual(reader.readCount, 1)
    }

    func testUnexpectedSleeperFailureClearsEntryAndFreshEventCanRecover() async throws {
        let reader = RecoveryReader(try descriptor(), [])
        let e = try Environment(readers: [reader], now: epoch,
                                state: ProviderPollingState(provider: .claude, lastAttempt: epoch),
                                sleep: RecoverySleeper(failFirst: true))
        defer { e.owner = nil }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually("unexpected timer failure clears request") { !e.owner!.isRecoveryPending }
        try await eventually("neutral timer diagnostic") { e.diagnostics.events.count == 1 }
        XCTAssertEqual(e.diagnostics.events, [.failure(.claude, reason: .unknown, detail: "Connectivity recovery timer failed")])
        e.advance(10); e.owner!.refreshAfterConnectivityGap()
        try await eventually { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 1)
    }

    func testUnexpectedStaleSleeperFailureCannotClearReplacementRequest() async throws {
        let failureGate = RecoveryGate()
        let reader = RecoveryReader(try descriptor(), [])
        let e = try Environment(readers: [reader], now: epoch,
                                state: ProviderPollingState(provider: .claude, lastAttempt: epoch),
                                sleep: RecoverySleeper(failFirst: true, failureGate: failureGate))
        defer { failureGate.open(); e.owner = nil }
        e.owner!.refreshAfterConnectivityGap()
        try await eventually { failureGate.pending == 1 }
        let oldTimer = e.owner!.pendingRecoveryTimer(for: .claude)!
        e.owner!.clearRecovery(for: .claude); e.owner!.refreshAfterConnectivityGap()
        try await eventually { e.sleep.base.pendingCount == 1 }
        let replacement = e.owner!.pendingRecoveryGeneration(for: .claude)
        failureGate.open(); await oldTimer.value
        XCTAssertEqual(e.owner!.pendingRecoveryGeneration(for: .claude), replacement)
        XCTAssertNotNil(e.owner!.pendingRecoveryTimer(for: .claude))
        XCTAssertTrue(e.diagnostics.events.isEmpty, "Stale failure must not diagnose the replacement request")
        e.advance(10)
        try await eventually { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 1)
    }

    func testTypedRefreshResultsDistinguishEarlyCancellationUnregisteredAndCompletedBranches() async throws {
        let results: [Result<ProviderReading, Error>] = [.success(good), .failure(TimeoutError()), .failure(CancellationError()), .failure(ReadFailure.transport("transport")), .failure(ReadFailure.invalidPayload("invalid")), .failure(ReadFailure.unsupportedPayload("unsupported")), .failure(ReadFailure.unavailable(.credentialUnreadable)), .failure(ReadFailure.authenticationRequired(remedy: "sign in")), .failure(ReadFailure.rateLimited(until: epoch)), .failure(UnknownReadError())]
        for result in results {
            let reader = RecoveryReader(try descriptor(floor: 0), [.init(result: result)])
            let e = try Environment(readers: [reader], now: epoch)
            defer { e.owner = nil }
            let missing = await e.coordinator.refreshOne(.codex)
            XCTAssertEqual(missing, .unregistered)
            let cancelled = Task { withUnsafeCurrentTask { $0?.cancel() }; return await e.coordinator.refreshOne(.claude) }
            let cancelledResult = await cancelled.value
            XCTAssertEqual(cancelledResult, .cancelled); XCTAssertEqual(reader.readCount, 0)
            let completed = await e.coordinator.refreshOne(.claude)
            guard case .completed(let state) = completed else { XCTFail("Expected completed, got \(completed)"); continue }
            let committed = await e.coordinator.states()[.claude]
            XCTAssertEqual(state, committed); XCTAssertEqual(state.lastCompleted, epoch)
            XCTAssertNil(state.flight)
        }
    }

    func testRecoveryRetryArmedWhileAwakeClearedWhenSleepIntervenesBeforeSleeperReleases() async throws {
        let sleepState = SystemSleepState()
        let notificationCenter = NotificationCenter()
        let reader = RecoveryReader(try descriptor(floor: 10), [.init(result: .success(good))])
        // Pre-seed state with lastAttempt = epoch, so initial wake recovery is denied with minimumInterval floor
        let initialPolling = ProviderPollingState(provider: .claude, lastAttempt: epoch)
        let e = try Environment(
            readers: [reader],
            now: epoch,
            state: initialPolling,
            sleepState: sleepState,
            notificationCenter: notificationCenter
        )
        defer { e.sleep.base.advance(by: .seconds(300)); e.owner = nil }

        // Trigger recovery while awake
        e.owner!.refreshAfterConnectivityGap()

        // Wait until recovery retry timer is armed
        try await eventually("recovery retry timer armed") { e.sleep.base.pendingCount == 1 }
        XCTAssertTrue(e.owner!.isRecoveryPending(for: .claude))
        let generation = e.owner!.pendingRecoveryGeneration(for: .claude)
        XCTAssertNotNil(generation)
        XCTAssertEqual(reader.readCount, 0, "No read should have occurred while floor was active")

        // Inject willSleep BEFORE releasing the test sleeper
        notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(sleepState.automaticReadsAllowed)

        // Advance clock and release the sleeper
        e.advance(10)

        // The retry timer wakes and calls dispatchRecoveryWork. If rearmed (mutant), a second sleep duration
        // is recorded immediately; otherwise it clears pending recovery.
        try await eventually("retry dispatch reached closed gate") {
            e.sleep.durations.count > 1 || !e.owner!.isRecoveryPending(for: .claude)
        }
        XCTAssertEqual(e.sleep.durations.count, 1, "Must leave no repeated timer")
        XCTAssertFalse(e.owner!.isRecoveryPending(for: .claude), "Recovery must be cleared on sleep deferral")
        XCTAssertNil(e.owner!.pendingRecoveryGeneration(for: .claude))
        XCTAssertNil(e.owner!.pendingRecoveryTimer(for: .claude))
        XCTAssertEqual(reader.readCount, 0, "Must not spend a read while sleeping")

        // Wake must start a new recovery that reads successfully
        e.advance(1)
        notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(sleepState.automaticReadsAllowed)

        try await eventually("wake recovery succeeds") { reader.readCount == 1 }
        XCTAssertEqual(reader.readCount, 1)
        try await eventually("recovery finishes cleanly") { !e.owner!.isRecoveryPending }
    }

    func testRecoveryDeniedInFlightClearsWhenSleepIntervenesBeforeRedispatch() async throws {
        let sleepState = SystemSleepState()
        let notificationCenter = NotificationCenter()
        let readGate = RecoveryGate(), subscribeGate = RecoveryGate()

        // First read fails externally, so recovery considers terminal state a failure
        let reader = RecoveryReader(
            try descriptor(floor: 0),
            [.init(result: .failure(ReadFailure.transport("external failure")), gate: readGate)]
        )
        let e = try Environment(
            readers: [reader],
            now: epoch,
            sleepState: sleepState,
            notificationCenter: notificationCenter
        )
        let external = Task { await e.coordinator.refreshOne(.claude, intent: .scheduled) }
        defer { external.cancel(); readGate.open(); subscribeGate.open(); e.owner = nil }

        // Wait until external read is in flight
        try await eventually("external entered") { readGate.pending == 1 }

        e.owner!.recoveryBeforeObserve = { try? await subscribeGate.wait() }
        e.owner!.refreshAfterConnectivityGap()

        // Wait until recovery receives .inFlight denial and reaches beforeObserve
        try await eventually("denied inFlight but observation held") { subscribeGate.pending == 1 }
        XCTAssertTrue(e.owner!.isRecoveryPending(for: .claude))

        // Complete the external read while observation is held
        readGate.open()
        let result = await external.value
        guard case .completed = result else {
            XCTFail("External read must complete, got \(result)")
            return
        }

        // Before allowing observe to see terminal state and re-dispatch, inject willSleep
        notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(sleepState.automaticReadsAllowed)

        // Release subscribeGate: observe sees terminal state (failure, delay <= 0),
        // calls immediate dispatchRecoveryWork, which hits the closed gate,
        // gets .automaticReadsPaused, and clears recovery.
        subscribeGate.open()

        try await eventually("recovery cleared on sleep deferral") { !e.owner!.isRecoveryPending(for: .claude) }
        XCTAssertNil(e.owner!.pendingRecoveryGeneration(for: .claude))
        XCTAssertEqual(reader.readCount, 1, "Only external read occurred; gate prevented recovery read")
        XCTAssertNil(e.owner!.pendingRecoveryTimer(for: .claude))
    }

    func testTransportRecoveryRetriesAtGrowingGaps() async throws {
        let reader = RecoveryReader(
            try descriptor(floor: 10),
            (0..<6).map { _ in .init(result: .failure(ReadFailure.transport("offline"))) }
        )
        let e = try Environment(readers: [reader], now: epoch)
        defer { e.owner = nil }

        e.owner!.refreshAfterConnectivityGap()

        // Read 1 at t=0 fails. First retry scheduled at 30s.
        try await eventually("first retry timer armed") { e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e.sleep.durations, [.seconds(30)])
        XCTAssertEqual(reader.readCount, 1)

        // Read 2 at t=30 fails. Second retry scheduled at 60s.
        e.advance(30)
        try await eventually("second retry timer armed") { e.sleep.durations.count == 2 && e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e.sleep.durations, [.seconds(30), .seconds(60)])
        XCTAssertEqual(reader.readCount, 2)

        // Read 3 at t=90 fails. Third retry scheduled at 120s.
        e.advance(60)
        try await eventually("third retry timer armed") { e.sleep.durations.count == 3 && e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e.sleep.durations, [.seconds(30), .seconds(60), .seconds(120)])
        XCTAssertEqual(reader.readCount, 3)

        // Read 4 at t=210 fails. Three retries exhausted; recovery cleared, no timer registered.
        e.advance(120)
        try await eventually("recovery cleared after 4 reads") { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 4)
        XCTAssertEqual(e.sleep.base.pendingCount, 0)

        // Advancing further 600s must not produce a 5th read
        e.advance(600)
        XCTAssertEqual(reader.readCount, 4)
    }

    func testTransportRecoveryStopsOnLive() async throws {
        let reader = RecoveryReader(
            try descriptor(floor: 10),
            [
                .init(result: .failure(ReadFailure.transport("offline 1"))),
                .init(result: .failure(ReadFailure.transport("offline 2"))),
                .init(result: .success(good)),
            ]
        )
        let e = try Environment(readers: [reader], now: epoch)
        defer { e.owner = nil }

        e.owner!.refreshAfterConnectivityGap()

        try await eventually("first retry timer armed") { e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertEqual(e.sleep.durations, [.seconds(30)])

        e.advance(30)
        try await eventually("second retry timer armed") { e.sleep.durations.count == 2 && e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(e.sleep.durations, [.seconds(30), .seconds(60)])

        e.advance(60)
        try await eventually("recovery cleared on live") { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 3)
        XCTAssertEqual(e.sleep.base.pendingCount, 0)
    }

    func testNonTransportRecoveryKeepsBudgetTwo() async throws {
        let reader = RecoveryReader(
            try descriptor(floor: 10),
            [
                .init(result: .failure(ReadFailure.invalidPayload("malformed 1"))),
                .init(result: .failure(ReadFailure.invalidPayload("malformed 2"))),
                .init(result: .success(good)),
            ]
        )
        let e = try Environment(readers: [reader], now: epoch)
        defer { e.owner = nil }

        e.owner!.refreshAfterConnectivityGap()

        try await eventually("first retry timer armed for floor") { e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertEqual(e.sleep.durations, [.seconds(10)])
        XCTAssertEqual(e.owner!.pendingRecoveryBudget(for: .claude), 1)

        e.advance(10)
        try await eventually("recovery cleared after second payload failure") { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(e.sleep.base.pendingCount, 0, "No timer registered after budget depleted")
    }

    func testTransportGapAppliesOverFiveSecondFloor() async throws {
        let reader = RecoveryReader(
            try descriptor(.antigravity, floor: 5),
            [
                .init(result: .failure(ReadFailure.transport("offline"))),
                .init(result: .success(good)),
            ]
        )
        let e = try Environment(readers: [reader], now: epoch)
        defer { e.owner = nil }

        e.owner!.refreshAfterConnectivityGap()

        try await eventually("transport retry timer armed") { e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e.sleep.durations, [.seconds(30)], "Transport gap 30s applies over 5s floor")
        XCTAssertEqual(reader.readCount, 1)

        // Advance 5s: floor elapsed, but transport timer has not
        e.advance(5)
        XCTAssertEqual(reader.readCount, 1, "No read at t = 5")

        // Advance remaining 25s
        e.advance(25)
        try await eventually("success on second read") { !e.owner!.isRecoveryPending }
        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(e.sleep.base.pendingCount, 0)
    }

    func testRecoveryFailuresDoNotClimbRamp() async throws {
        let seedDeadline = epoch.addingTimeInterval(1234)
        let state = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: seedDeadline,
            notBefore: nil,
            lastAttempt: epoch.addingTimeInterval(-100),
            consecutiveFailures: 3
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: good,
            source: try SourceID(validating: "test.recovery"),
            sourceDisplayName: "Synthetic",
            readAt: epoch.addingTimeInterval(-100)
        )
        let reader = RecoveryReader(
            try descriptor(),
            (0..<4).map { _ in .init(result: .failure(ReadFailure.transport("offline"))) }
        )
        let e = try Environment(readers: [reader], now: epoch, state: state, snapshot: snapshot)
        defer { e.owner = nil }

        e.owner!.refreshAfterConnectivityGap()

        // Read 1
        try await eventually("read 1 finished") { e.sleep.base.pendingCount == 1 }
        var s = await e.coordinator.states()[.claude]
        XCTAssertEqual(s?.consecutiveFailures, 3, "Failure count must remain 3 after recovery completion 1")
        XCTAssertEqual(s?.nextAttemptAt, seedDeadline, "nextAttemptAt must remain seedDeadline after recovery completion 1")

        // Read 2
        e.advance(30)
        try await eventually("read 2 finished") { e.sleep.durations.count == 2 && e.sleep.base.pendingCount == 1 }
        s = await e.coordinator.states()[.claude]
        XCTAssertEqual(s?.consecutiveFailures, 3, "Failure count must remain 3 after recovery completion 2")
        XCTAssertEqual(s?.nextAttemptAt, seedDeadline, "nextAttemptAt must remain seedDeadline after recovery completion 2")

        // Read 3
        e.advance(60)
        try await eventually("read 3 finished") { e.sleep.durations.count == 3 && e.sleep.base.pendingCount == 1 }
        s = await e.coordinator.states()[.claude]
        XCTAssertEqual(s?.consecutiveFailures, 3, "Failure count must remain 3 after recovery completion 3")
        XCTAssertEqual(s?.nextAttemptAt, seedDeadline, "nextAttemptAt must remain seedDeadline after recovery completion 3")

        // Read 4
        e.advance(120)
        try await eventually("recovery cleared") { !e.owner!.isRecoveryPending }
        s = await e.coordinator.states()[.claude]
        XCTAssertEqual(s?.consecutiveFailures, 3, "Failure count must remain 3 after recovery completion 4")
        XCTAssertEqual(s?.nextAttemptAt, seedDeadline, "nextAttemptAt must remain seedDeadline after recovery completion 4")
        XCTAssertEqual(reader.readCount, 4)
    }

    func testMixedRecoveryEpisodeMakesAtMostFiveReads() async throws {
        // Episode 1: transport, invalidPayload, transport, transport, transport -> 5 reads, cleared, no timer
        let reader1 = RecoveryReader(
            try descriptor(floor: 10),
            [
                .init(result: .failure(ReadFailure.transport("t1"))),
                .init(result: .failure(ReadFailure.invalidPayload("p1"))),
                .init(result: .failure(ReadFailure.transport("t2"))),
                .init(result: .failure(ReadFailure.transport("t3"))),
                .init(result: .failure(ReadFailure.transport("t4"))),
                .init(result: .success(good)),
            ]
        )
        let e1 = try Environment(readers: [reader1], now: epoch)
        e1.owner!.refreshAfterConnectivityGap()

        // 1. transport read (readCount 1) -> 30s gap
        try await eventually("read 1 finished") { e1.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e1.sleep.durations.last, .seconds(30))
        XCTAssertEqual(reader1.readCount, 1)

        // 2. invalidPayload read (readCount 2) -> budget 2 -> 1, floor 10s delay
        e1.advance(30)
        try await eventually("read 2 finished") { e1.sleep.durations.count == 2 && e1.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e1.sleep.durations.last, .seconds(10))
        XCTAssertEqual(reader1.readCount, 2)
        XCTAssertEqual(e1.owner!.pendingRecoveryBudget(for: .claude), 1)

        // 3. transport read (readCount 3) -> 60s gap
        e1.advance(10)
        try await eventually("read 3 finished") { e1.sleep.durations.count == 3 && e1.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e1.sleep.durations.last, .seconds(60))
        XCTAssertEqual(reader1.readCount, 3)

        // 4. transport read (readCount 4) -> 120s gap
        e1.advance(60)
        try await eventually("read 4 finished") { e1.sleep.durations.count == 4 && e1.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e1.sleep.durations.last, .seconds(120))
        XCTAssertEqual(reader1.readCount, 4)

        // 5. transport read (readCount 5) -> transport retries exhausted (3/3), cleared!
        e1.advance(120)
        try await eventually("e1 recovery cleared") { !e1.owner!.isRecoveryPending }
        XCTAssertEqual(reader1.readCount, 5)
        XCTAssertEqual(e1.sleep.base.pendingCount, 0, "No timer registered")
        e1.owner = nil

        // Episode 2: transport, invalidPayload, invalidPayload -> 3 reads, cleared
        let reader2 = RecoveryReader(
            try descriptor(floor: 10),
            [
                .init(result: .failure(ReadFailure.transport("t1"))),
                .init(result: .failure(ReadFailure.invalidPayload("p1"))),
                .init(result: .failure(ReadFailure.invalidPayload("p2"))),
                .init(result: .success(good)),
            ]
        )
        let e2 = try Environment(readers: [reader2], now: epoch)
        e2.owner!.refreshAfterConnectivityGap()

        // 1. transport -> 30s gap
        try await eventually("e2 read 1 finished") { e2.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e2.sleep.durations.last, .seconds(30))
        XCTAssertEqual(reader2.readCount, 1)

        // 2. invalidPayload -> budget 2 -> 1, 10s delay
        e2.advance(30)
        try await eventually("e2 read 2 finished") { e2.sleep.durations.count == 2 && e2.sleep.base.pendingCount == 1 }
        XCTAssertEqual(e2.sleep.durations.last, .seconds(10))
        XCTAssertEqual(reader2.readCount, 2)
        XCTAssertEqual(e2.owner!.pendingRecoveryBudget(for: .claude), 1)

        // 3. invalidPayload -> budget 1 -> 0, cleared!
        e2.advance(10)
        try await eventually("e2 recovery cleared") { !e2.owner!.isRecoveryPending }
        XCTAssertEqual(reader2.readCount, 3)
        XCTAssertEqual(e2.sleep.base.pendingCount, 0, "No timer registered")
        e2.owner = nil
    }

    func testCancelledRecoveryReadWithOldTransportRecordTakesBudgetPath() async throws {
        // First, establish an old .transport lastFailure by running a scheduled read that fails with transport
        let reader = RecoveryReader(
            try descriptor(floor: 10),
            [
                .init(result: .failure(ReadFailure.transport("old offline failure"))),
                .init(result: .failure(CancellationError())),
                .init(result: .success(good)),
            ]
        )
        let e = try Environment(readers: [reader], now: epoch)
        defer { e.owner = nil }

        // Perform scheduled read to seed state with .transport lastFailure
        let firstResult = await e.coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .completed(let priorState) = firstResult else {
            return XCTFail("Expected .completed for initial read, got \(firstResult)")
        }
        XCTAssertEqual(priorState.lastFailure?.cause, .transport)
        XCTAssertEqual(reader.readCount, 1)

        // Advance past 10s floor so recovery read is admitted
        e.advance(11)

        // Now initiate recovery. Its read will throw CancellationError from reader, completing with state.status == .idle
        e.owner!.refreshAfterConnectivityGap()

        try await eventually("recovery timer armed on budget path") { e.sleep.base.pendingCount == 1 }
        XCTAssertEqual(reader.readCount, 2)
        // Must take budget path: budget drops to 1, timer scheduled with 10s floor (not 30s transport gap)
        XCTAssertEqual(e.owner!.pendingRecoveryBudget(for: .claude), 1)
        XCTAssertEqual(e.sleep.durations.last, .seconds(10), "Cancelled read must take budget path delay (10s floor), not transport gap (30s)")
    }
}
