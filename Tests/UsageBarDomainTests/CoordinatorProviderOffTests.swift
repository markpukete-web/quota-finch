import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

/// v1.3 Settings, slice 1, Task 2: an off provider is never read, and a read in flight when it goes off
/// publishes nothing (plan `docs/superpowers/plans/2026-11-04-v1.3-settings-slice-1.md`).
final class CoordinatorProviderOffTests: XCTestCase {
    private var stateStore: InMemoryProviderStateStore!
    private var snapshotStore: RecordingProviderSnapshotStore!
    private var sampleLog: InMemoryUsageSampleLog!
    private var wallClock: TestWallClock!
    private var diagnostics: RecordingDiagnostics!
    private var descriptor: ReaderDescriptor!

    override func setUpWithError() throws {
        try super.setUpWithError()
        stateStore = InMemoryProviderStateStore()
        snapshotStore = RecordingProviderSnapshotStore()
        sampleLog = InMemoryUsageSampleLog()
        wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        diagnostics = RecordingDiagnostics()
        descriptor = try FakeReader.claudeDescriptor()
    }

    private func makeReading() throws -> ProviderReading {
        ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "w1"),
                    pool: try QuotaPool(validating: "p1"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 25),
                    resetsAt: wallClock.now.addingTimeInterval(3600)
                )
            ],
            pools: [QuotaPoolInfo(pool: try QuotaPool(validating: "p1"), displayName: "Main Pool")]
        )
    }

    private func makeSnapshot(readAt: Date) throws -> ProviderSnapshot {
        ProviderSnapshot(provider: .claude, reading: try makeReading(), source: descriptor.source,
                         sourceDisplayName: descriptor.sourceDisplayName, readAt: readAt)
    }

    private func makeCoordinator(
        _ reader: ScriptedReader,
        automaticReadsAllowed: (@Sendable () -> Bool)? = nil,
        initiallyOff: Set<ProviderID> = [],
        snapshotsValidFrom: [ProviderID: Date] = [:]
    ) throws -> UsageCoordinator {
        try UsageCoordinator(
            registry: try ProviderRegistry(readers: [reader], pinned: [.claude]),
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            sampleLog: sampleLog,
            wallClock: wallClock,
            sleeper: TestSleeper(),
            diagnostics: diagnostics,
            automaticReadsAllowed: automaticReadsAllowed,
            initiallyOff: initiallyOff,
            snapshotsValidFrom: snapshotsValidFrom
        )
    }

    private func entered(_ call: ScriptedReader.Call, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await call.entered.wait(timeoutSeconds: 5)
        XCTAssertTrue(ok, "the scripted call never reached the reader", file: file, line: line)
    }

    private func claudeState(_ coordinator: UsageCoordinator) async throws -> ProviderState {
        let states = await coordinator.states()
        return try XCTUnwrap(states[.claude])
    }

    private func isProviderOffDenial(_ result: UsageCoordinator.ProviderRefreshResult) -> Bool {
        if case .denied(.providerOff, _) = result { return true }
        return false
    }

    // MARK: - Refusal

    func testOffRefusesEveryIntent() async throws {
        let reader = ScriptedReader(descriptor: descriptor, calls: [])
        let coordinator = try makeCoordinator(reader, automaticReadsAllowed: { true })

        await coordinator.setProviderOff(.claude, true)
        for intent in [Intent.scheduled, .wake, .userInitiated] {
            let result = await coordinator.refreshOne(.claude, intent: intent)
            XCTAssertTrue(isProviderOffDenial(result), "\(intent) gave \(result)")
        }

        XCTAssertEqual(reader.callCount, 0)
        XCTAssertEqual(diagnostics.events, [])
    }

    // MARK: - Cancellation of a read in flight

    func testOffCancelsReadBeforeReturning() async throws {
        let call = ScriptedReader.Call(ignoresCancellation: true)
        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: [call]))

        let refresh = Task { await coordinator.refreshOne(.claude, intent: .userInitiated) }
        await entered(call)
        await coordinator.setProviderOff(.claude, true)
        call.open(.success(try makeReading()))
        let result = await refresh.value

        XCTAssertEqual(call.cancelledAfterGate, true, "off must set the read task's cancelled flag before it returns")
        XCTAssertEqual(result, .superseded)
        let state = try await claudeState(coordinator)
        XCTAssertEqual(state.status, .idle)
        XCTAssertNil(state.flight)
    }

    func testCancelledBeforeEntryNeverCallsReader() async throws {
        // Opened up front, so a missing entry check fails the assertions below rather than hanging the test.
        let call = ScriptedReader.Call()
        call.open(.success(try makeReading()))
        let reader = ScriptedReader(descriptor: descriptor, calls: [call])

        let threwCancellation = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await UsageCoordinator.runRead(reader, intent: .scheduled)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }.value

        XCTAssertTrue(threwCancellation)
        XCTAssertEqual(reader.callCount, 0)
    }

    func testOnCommitTimeFollowsEarlierCompletion() async throws {
        let call = ScriptedReader.Call()
        call.open(.success(try makeReading()))
        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: [call]))

        await coordinator.refreshOne(.claude, intent: .userInitiated)
        let readAt = try XCTUnwrap(snapshotStore.load(.claude)?.readAt)
        await coordinator.setProviderOff(.claude, true)
        let onCommit = await coordinator.setProviderOff(.claude, false)

        XCTAssertGreaterThanOrEqual(onCommit, readAt)
    }

    func testOffDiscardsHeldRead() async throws {
        let outcomes: [(String, Result<ProviderReading, any Error>)] = [
            ("success", .success(try makeReading())),
            ("failure", .failure(ReadFailure.transport("connection reset"))),
            ("cancellation", .failure(CancellationError())),
        ]
        for (name, outcome) in outcomes {
            try setUpWithError()
            let call = ScriptedReader.Call(ignoresCancellation: true)
            let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: [call]))

            let refresh = Task { await coordinator.refreshOne(.claude, intent: .userInitiated) }
            await entered(call)
            await coordinator.setProviderOff(.claude, true)
            call.open(outcome)
            _ = await refresh.value

            let state = try await claudeState(coordinator)
            XCTAssertEqual(sampleLog.samples, [], name)
            XCTAssertEqual(snapshotStore.saveCount, 0, name)
            XCTAssertEqual(diagnostics.events, [], name)
            XCTAssertNil(state.lastGood, name)
            XCTAssertNil(state.lastFailure, name)
            XCTAssertEqual(state.consecutiveFailures, 0, name)
            XCTAssertEqual(state.status, .idle, name)
        }
    }

    /// Review focus 1: off, on, a new read, off again. The old read returns after the new one was requested.
    func testTwoFlightsOffOnOffNeitherPublishes() async throws {
        let call1 = ScriptedReader.Call(ignoresCancellation: true)
        let call2 = ScriptedReader.Call(ignoresCancellation: true)
        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: [call1, call2]))

        let first = Task { await coordinator.refreshOne(.claude, intent: .userInitiated) }
        await entered(call1)
        await coordinator.setProviderOff(.claude, true)
        await coordinator.setProviderOff(.claude, false)
        wallClock.advance(by: descriptor.minimumInterval + 1)
        let second = Task { await coordinator.refreshOne(.claude, intent: .userInitiated) }
        await entered(call2)
        await coordinator.setProviderOff(.claude, true)

        call1.open(.success(try makeReading()))
        let firstResult = await first.value
        call2.open(.failure(ReadFailure.transport("connection reset")))
        let secondResult = await second.value

        XCTAssertEqual(firstResult, .superseded)
        XCTAssertEqual(secondResult, .superseded)
        let state = try await claudeState(coordinator)
        XCTAssertEqual(state.status, .idle)
        XCTAssertNil(state.flight)
        XCTAssertNil(state.lastGood)
        XCTAssertNil(state.lastFailure)
        XCTAssertEqual(sampleLog.samples, [])
        let after = await coordinator.refreshOne(.claude, intent: .userInitiated)
        XCTAssertTrue(isProviderOffDenial(after))
    }

    func testOldFlightReturningDoesNotRemoveNewEntry() async throws {
        let call1 = ScriptedReader.Call(ignoresCancellation: true)
        let call2 = ScriptedReader.Call(ignoresCancellation: true)
        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: [call1, call2]))

        let first = Task { await coordinator.refreshOne(.claude, intent: .userInitiated) }
        await entered(call1)
        await coordinator.setProviderOff(.claude, true)
        await coordinator.setProviderOff(.claude, false)
        wallClock.advance(by: descriptor.minimumInterval + 1)
        let second = Task { await coordinator.refreshOne(.claude, intent: .userInitiated) }
        await entered(call2)

        call1.open(.success(try makeReading()))
        _ = await first.value
        await coordinator.setProviderOff(.claude, true)
        call2.open(.success(try makeReading()))
        _ = await second.value

        XCTAssertEqual(call2.cancelledAfterGate, true, "the old flight's completion removed the new flight's task")
    }

    /// A Refresh from "sign in required" consumes the one recovery attempt. If off discards that read, the
    /// consumed flag must not survive into the next authentication episode.
    func testOffEndsAuthRecoveryEpisode() async throws {
        let authFailure = ScriptedReader.Call()
        authFailure.open(.failure(ReadFailure.authenticationRequired(remedy: "Sign in to Claude Code")))
        let held = ScriptedReader.Call(ignoresCancellation: true)
        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: [authFailure, held]))
        await coordinator.refreshOne(.claude, intent: .scheduled)

        let refresh = Task { await coordinator.refreshOne(.claude, intent: .userInitiated) }
        await entered(held)
        let consumed = try await claudeState(coordinator).hasConsumedAuthRecovery
        XCTAssertTrue(consumed, "precondition: the Refresh from sign-in-required consumed the recovery")
        await coordinator.setProviderOff(.claude, true)
        held.open(.success(try makeReading()))
        _ = await refresh.value

        let after = try await claudeState(coordinator).hasConsumedAuthRecovery
        XCTAssertFalse(after)
    }

    /// The counterpart of the test above: with no read in flight, the recovery already ran and got its answer,
    /// so off and on must not hand out another one inside the minimum interval (Codex F1, 6 Nov 2026).
    func testOffOnDoesNotRefundCompletedAuthRecovery() async throws {
        let first = ScriptedReader.Call()
        first.open(.failure(ReadFailure.authenticationRequired(remedy: "Sign in to Claude Code")))
        let recovery = ScriptedReader.Call()
        recovery.open(.failure(ReadFailure.authenticationRequired(remedy: "Sign in to Claude Code")))
        let reader = ScriptedReader(descriptor: descriptor, calls: [first, recovery])
        let coordinator = try makeCoordinator(reader)
        await coordinator.refreshOne(.claude, intent: .scheduled)
        await coordinator.refreshOne(.claude, intent: .userInitiated)
        XCTAssertEqual(reader.callCount, 2, "precondition: the one recovery Refresh was admitted")

        await coordinator.setProviderOff(.claude, true)
        await coordinator.setProviderOff(.claude, false)
        let result = await coordinator.refreshOne(.claude, intent: .userInitiated)

        guard case .denied(.minimumInterval, _) = result else {
            return XCTFail("off and on refunded a completed recovery, got \(result)")
        }
        XCTAssertEqual(reader.callCount, 2)
    }

    // MARK: - What off keeps and what it withdraws

    func testOffKeepsDeadlines() async throws {
        let until = wallClock.now.addingTimeInterval(600)
        let call = ScriptedReader.Call()
        call.open(.failure(ReadFailure.rateLimited(until: until)))
        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: [call]))
        await coordinator.refreshOne(.claude, intent: .userInitiated)

        await coordinator.setProviderOff(.claude, true)
        await coordinator.setProviderOff(.claude, false)
        let result = await coordinator.refreshOne(.claude, intent: .userInitiated)

        guard case .denied(.rateLimited(let deniedUntil), _) = result else {
            return XCTFail("expected the provider's deadline to survive off and on, got \(result)")
        }
        XCTAssertEqual(deniedUntil, until)
    }

    func testOffWithdrawsNumbersKeepsLastSuccessDate() async throws {
        let call = ScriptedReader.Call()
        call.open(.success(try makeReading()))
        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: [call]))
        await coordinator.refreshOne(.claude, intent: .userInitiated)
        let restored = try await claudeState(coordinator).lastGood?.readAt
        let readAt = try XCTUnwrap(restored)

        await coordinator.setProviderOff(.claude, true)

        let state = try await claudeState(coordinator)
        XCTAssertNil(state.lastGood)
        XCTAssertEqual(state.lastSuccess?.at, readAt)
        XCTAssertNotNil(snapshotStore.load(.claude), "off must not delete the snapshot on disk")
    }

    // MARK: - Launch restore

    func testInitiallyOffDoesNotRestoreSnapshot() async throws {
        let readAt = wallClock.now.addingTimeInterval(-300)
        let notBefore = wallClock.now.addingTimeInterval(600)
        try snapshotStore.save(try makeSnapshot(readAt: readAt))
        try stateStore.save(ProviderPollingState(provider: .claude, notBefore: notBefore))

        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: []), initiallyOff: [.claude])

        let state = try await claudeState(coordinator)
        XCTAssertNil(state.lastGood)
        XCTAssertEqual(state.lastSuccess?.at, readAt)
        XCTAssertEqual(state.notBefore, notBefore)
    }

    func testSnapshotOlderThanValidFromNotRestored() async throws {
        let t0 = wallClock.now.addingTimeInterval(-600)
        try snapshotStore.save(try makeSnapshot(readAt: t0))

        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: []),
                                              snapshotsValidFrom: [.claude: t0.addingTimeInterval(60)])

        let state = try await claudeState(coordinator)
        XCTAssertNil(state.lastGood)
        XCTAssertEqual(state.lastSuccess?.at, t0)
    }

    func testSnapshotAtValidFromNotRestored() async throws {
        let t0 = wallClock.now.addingTimeInterval(-600)
        try snapshotStore.save(try makeSnapshot(readAt: t0))

        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: []),
                                              snapshotsValidFrom: [.claude: t0])

        let state = try await claudeState(coordinator)
        XCTAssertNil(state.lastGood)
        XCTAssertEqual(state.lastSuccess?.at, t0)
    }

    func testSnapshotNewerThanValidFromRestored() async throws {
        let t0 = wallClock.now.addingTimeInterval(-600)
        try snapshotStore.save(try makeSnapshot(readAt: t0.addingTimeInterval(120)))

        let coordinator = try makeCoordinator(ScriptedReader(descriptor: descriptor, calls: []),
                                              snapshotsValidFrom: [.claude: t0])

        let state = try await claudeState(coordinator)
        XCTAssertEqual(state.lastGood?.readAt, t0.addingTimeInterval(120))
    }
}
