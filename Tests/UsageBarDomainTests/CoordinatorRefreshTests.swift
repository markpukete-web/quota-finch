import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

final class CoordinatorRefreshTests: XCTestCase {
    private var stateStore: InMemoryProviderStateStore!
    private var snapshotStore: InMemoryProviderSnapshotStore!
    private var wallClock: TestWallClock!
    private var sleeper: TestSleeper!
    private var diagnostics: RecordingDiagnostics!

    override func setUp() {
        super.setUp()
        stateStore = InMemoryProviderStateStore()
        snapshotStore = InMemoryProviderSnapshotStore()
        wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        sleeper = TestSleeper()
        diagnostics = RecordingDiagnostics()
    }

    private func makeReading(used: Double = 25) throws -> ProviderReading {
        ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "w1"),
                    pool: try QuotaPool(validating: "p1"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: used),
                    resetsAt: wallClock.now.addingTimeInterval(3600)
                )
            ],
            pools: [
                QuotaPoolInfo(pool: try QuotaPool(validating: "p1"), displayName: "Main Pool")
            ]
        )
    }

    func testSuccessfulRefreshTransitionsToLiveAndPersists() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading(used: 30))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .live)
        XCTAssertEqual(state.consecutiveFailures, 0)
        XCTAssertNil(state.nextAttemptAt)
        XCTAssertNil(state.notBefore)
        XCTAssertNil(state.flight)
        XCTAssertEqual(state.lastAttempt, wallClock.now)

        let snapshot = try XCTUnwrap(state.lastGood)
        XCTAssertEqual(snapshot.provider, .claude)
        XCTAssertEqual(snapshot.readAt, wallClock.now)
        XCTAssertEqual(snapshot.windows.count, 1)

        // Verifies persisted stores
        let persistedState = stateStore.load(.claude)
        XCTAssertNotNil(persistedState)
        XCTAssertEqual(persistedState?.consecutiveFailures, 0)

        let persistedSnapshot = snapshotStore.load(.claude)
        XCTAssertNotNil(persistedSnapshot)
        XCTAssertEqual(persistedSnapshot?.windows.count, 1)
    }

    func testSuccessfulRefreshWithRespondingSourceOverridesDescriptorSource() async throws {
        let customSource = try SourceID(validating: "antigravity.agy.quota-summary")
        var baseReading = try makeReading(used: 50)
        let readingWithSource = ProviderReading(
            windows: baseReading.windows,
            pools: baseReading.pools,
            respondingSource: RespondingSource(id: customSource, displayName: "Antigravity CLI (agy)")
        )
        let reader = try FakeReader(
            descriptor: FakeReader.antigravityDescriptor(),
            behaviour: .succeed(readingWithSource)
        )
        let registry = try ProviderRegistry(readers: [reader], pinned: [.antigravity])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.antigravity, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.antigravity])
        let snapshot = try XCTUnwrap(state.lastGood)
        XCTAssertEqual(snapshot.source, customSource)
        XCTAssertEqual(snapshot.sourceDisplayName, "Antigravity CLI (agy)")
    }

    func testTargetedRefreshRefreshesOnlySpecifiedProvider() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading())
        )
        let codex = try FakeReader(
            descriptor: FakeReader.codexDescriptor(),
            behaviour: .succeed(makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude, codex], pinned: [.claude, .codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        XCTAssertEqual(claude.readCount, 1)
        XCTAssertEqual(codex.readCount, 0)

        let states = await coordinator.states()
        XCTAssertEqual(states[.claude]?.status, .live)
        XCTAssertEqual(states[.codex]?.status, .idle)
    }

    func testAllProvidersRefreshConcurrently() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading())
        )
        let codex = try FakeReader(
            descriptor: FakeReader.codexDescriptor(),
            behaviour: .succeed(makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude, codex], pinned: [.claude, .codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(nil, intent: .scheduled)

        XCTAssertEqual(claude.readCount, 1)
        XCTAssertEqual(codex.readCount, 1)

        let states = await coordinator.states()
        XCTAssertEqual(states[.claude]?.status, .live)
        XCTAssertEqual(states[.codex]?.status, .live)
    }

    func testRateLimitSetsNotBeforeAndDoesNotIncrementGenericFailures() async throws {
        let retryUntil = wallClock.now.addingTimeInterval(500)
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.rateLimited(until: retryUntil))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .rateLimited(until: retryUntil))
        XCTAssertEqual(state.notBefore, retryUntil)
        XCTAssertEqual(state.consecutiveFailures, 0)
        XCTAssertNil(state.nextAttemptAt)

        XCTAssertEqual(
            diagnostics.events,
            [.rateLimited(.claude, until: retryUntil)]
        )
    }

    func testTransportFailureIncrementsConsecutiveFailuresAndCalculatesBackoff() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.transport("DNS failure"))
        )
        let initialSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: try makeReading(),
            source: try FakeReader.claudeDescriptor().source,
            sourceDisplayName: try FakeReader.claudeDescriptor().sourceDisplayName,
            readAt: wallClock.now.addingTimeInterval(-300)
        )
        try snapshotStore.save(initialSnapshot)


        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(

            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .failed("DNS failure"))
        XCTAssertEqual(state.consecutiveFailures, 1)
        XCTAssertEqual(state.nextAttemptAt, wallClock.now.addingTimeInterval(300))
        XCTAssertNil(state.notBefore)

        // Second failure increases backoff
        wallClock.advance(by: 300)
        await coordinator.refresh(.claude, intent: .scheduled)

        let states2 = await coordinator.states()
        let state2 = try XCTUnwrap(states2[.claude])
        XCTAssertEqual(state2.consecutiveFailures, 2)
        XCTAssertEqual(state2.nextAttemptAt, wallClock.now.addingTimeInterval(600))
    }

    func testUnavailableAndAuthRequiredDoNotIncrementFailures() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.unavailable(.providerNotRunning))
        )
        let codex = try FakeReader(
            descriptor: FakeReader.codexDescriptor(),
            behaviour: .fail(.authenticationRequired(remedy: "Login with Codex"))
        )
        let registry = try ProviderRegistry(readers: [claude, codex], pinned: [.claude, .codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(nil, intent: .scheduled)

        let states = await coordinator.states()
        XCTAssertEqual(states[.claude]?.status, .unavailable(.providerNotRunning))
        XCTAssertEqual(states[.claude]?.consecutiveFailures, 0)
        XCTAssertNil(states[.claude]?.nextAttemptAt)

        XCTAssertEqual(states[.codex]?.status, .authenticationRequired(remedy: "Login with Codex"))
        XCTAssertEqual(states[.codex]?.consecutiveFailures, 0)
        XCTAssertNil(states[.codex]?.nextAttemptAt)
    }

    func testDeduplicationIgnoresSecondTriggerWhileInFlight() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .blockUntilReleased(try makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let refreshTask = Task {
            await coordinator.refresh(.claude, intent: .scheduled)
        }

        await claude.waitUntilEntered()
        XCTAssertEqual(claude.readCount, 1)

        let statesInFlight = await coordinator.states()
        let inFlightState = try XCTUnwrap(statesInFlight[.claude])
        XCTAssertEqual(inFlightState.status, .refreshing)
        XCTAssertNotNil(inFlightState.flight)

        // Second trigger should return immediately and not call read() again
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(claude.readCount, 1)

        claude.release()
        await refreshTask.value

        let finalStates = await coordinator.states()
        let finalState = try XCTUnwrap(finalStates[.claude])
        XCTAssertEqual(finalState.status, .live)
        XCTAssertNil(finalState.flight)
    }

    func testTimeoutCancelsReaderAndClearsFlightWithoutIncrementingFailures() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .waitUntilCancelled
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics,
            timeout: .seconds(20)
        )

        let refreshTask = Task {
            await coordinator.refresh(.claude, intent: .scheduled)
        }

        await claude.waitUntilEntered()

        // Wait for sleeper to have registered its sleep continuation
        while sleeper.pendingCount == 0 {
            await Task.yield()
        }

        // Advance sleeper past timeout (20s)
        sleeper.advance(by: .seconds(20))

        await refreshTask.value

        XCTAssertTrue(claude.observedCancellation)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .failed("Request timed out"))
        XCTAssertNil(state.flight)
        XCTAssertEqual(state.consecutiveFailures, 0)
        XCTAssertNil(state.nextAttemptAt)
    }

    func testClockRewindPermitsImmediateRefresh() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // Attempt 1 at t=1000
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(claude.readCount, 1)

        // Wall clock rewinds by 100s to t=900 (lastAttempt is now in future)
        wallClock.rewind(by: 100)

        // Attempt 2 at t=900
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(claude.readCount, 2, "Clock rewind must permit immediate refresh and not lock floor forever")
    }

    func testForwardClockJumpMakesPreviouslyBlockingDeadlineEligible() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // Attempt 1 at t=1000
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(claude.readCount, 1)

        // Immediate scheduled attempt inside floor (e.g. 5s later at t=1005 with 30s floor) is denied
        wallClock.advance(by: 5)
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(claude.readCount, 1)

        // Forward clock jump past floor (e.g. advance 30s to t=1035)
        wallClock.advance(by: 30)
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(claude.readCount, 2, "Forward clock jump past floor deadline must permit refresh")
    }

    // MARK: - Stateful Effect Integration Tests (Starting from Non-Zero Failures & Non-Nil Deadlines)

    func testNormalCadenceClearsNextAttemptAtAndPreservesFailureCount() async throws {
        let expiredDeadline = wallClock.now.addingTimeInterval(-100)
        let lastAttempt = wallClock.now.addingTimeInterval(-200)
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: expiredDeadline,
            notBefore: nil,
            lastAttempt: lastAttempt,
            consecutiveFailures: 3
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.unavailable(.providerNotRunning))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .unavailable(.providerNotRunning))
        XCTAssertEqual(state.consecutiveFailures, 3, "normalCadence must preserve failure count")
        XCTAssertNil(state.nextAttemptAt, "normalCadence must clear nextAttemptAt")
        XCTAssertNil(state.notBefore)
        XCTAssertNil(state.flight)
    }

    func testProviderDeadlineSetsNotBeforeAndPreservesNextAttemptAtAndFailureCount() async throws {
        let expiredDeadline = wallClock.now.addingTimeInterval(-100)
        let lastAttempt = wallClock.now.addingTimeInterval(-200)
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: expiredDeadline,
            notBefore: nil,
            lastAttempt: lastAttempt,
            consecutiveFailures: 3
        ))

        let retryUntil = wallClock.now.addingTimeInterval(600)
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.rateLimited(until: retryUntil))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .rateLimited(until: retryUntil))
        XCTAssertEqual(state.notBefore, retryUntil)
        XCTAssertEqual(state.consecutiveFailures, 3, "providerDeadline must preserve consecutiveFailures")
        XCTAssertEqual(state.nextAttemptAt, expiredDeadline, "providerDeadline must leave nextAttemptAt untouched")
        XCTAssertNil(state.flight)
    }

    func testExponentialBackoffIncrementsFailuresAndRecalculatesNextAttemptAt() async throws {
        let expiredDeadline = wallClock.now.addingTimeInterval(-100)
        let lastAttempt = wallClock.now.addingTimeInterval(-200)
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: expiredDeadline,
            notBefore: nil,
            lastAttempt: lastAttempt,
            consecutiveFailures: 3
        ))
        try snapshotStore.save(ProviderSnapshot(
            provider: .claude,
            reading: makeReading(),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: wallClock.now.addingTimeInterval(-400)
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.transport("Socket dropped"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .failed("Socket dropped"))
        XCTAssertEqual(state.consecutiveFailures, 4, "exponentialBackoff must increment consecutiveFailures")
        // Backoff for claude (pollInterval 300) at 4 failures = 300 * 2^3 = 2400 capped at 1800
        let expectedNextAttempt = wallClock.now.addingTimeInterval(1800)
        XCTAssertEqual(state.nextAttemptAt, expectedNextAttempt)
        XCTAssertNil(state.notBefore)
        XCTAssertNil(state.flight)
    }

    func testStartupTransportFailureRetriesQuicklyOnBoundedSchedule() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.transport("The Internet connection appears to be offline"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // Initial refresh on startup (lastGood is nil)
        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.consecutiveFailures, 1)
        XCTAssertNil(state.lastGood)
        // First startup transport failure must retry in 5 seconds, not 300s
        let expectedNextAttempt = wallClock.now.addingTimeInterval(5.0)
        XCTAssertEqual(state.nextAttemptAt, expectedNextAttempt)
    }

    func testStartupPayloadFailureDoesNotRetryQuickly() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.invalidPayload("Corrupted json"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.consecutiveFailures, 1)
        // Payload failure must use normal base poll interval (300s), not 5s
        let expectedNextAttempt = wallClock.now.addingTimeInterval(300.0)
        XCTAssertEqual(state.nextAttemptAt, expectedNextAttempt)
    }

    func testStartupAuthFailureDoesNotRetryQuickly() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.authenticationRequired(remedy: "Sign in"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        // Auth failure must not schedule a retry deadline (stays at normal cadence)
        XCTAssertNil(state.nextAttemptAt)
    }

    func testCallerCancellationClearsFlightAndPreservesFailuresAndDeadlines() async throws {

        let expiredDeadline = wallClock.now.addingTimeInterval(-100)
        // Non-nil but already elapsed, so admission still proceeds. A nil notBefore
        // would be preserved trivially and prove nothing about the field surviving.
        let expiredNotBefore = wallClock.now.addingTimeInterval(-50)
        let lastAttempt = wallClock.now.addingTimeInterval(-200)
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: expiredDeadline,
            notBefore: expiredNotBefore,
            lastAttempt: lastAttempt,
            consecutiveFailures: 3
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .waitUntilCancelled
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let refreshTask = Task {
            await coordinator.refresh(.claude, intent: .scheduled)
        }

        await claude.waitUntilEntered()
        refreshTask.cancel()
        await refreshTask.value

        XCTAssertTrue(claude.observedCancellation)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .idle)
        XCTAssertEqual(state.consecutiveFailures, 3, "Cancellation must not increment or clear consecutiveFailures")
        XCTAssertEqual(state.nextAttemptAt, expiredDeadline, "Cancellation must not modify nextAttemptAt")
        XCTAssertEqual(state.notBefore, expiredNotBefore, "Cancellation must not modify notBefore — it belongs to the provider's server")
        XCTAssertNil(state.flight)
    }

    func testTimeoutPreservesFailuresAndDeadlinesAndLaterRefreshSucceeds() async throws {
        let expiredDeadline = wallClock.now.addingTimeInterval(-100)
        // Non-nil but elapsed, so admission proceeds. A nil notBefore is preserved
        // trivially and proves nothing about the field surviving a timeout.
        let expiredNotBefore = wallClock.now.addingTimeInterval(-50)
        let lastAttempt = wallClock.now.addingTimeInterval(-200)
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: expiredDeadline,
            notBefore: expiredNotBefore,
            lastAttempt: lastAttempt,
            consecutiveFailures: 3
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .waitUntilCancelled
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics,
            timeout: .seconds(20)
        )

        let refreshTask = Task {
            await coordinator.refresh(.claude, intent: .scheduled)
        }

        await claude.waitUntilEntered()
        while sleeper.pendingCount == 0 {
            await Task.yield()
        }

        sleeper.advance(by: .seconds(20))
        await refreshTask.value

        // Old read must have observed cancellation and terminated
        XCTAssertTrue(claude.observedCancellation)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .failed("Request timed out"))
        XCTAssertEqual(state.consecutiveFailures, 3, "Timeout must preserve consecutiveFailures")
        XCTAssertEqual(state.nextAttemptAt, expiredDeadline, "Timeout must preserve nextAttemptAt")
        XCTAssertEqual(state.notBefore, expiredNotBefore, "Timeout must preserve notBefore — it belongs to the provider's server")
        XCTAssertNil(state.flight)

        // Later refresh proceeds and succeeds
        claude.setBehaviour(.succeed(try makeReading(used: 50)))
        wallClock.advance(by: 35) // past floor
        await coordinator.refresh(.claude, intent: .scheduled)

        let states2 = await coordinator.states()
        let state2 = try XCTUnwrap(states2[.claude])
        XCTAssertEqual(state2.status, .live)
        XCTAssertEqual(state2.consecutiveFailures, 0)
        XCTAssertNil(state2.nextAttemptAt)
    }

    // MARK: - Cancellation Race Tests

    func testCancellationBeforeAdmissionDoesNotSetLastAttemptOrFlightOrSave() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let task = Task {
            // Cancel before calling coordinator.refresh
            let isCancelled = Task.isCancelled
            _ = isCancelled
            await coordinator.refresh(.claude, intent: .scheduled)
        }
        task.cancel()
        await task.value

        XCTAssertEqual(claude.readCount, 0, "Cancelled task before admission must not call reader")
        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertNil(state.lastAttempt)
        XCTAssertNil(state.flight)
        XCTAssertEqual(state.status, .idle)
        XCTAssertNil(stateStore.load(.claude))
    }

    /// The property: when the reader returns a SUCCESS and the caller cancelled, the
    /// coordinator must still not publish `.live` or persist a snapshot.
    ///
    /// The race cannot be forced from outside. On cancellation the read child returns
    /// a reading (FakeReader's `blockUntilReleased` cancellation handler releases the
    /// latch and returns) while the sleeper child throws `CancellationError`, and
    /// `group.next()` takes whichever lands first. Both outcomes must produce `.idle`,
    /// but only the success outcome exercises the precedence branch under test.
    ///
    /// So this repeats the scenario. A single pass would be a coin flip that could
    /// green for a whole release without ever reaching the branch it claims to cover.
    func testParentCancellationPrecedenceOverSuccessfulChild() async throws {
        for iteration in 1...50 {
            let reading = try makeReading(used: 40)
            let claude = try FakeReader(
                descriptor: FakeReader.claudeDescriptor(),
                behaviour: .blockUntilReleased(reading)
            )
            let stateStore = InMemoryProviderStateStore()
            let snapshotStore = InMemoryProviderSnapshotStore()
            let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
            let coordinator = try UsageCoordinator(
                registry: registry,
                stateStore: stateStore,
                snapshotStore: snapshotStore,
                wallClock: TestWallClock(),
                sleeper: TestSleeper(),
                diagnostics: RecordingDiagnostics()
            )

            let refreshTask = Task {
                await coordinator.refresh(.claude, intent: .scheduled)
            }

            await claude.waitUntilEntered()
            refreshTask.cancel()
            // Releasing makes the reader return `reading` successfully, so on the
            // iterations where it wins the race the coordinator holds a success.
            claude.release()
            await refreshTask.value

            let states = await coordinator.states()
            let state = try XCTUnwrap(states[.claude], "iteration \(iteration)")
            XCTAssertEqual(state.status, .idle, "iteration \(iteration): cancelled refresh must not publish a status")
            XCTAssertNil(state.lastGood, "iteration \(iteration): cancelled refresh must not publish a reading")
            XCTAssertNil(state.flight, "iteration \(iteration): flight must be cleared")
            XCTAssertNil(snapshotStore.load(.claude), "iteration \(iteration): cancelled refresh must not persist a snapshot")
        }
    }

    // MARK: - Multi-Provider Concurrency with Latches

    func testThreeProvider429IsolationWithLatches() async throws {
        let retryUntil = wallClock.now.addingTimeInterval(500)
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.rateLimited(until: retryUntil))
        )
        let codex = try FakeReader(
            descriptor: FakeReader.codexDescriptor(),
            behaviour: .blockUntilReleased(try makeReading(used: 10))
        )
        let ag = try FakeReader(
            descriptor: FakeReader.antigravityDescriptor(),
            behaviour: .blockUntilReleased(try makeReading(used: 20))
        )

        let registry = try ProviderRegistry(readers: [claude, codex, ag], pinned: [.claude, .codex, .antigravity])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let refreshTask = Task {
            await coordinator.refresh(nil, intent: .scheduled)
        }

        // Await both codex and ag entered reads
        await codex.waitUntilEntered()
        await ag.waitUntilEntered()

        // At this point codex and ag are blocked in flight; wait for Claude to complete its rate-limited transition
        var intermediateStates = await coordinator.states()
        while intermediateStates[.claude]?.status == .refreshing || intermediateStates[.claude]?.status == .idle {
            await Task.yield()
            intermediateStates = await coordinator.states()
        }

        XCTAssertEqual(intermediateStates[.claude]?.status, .rateLimited(until: retryUntil))
        XCTAssertEqual(intermediateStates[.codex]?.status, .refreshing)
        XCTAssertEqual(intermediateStates[.antigravity]?.status, .refreshing)

        // Release codex and ag
        codex.release()
        ag.release()
        await refreshTask.value

        let finalStates = await coordinator.states()
        XCTAssertEqual(finalStates[.claude]?.status, .rateLimited(until: retryUntil))
        XCTAssertEqual(finalStates[.codex]?.status, .live)
        XCTAssertEqual(finalStates[.antigravity]?.status, .live)
    }

    func testAntigravityTimeoutWhileClaudeCompletesWithLatches() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading(used: 15))
        )
        let ag = try FakeReader(
            descriptor: FakeReader.antigravityDescriptor(),
            behaviour: .waitUntilCancelled
        )

        let registry = try ProviderRegistry(readers: [claude, ag], pinned: [.claude, .antigravity])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics,
            timeout: .seconds(20)
        )

        let refreshTask = Task {
            await coordinator.refresh(nil, intent: .scheduled)
        }

        await ag.waitUntilEntered()
        while sleeper.pendingCount == 0 {
            await Task.yield()
        }

        // The concurrency proof. Wait for Claude to reach .live and assert Antigravity
        // is STILL in flight at that moment. Without this the test passes under fully
        // serial execution, because the final states are identical either way.
        var spins = 0
        while await coordinator.states()[.claude]?.status != .live {
            await Task.yield()
            spins += 1
            XCTAssertLessThan(spins, 100_000, "Claude never completed while Antigravity was pending")
        }
        let midStates = await coordinator.states()
        XCTAssertNotNil(
            midStates[.antigravity]?.flight,
            "Antigravity must still be in flight when Claude completes — otherwise these ran serially"
        )
        XCTAssertEqual(midStates[.antigravity]?.status, .refreshing)

        // Only now fire the timeout.
        sleeper.advance(by: .seconds(20))
        await refreshTask.value

        XCTAssertTrue(ag.observedCancellation)

        let finalStates = await coordinator.states()
        XCTAssertEqual(finalStates[.claude]?.status, .live)
        XCTAssertEqual(finalStates[.antigravity]?.status, .failed("Request timed out"))
    }

    // MARK: - Coordinator-Level Admission Tests

    func testManualRefreshDuringGenericBackoffClearsNextAttemptAtAndIncreasesReadCount() async throws {
        let futureBackoff = wallClock.now.addingTimeInterval(600)
        let lastAttempt = wallClock.now.addingTimeInterval(-100) // floor (30s) satisfied
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: futureBackoff,
            notBefore: nil,
            lastAttempt: lastAttempt,
            consecutiveFailures: 2
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // User-initiated refresh clears generic backoff and increments read count
        await coordinator.refresh(.claude, intent: .userInitiated)
        XCTAssertEqual(claude.readCount, 1)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .live)
        XCTAssertEqual(state.consecutiveFailures, 0)
        XCTAssertNil(state.nextAttemptAt)
    }

    func testWakeRefreshFailingDuringGenericBackoffKeepsCountAndDeadline() async throws {
        let futureBackoff = wallClock.now.addingTimeInterval(600)
        let lastAttempt = wallClock.now.addingTimeInterval(-100) // floor (30s) satisfied
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: futureBackoff,
            notBefore: nil,
            lastAttempt: lastAttempt,
            consecutiveFailures: 5
        ))
        try snapshotStore.save(ProviderSnapshot(
            provider: .claude,
            reading: makeReading(),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: wallClock.now.addingTimeInterval(-400)
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.transport("Network request failed: offline (-1009)"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // Wake refresh is admitted through generic backoff without clearing the deadline or incrementing the count.
        await coordinator.refresh(.claude, intent: .wake)
        XCTAssertEqual(claude.readCount, 1)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.consecutiveFailures, 5, "Failure during wake must keep failure count at 5, not climb ramp")
        XCTAssertEqual(state.nextAttemptAt, futureBackoff, "Failure during wake must leave backoff deadline unchanged")
    }

    func testWakeFailuresDoNotStarveScheduledRamp() async throws {
        let t0 = wallClock.now
        try snapshotStore.save(ProviderSnapshot(
            provider: .claude,
            reading: makeReading(),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: t0.addingTimeInterval(-400)
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.transport("Network request failed: offline (-1009)"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // 1. .wake failure at t0 -> count 0, nextAttemptAt nil
        let resWake0 = await coordinator.refreshOne(.claude, intent: .wake)
        guard case .completed(let stateWake0) = resWake0 else {
            return XCTFail("Expected .completed for wake read, got \(resWake0)")
        }
        XCTAssertEqual(stateWake0.consecutiveFailures, 0)
        XCTAssertNil(stateWake0.nextAttemptAt)

        // 2. Advance past 30s floor; .scheduled read admitted, fails -> count 1, deadline D1 = t + 300
        wallClock.advance(by: 31)
        let resSched1 = await coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .completed(let stateSched1) = resSched1 else {
            return XCTFail("Expected .completed for scheduled read, got \(resSched1)")
        }
        XCTAssertEqual(stateSched1.consecutiveFailures, 1)
        let d1 = wallClock.now.addingTimeInterval(300)
        XCTAssertEqual(stateSched1.nextAttemptAt, d1)

        // 3. Before D1, advance past floor; .wake read fails -> count 1, nextAttemptAt still D1
        wallClock.advance(by: 40) // now is t0 + 71, before d1 (t0 + 331)
        let resWake1 = await coordinator.refreshOne(.claude, intent: .wake)
        guard case .completed(let stateWake1) = resWake1 else {
            return XCTFail("Expected .completed for wake read, got \(resWake1)")
        }
        XCTAssertEqual(stateWake1.consecutiveFailures, 1)
        XCTAssertEqual(stateWake1.nextAttemptAt, d1)

        // 4. Advance to D1; .scheduled read admitted, fails -> count 2
        wallClock.advance(by: max(31, d1.timeIntervalSince(wallClock.now)))
        let resSched2 = await coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .completed(let stateSched2) = resSched2 else {
            return XCTFail("Expected .completed for scheduled read, got \(resSched2)")
        }
        XCTAssertEqual(stateSched2.consecutiveFailures, 2)
        let expectedDeadline = FailurePolicy.nextBackoffDeadline(
            baseInterval: claude.descriptor.pollInterval,
            consecutiveFailures: 2,
            now: wallClock.now
        )
        XCTAssertEqual(stateSched2.nextAttemptAt, expectedDeadline)
    }

    func testScheduledFailureStillClimbsRamp() async throws {
        let lastAttempt = wallClock.now.addingTimeInterval(-100) // floor satisfied
        let backoffUntil = wallClock.now.addingTimeInterval(-10) // backoff satisfied
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: backoffUntil,
            notBefore: nil,
            lastAttempt: lastAttempt,
            consecutiveFailures: 5
        ))
        try snapshotStore.save(ProviderSnapshot(
            provider: .claude,
            reading: makeReading(),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: wallClock.now.addingTimeInterval(-400)
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.transport("Network request failed: offline (-1009)"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let result = await coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .completed(let state) = result else {
            return XCTFail("Expected .completed, got \(result)")
        }
        XCTAssertEqual(state.consecutiveFailures, 6)
        let expectedDeadline = FailurePolicy.nextBackoffDeadline(
            baseInterval: claude.descriptor.pollInterval,
            consecutiveFailures: 6,
            now: wallClock.now
        )
        XCTAssertEqual(state.nextAttemptAt, expectedDeadline)
    }

    private struct TestUntypedError: Error, Sendable {}

    func testWakeUnknownErrorKeepsCountAndDeadline() async throws {
        let seedDeadline = wallClock.now.addingTimeInterval(500)
        let lastAttempt = wallClock.now.addingTimeInterval(-100)
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: seedDeadline,
            notBefore: nil,
            lastAttempt: lastAttempt,
            consecutiveFailures: 2
        ))
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .failGeneric(TestUntypedError())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let wakeResult = await coordinator.refreshOne(.claude, intent: .wake)
        guard case .completed(let stateWake) = wakeResult else {
            return XCTFail("Expected .completed, got \(wakeResult)")
        }
        XCTAssertEqual(stateWake.consecutiveFailures, 2, "Untyped error on wake must keep count unchanged")
        XCTAssertEqual(stateWake.nextAttemptAt, seedDeadline, "Untyped error on wake must keep nextAttemptAt unchanged")

        // Advance past seeded deadline and 30s floor
        wallClock.advance(by: max(31, seedDeadline.timeIntervalSince(wallClock.now) + 1))
        let schedResult = await coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .completed(let stateSched) = schedResult else {
            return XCTFail("Expected .completed, got \(schedResult)")
        }
        XCTAssertEqual(stateSched.consecutiveFailures, 3, "Untyped error on scheduled read must climb count")
        let expectedDeadline = FailurePolicy.nextBackoffDeadline(
            baseInterval: claude.descriptor.pollInterval,
            consecutiveFailures: 3,
            now: wallClock.now
        )
        XCTAssertEqual(stateSched.nextAttemptAt, expectedDeadline)
    }

    func testStartupWakeFailureLeavesScheduledLadderAlone() async throws {
        // No snapshot, count 0, nextAttemptAt nil
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.transport("offline (-1009)"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let wakeResult = await coordinator.refreshOne(.claude, intent: .wake)
        guard case .completed(let stateWake) = wakeResult else {
            return XCTFail("Expected .completed, got \(wakeResult)")
        }
        XCTAssertEqual(stateWake.consecutiveFailures, 0)
        XCTAssertNil(stateWake.nextAttemptAt)

        // Advance past 30s floor
        wallClock.advance(by: 31)
        let schedResult = await coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .completed(let stateSched) = schedResult else {
            return XCTFail("Expected .completed, got \(schedResult)")
        }
        XCTAssertEqual(stateSched.consecutiveFailures, 1)
        XCTAssertEqual(stateSched.nextAttemptAt, wallClock.now.addingTimeInterval(5), "Startup transport failure on scheduled read gets 5s ladder")
    }

    func testManualRefreshDuringRetryAfterIsDenied() async throws {
        let futureRetryAfter = wallClock.now.addingTimeInterval(600)
        let lastAttempt = wallClock.now.addingTimeInterval(-100) // floor satisfied
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: nil,
            notBefore: futureRetryAfter,
            lastAttempt: lastAttempt,
            consecutiveFailures: 0
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // User-initiated refresh during provider Retry-After must be denied
        await coordinator.refresh(.claude, intent: .userInitiated)
        XCTAssertEqual(claude.readCount, 0, "User-initiated refresh must never bypass provider Retry-After")
    }

    func testScheduledTriggerInsideMinimumFloorIsDenied() async throws {
        let lastAttempt = wallClock.now.addingTimeInterval(-10) // floor is 30s, so inside floor
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: nil,
            notBefore: nil,
            lastAttempt: lastAttempt,
            consecutiveFailures: 0
        ))

        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // Scheduled trigger inside floor is denied
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(claude.readCount, 0, "Scheduled refresh inside floor must be denied")
    }

    // MARK: - Diagnostic Reason Mapping per Case

    func testDiagnosticsMappingForUnavailableFailure() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.unavailable(.providerNotRunning))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(diagnostics.events, [.failure(.claude, reason: .providerUnavailable, detail: "provider not running")])
    }

    func testDiagnosticsMappingForAuthenticationRequiredFailure() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.authenticationRequired(remedy: "Sign in"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(diagnostics.events, [.failure(.claude, reason: .authFailure, detail: "Sign in")])
    }

    func testDiagnosticsMappingForTransportFailure() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.transport("DNS failure"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(diagnostics.events, [.failure(.claude, reason: .transport, detail: "DNS failure")])
    }

    func testDiagnosticsMappingForInvalidPayloadFailure() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.invalidPayload("Bad JSON"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(diagnostics.events, [.failure(.claude, reason: .payload, detail: "Bad JSON")])
    }

    func testDiagnosticsMappingForUnsupportedPayloadFailure() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.unsupportedPayload("Unknown schema"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(diagnostics.events, [.failure(.claude, reason: .payload, detail: "Unknown schema")])
    }

    func testDiagnosticsMappingForUnknownErrorFallback() async throws {
        struct TestUnknownError: Error {}
        final class ThrowingUnknownErrorReader: UsageReader, @unchecked Sendable {
            let descriptor: ReaderDescriptor
            init(descriptor: ReaderDescriptor) { self.descriptor = descriptor }
            func read(intent: Intent = .scheduled) async throws -> ProviderReading { throw TestUnknownError() }
        }

        let reader = try ThrowingUnknownErrorReader(descriptor: FakeReader.claudeDescriptor())
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(diagnostics.events, [.failure(.claude, reason: .unknown, detail: "TestUnknownError()")])
    }

    func testFourConsecutiveStartupTransportFailuresTransitionToNormalCadence() async throws {
        let desc = try ReaderDescriptor(
            provider: .claude,
            presentation: ProviderPresentation(
                displayName: "Claude",
                compactLabel: "CL",
                accessibilityName: "Claude",
                corePool: ClaudeUsageDecoder.subscriptionPoolID
            ),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 0
        )
        let claude = FakeReader(
            descriptor: desc,
            behaviour: .fail(.transport("DNS resolution failed"))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let start = wallClock.now

        // Failure 1: 5s delay
        await coordinator.refresh(.claude, intent: .scheduled)
        var state = await coordinator.states()[.claude]
        XCTAssertEqual(state?.consecutiveFailures, 1)
        XCTAssertEqual(state?.nextAttemptAt, start.addingTimeInterval(5.0))

        // Failure 2: 10s delay (advance 5s)
        wallClock.advance(by: 5.0)
        await coordinator.refresh(.claude, intent: .scheduled)
        state = await coordinator.states()[.claude]
        XCTAssertEqual(state?.consecutiveFailures, 2)
        XCTAssertEqual(state?.nextAttemptAt, wallClock.now.addingTimeInterval(10.0))

        // Failure 3: 20s delay (advance 10s)
        wallClock.advance(by: 10.0)
        await coordinator.refresh(.claude, intent: .scheduled)
        state = await coordinator.states()[.claude]
        XCTAssertEqual(state?.consecutiveFailures, 3)
        XCTAssertEqual(state?.nextAttemptAt, wallClock.now.addingTimeInterval(20.0))

        // Failure 4: Post-burst transition to normal 300s cadence (advance 20s)
        wallClock.advance(by: 20.0)
        await coordinator.refresh(.claude, intent: .scheduled)
        state = await coordinator.states()[.claude]
        XCTAssertEqual(state?.consecutiveFailures, 4)
        XCTAssertEqual(state?.nextAttemptAt, wallClock.now.addingTimeInterval(300.0), "Fourth startup transport failure must transition to normal 300s cadence, not 1800s backoff")
    }

    func testAuthenticationRecoveryBypassIsSingleUsePerEpisodeForClaudeAndCodex() async throws {
        for provider in [ProviderID.claude, ProviderID.codex] {
            let desc: ReaderDescriptor = {
                switch provider {
                case .claude: return try! FakeReader.claudeDescriptor()
                case .codex: return try! FakeReader.codexDescriptor()
                default: fatalError()
                }
            }()

            let reader = try FakeReader(
                descriptor: desc,
                behaviour: .fail(.authenticationRequired(remedy: "Sign in"))
            )
            let registry = try ProviderRegistry(readers: [reader], pinned: [provider])
            let testClock = TestWallClock(Date(timeIntervalSince1970: 1_700_000_000))
            let coordinator = try UsageCoordinator(
                registry: registry,
                stateStore: InMemoryProviderStateStore(),
                snapshotStore: InMemoryProviderSnapshotStore(),
                wallClock: testClock,
                sleeper: sleeper,
                diagnostics: diagnostics
            )

            // 1. Initial scheduled read fails with authenticationRequired
            await coordinator.refresh(provider, intent: .scheduled)
            XCTAssertEqual(reader.readCount, 1)
            var state = await coordinator.states()[provider]
            XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in"))
            XCTAssertEqual(state?.hasConsumedAuthRecovery, false, "Initial failure starts episode with bypass unconsumed")

            // 2. User clicks Refresh at T+5s (well inside the 30s floor)
            testClock.advance(by: 5.0)
            await coordinator.refresh(provider, intent: .userInitiated)
            XCTAssertEqual(reader.readCount, 2, "First user-initiated recovery attempt inside 30s floor must be admitted")
            state = await coordinator.states()[provider]
            XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in"))
            XCTAssertEqual(state?.hasConsumedAuthRecovery, true, "Bypass must now be marked consumed")

            // 3. User clicks Refresh again at T+10s (inside the 30s floor from attempt 2 at T+5s)
            testClock.advance(by: 5.0)
            await coordinator.refresh(provider, intent: .userInitiated)
            XCTAssertEqual(reader.readCount, 2, "Second user-initiated retry inside 30s floor must be denied")

            // 4. User clicks Refresh at T+36s (> 30s from attempt 2 at T+5s)
            testClock.advance(by: 26.0)
            await coordinator.refresh(provider, intent: .userInitiated)
            XCTAssertEqual(reader.readCount, 3, "Attempt after 30s minimum interval floor expires must be admitted")
        }
    }

    func testScheduledAuthFailureDoesNotSpendUserRecoveryBypassForClaudeAndCodex() async throws {
        for provider in [ProviderID.claude, ProviderID.codex] {
            let desc: ReaderDescriptor = {
                switch provider {
                case .claude: return try! FakeReader.claudeDescriptor()
                case .codex: return try! FakeReader.codexDescriptor()
                default: fatalError()
                }
            }()

            let reader = try FakeReader(
                descriptor: desc,
                behaviour: .fail(.authenticationRequired(remedy: "Sign in"))
            )
            let registry = try ProviderRegistry(readers: [reader], pinned: [provider])
            let testClock = TestWallClock(Date(timeIntervalSince1970: 1_700_000_000))
            let coordinator = try UsageCoordinator(
                registry: registry,
                stateStore: InMemoryProviderStateStore(),
                snapshotStore: InMemoryProviderSnapshotStore(),
                wallClock: testClock,
                sleeper: sleeper,
                diagnostics: diagnostics
            )

            // 1. Initial scheduled read fails with authenticationRequired; episode starts unconsumed
            await coordinator.refresh(provider, intent: .scheduled)
            XCTAssertEqual(reader.readCount, 1)
            var state = await coordinator.states()[provider]
            XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in"))
            XCTAssertEqual(state?.hasConsumedAuthRecovery, false, "Initial failure starts episode with bypass unconsumed")

            // 2. Over 30 seconds later (advance 31s), a timer/wake fires with .scheduled intent
            testClock.advance(by: 31.0)
            await coordinator.refresh(provider, intent: .scheduled)
            XCTAssertEqual(reader.readCount, 2)
            state = await coordinator.states()[provider]
            XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in"))
            XCTAssertEqual(state?.hasConsumedAuthRecovery, false, "Automatic scheduled auth failure must not spend user-only recovery bypass")

            // 3. Mark signs in and clicks Refresh 1 second later (well inside the 30s floor from attempt 2)
            testClock.advance(by: 1.0)
            await coordinator.refresh(provider, intent: .userInitiated)
            XCTAssertEqual(reader.readCount, 3, "User-initiated recovery after automatic auth failure must be admitted inside 30s floor")
            state = await coordinator.states()[provider]
            XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in"))
            XCTAssertEqual(state?.hasConsumedAuthRecovery, true, "User recovery attempt has now been consumed")
        }
    }

    func testUnknownErrorDoesNotCarryConsumedRecoveryIntoNewAuthenticationEpisodeForClaudeAndCodex() async throws {
        struct ArbitraryTestError: Error, Sendable {}

        for provider in [ProviderID.claude, ProviderID.codex] {
            let desc: ReaderDescriptor = {
                switch provider {
                case .claude: return try! FakeReader.claudeDescriptor()
                case .codex: return try! FakeReader.codexDescriptor()
                default: fatalError()
                }
            }()

            let reader = try FakeReader(
                descriptor: desc,
                behaviour: .fail(.authenticationRequired(remedy: "Sign in"))
            )
            let registry = try ProviderRegistry(readers: [reader], pinned: [provider])
            let testClock = TestWallClock(Date(timeIntervalSince1970: 1_700_000_000))
            let coordinator = try UsageCoordinator(
                registry: registry,
                stateStore: InMemoryProviderStateStore(),
                snapshotStore: InMemoryProviderSnapshotStore(),
                wallClock: testClock,
                sleeper: sleeper,
                diagnostics: diagnostics
            )

            // 1. Scheduled read returns .authenticationRequired; episode starts unconsumed
            await coordinator.refresh(provider, intent: .scheduled)
            XCTAssertEqual(reader.readCount, 1)
            var state = await coordinator.states()[provider]
            XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in"))
            XCTAssertEqual(state?.hasConsumedAuthRecovery, false, "Initial failure starts episode with bypass unconsumed")

            // 2. Five seconds later, user recovery is admitted inside the 30s floor.
            // Launch marks bypass consumed. That recovery throws an arbitrary non-ReadFailure error.
            testClock.advance(by: 5.0)
            reader.setBehaviour(.failGeneric(ArbitraryTestError()))
            await coordinator.refresh(provider, intent: .userInitiated)
            XCTAssertEqual(reader.readCount, 2)
            state = await coordinator.states()[provider]
            XCTAssertEqual(state?.status, .failed("Unknown error"))
            XCTAssertEqual(state?.hasConsumedAuthRecovery, false, "Generic unknown outcome must reset hasConsumedAuthRecovery")

            // 3. Generic backoff expires; scheduled read returns .authenticationRequired
            let nextAttemptAt = try XCTUnwrap(state?.nextAttemptAt)
            testClock.advance(by: max(31.0, nextAttemptAt.timeIntervalSince(testClock.now)))
            reader.setBehaviour(.fail(.authenticationRequired(remedy: "Sign in")))
            await coordinator.refresh(provider, intent: .scheduled)
            XCTAssertEqual(reader.readCount, 3)
            state = await coordinator.states()[provider]
            XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in"))
            XCTAssertEqual(state?.hasConsumedAuthRecovery, false, "New authentication episode entered from non-auth must start unconsumed")

            // 4. User refreshes 1 second later; must be admitted inside 30s floor and issue real request
            testClock.advance(by: 1.0)
            await coordinator.refresh(provider, intent: .userInitiated)
            XCTAssertEqual(reader.readCount, 4, "User refresh in new authentication episode must be admitted inside 30s floor")
            state = await coordinator.states()[provider]
            XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in"))
            XCTAssertEqual(state?.hasConsumedAuthRecovery, true, "Bypass is now consumed for this episode")
        }
    }

    func testCoordinatorAdvancesPast30SecondFloorClaudeDoesNotResendRejectedCredentialB() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)

        // Credential source provides:
        // Attempt 1 (scheduled): obsA (credA) -> 403
        // Attempt 2 (userInitiated at T+5s): obsA (credA) -> 401, obsB (credB) -> 401 retry
        // Attempt 3 (userInitiated at T+36s, > 30s floor): obsA (credB) -> MUST NOT make network call!
        let credSource = ClaudeFakeCredentialSource(credentials: [
            credA, // Attempt 1 scheduled: obsA
            credA, // Attempt 2 userInitiated: obsA
            credB, // Attempt 2 userInitiated: obsB
            credB  // Attempt 3 userInitiated (>30s floor): obsA
        ])

        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 403, body: Data()), // Attempt 1 (tok_A)
            ClaudeUsageResponse(status: 401, body: Data()), // Attempt 2 (tok_A)
            ClaudeUsageResponse(status: 401, body: Data())  // Attempt 2 retry (tok_B)
        ])

        let testClock = TestWallClock(Date(timeIntervalSince1970: 1_700_000_000))
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport, clock: testClock)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: testClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // 1. Initial scheduled read fails with 403
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(transport.requests.count, 1)
        var state = await coordinator.states()[.claude]
        XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in with Claude Code"))
        XCTAssertEqual(state?.hasConsumedAuthRecovery, false)

        // 2. User clicks refresh inside 30s floor (T+5s):
        // Admitted by coordinator because hasConsumedAuthRecovery == false.
        // Reader sends tok_A (401), observes tok_B, retries tok_B (401).
        // Total transport calls = 3 (1 initial + 2 user attempt).
        testClock.advance(by: 5.0)
        await coordinator.refresh(.claude, intent: .userInitiated)
        XCTAssertEqual(transport.requests.count, 3)
        state = await coordinator.states()[.claude]
        XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in with Claude Code"))
        XCTAssertEqual(state?.hasConsumedAuthRecovery, true, "Coordinator marks bypass consumed")

        // 3. User clicks refresh again after 30s floor expires (T+36s, >30s since attempt 2):
        // Coordinator admits the read because 30s floor has passed.
        // Reader sees rejected fingerprint B with bypass already spent -> throws locally without network call!
        testClock.advance(by: 31.0)
        await coordinator.refresh(.claude, intent: .userInitiated)
        // Assert admission BEFORE asserting the request count. Without this the test
        // passes just as happily if the coordinator wrongly denies the third refresh
        // before the reader is ever invoked — the transport count and the status would
        // both still be right, for entirely the wrong reason. Observation 4 proves the
        // read reached ClaudeUsageReader, which makes the count below mean what it says:
        // the reader suppressed it locally.
        XCTAssertEqual(credSource.observationCount, 4, "Third refresh must be admitted and reach the reader, not denied by the coordinator")
        XCTAssertEqual(transport.requests.count, 3, "Attempt after 30s floor must make ZERO network calls because B is rejected and bypass is spent")
        state = await coordinator.states()[.claude]
        XCTAssertEqual(state?.status, .authenticationRequired(remedy: "Sign in with Claude Code"))
    }

    func testProviderSpawnFailedRecordsDiagnosticDetailWithDistinctMessage() async throws {
        let failureDetail = "Antigravity spawn failed: process execution failed: posix_spawn error 2"
        let antigravity = try FakeReader(
            descriptor: FakeReader.antigravityDescriptor(),
            behaviour: .fail(ReadFailure.unavailable(.providerSpawnFailed(failureDetail)))
        )
        let registry = try ProviderRegistry(readers: [antigravity], pinned: [.antigravity])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.antigravity, intent: .scheduled)

        let state = await coordinator.states()[.antigravity]
        XCTAssertEqual(state?.status, .unavailable(.providerSpawnFailed(failureDetail)))

        // Verify that diagnostics recorded the failure with the exact detail string
        let failureEvents = diagnostics.events.filter {
            if case .failure(let provider, reason: .providerUnavailable, detail: let detail) = $0 {
                return provider == .antigravity && detail == failureDetail
            }
            return false
        }
        XCTAssertEqual(failureEvents.count, 1, "Coordinator must forward providerSpawnFailed diagnostic detail to diagnostics")
    }

    /// L1: Proves that each of the eight Unavailability cases maps to a distinct, actionable detail string.
    func testDiagnosticsMappingForUnavailabilityCasesProduceDistinctDetails() async throws {
        let allUnavailabilityCases: [Unavailability] = [
            .providerNotRunning,
            .credentialMissing,
            .endpointNotFound,
            .authorizationNeededNotAsked,
            .providerBinaryMissing,
            .providerSpawnFailed("spawn process failed with exit code 1"),
            .providerNotReady,
            .authorizationDeclined
        ]

        var recordedDetails: [(Unavailability, String)] = []

        for unavail in allUnavailabilityCases {
            let testDiagnostics = RecordingDiagnostics()
            let reader = try FakeReader(
                descriptor: FakeReader.claudeDescriptor(),
                behaviour: .fail(.unavailable(unavail))
            )
            let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
            let coordinator = try UsageCoordinator(
                registry: registry,
                stateStore: InMemoryProviderStateStore(),
                snapshotStore: InMemoryProviderSnapshotStore(),
                wallClock: wallClock,
                sleeper: sleeper,
                diagnostics: testDiagnostics
            )

            await coordinator.refresh(.claude, intent: .scheduled)

            guard let event = testDiagnostics.events.first else {
                XCTFail("Coordinator must record diagnostic event for \(unavail)")
                continue
            }

            guard case .failure(let provider, reason: .providerUnavailable, detail: let detail) = event else {
                XCTFail("Event must be .failure(.claude, reason: .providerUnavailable), got \(event)")
                continue
            }

            XCTAssertEqual(provider, .claude)
            guard let detailText = detail, !detailText.isEmpty else {
                XCTFail("Detail must be non-nil and non-empty for \(unavail), got \(String(describing: detail))")
                continue
            }

            recordedDetails.append((unavail, detailText))
        }

        XCTAssertEqual(recordedDetails.count, allUnavailabilityCases.count, "Must record details for all unavailability cases")

        // Pairwise assertion: no two distinct unavailability causes produce the same detail string
        for (i, (causeA, detailA)) in recordedDetails.enumerated() {
            for (causeB, detailB) in recordedDetails.dropFirst(i + 1) {
                XCTAssertNotEqual(
                    detailA,
                    detailB,
                    "Unavailability cases \(causeA) and \(causeB) must produce distinct detail strings, but both produced: \"\(detailA)\""
                )
            }
        }

        XCTAssertEqual(
            recordedDetails.first(where: { $0.0 == .authorizationDeclined })?.1,
            "keychain access denied",
            "authorizationDeclined must record neutral keychain access denied diagnostic detail"
        )
    }

    func testAutomaticReadDeferredWhenGateClosedForScheduledAndWake() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading(used: 30))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])

        let initialPolling = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: wallClock.now.addingTimeInterval(60),
            lastAttempt: wallClock.now.addingTimeInterval(-100),
            consecutiveFailures: 2
        )
        try stateStore.save(initialPolling)
        let initialSnapshot = try ProviderSnapshot(
            provider: .claude,
            reading: makeReading(used: 25),
            source: FakeReader.claudeDescriptor().source,
            sourceDisplayName: FakeReader.claudeDescriptor().sourceDisplayName,
            readAt: wallClock.now.addingTimeInterval(-200)
        )
        try snapshotStore.save(initialSnapshot)

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics,
            automaticReadsAllowed: { false }
        )

        let statesBefore = await coordinator.states()
        let stateBefore = try XCTUnwrap(statesBefore[.claude])

        // 1. .scheduled intent
        let scheduledResult = await coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .denied(let scheduledReason, let scheduledState) = scheduledResult else {
            XCTFail("Expected .denied for scheduled read with closed gate, got \(scheduledResult)")
            return
        }
        XCTAssertEqual(scheduledReason, .automaticReadsPaused)
        XCTAssertEqual(scheduledState.consecutiveFailures, 2)
        XCTAssertEqual(scheduledState.hasConsumedAuthRecovery, false)
        XCTAssertEqual(scheduledState.nextAttemptAt, initialPolling.nextAttemptAt)
        XCTAssertEqual(scheduledState.lastAttempt, initialPolling.lastAttempt)
        XCTAssertEqual(claude.readCount, 0)

        // Ensure stores and coordinator state untouched
        let statesAfterScheduled = await coordinator.states()
        let stateAfterScheduled = try XCTUnwrap(statesAfterScheduled[.claude])
        XCTAssertEqual(stateAfterScheduled, stateBefore)
        XCTAssertEqual(stateStore.load(.claude)?.consecutiveFailures, 2)
        XCTAssertEqual(snapshotStore.load(.claude)?.readAt, initialSnapshot.readAt)

        // Diagnostic recorded exactly one deferred event, no failures
        XCTAssertEqual(diagnostics.events.count, 1)
        XCTAssertEqual(diagnostics.events.first, .automaticReadAdmission(.claude, intent: .scheduled, allowed: false))

        // 2. .wake intent
        let wakeResult = await coordinator.refreshOne(.claude, intent: .wake)
        guard case .denied(let wakeReason, let wakeState) = wakeResult else {
            XCTFail("Expected .denied for wake read with closed gate, got \(wakeResult)")
            return
        }
        XCTAssertEqual(wakeReason, .automaticReadsPaused)
        XCTAssertEqual(wakeState.consecutiveFailures, 2)
        XCTAssertEqual(wakeState.hasConsumedAuthRecovery, false)
        XCTAssertEqual(wakeState.nextAttemptAt, initialPolling.nextAttemptAt)
        XCTAssertEqual(claude.readCount, 0)

        // Ensure stores and coordinator state still untouched
        let statesAfterWake = await coordinator.states()
        let stateAfterWake = try XCTUnwrap(statesAfterWake[.claude])
        XCTAssertEqual(stateAfterWake, stateBefore)

        // Diagnostic recorded second deferred event, still no failures
        XCTAssertEqual(diagnostics.events.count, 2)
        XCTAssertEqual(diagnostics.events[1], .automaticReadAdmission(.claude, intent: .wake, allowed: false))
    }

    func testUserInitiatedBypassesClosedGateAndEnforcesRateLimit() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading(used: 30))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics,
            automaticReadsAllowed: { false }
        )

        // User initiated bypasses closed gate
        let result1 = await coordinator.refreshOne(.claude, intent: .userInitiated)
        guard case .completed(let state1) = result1 else {
            XCTFail("Expected .completed, got \(result1)")
            return
        }
        XCTAssertEqual(state1.status, .live)
        XCTAssertEqual(claude.readCount, 1)
        // User initiated does not log automaticReadAdmission
        XCTAssertFalse(diagnostics.events.contains(where: {
            if case .automaticReadAdmission = $0 { return true }
            return false
        }))

        // Immediate subsequent userInitiated is rate-limited by minimum interval floor
        let result2 = await coordinator.refreshOne(.claude, intent: .userInitiated)
        guard case .denied(let reason, _) = result2 else {
            XCTFail("Expected .denied for immediate refresh, got \(result2)")
            return
        }
        guard case .minimumInterval = reason else {
            XCTFail("Expected .minimumInterval, got \(reason)")
            return
        }
        XCTAssertEqual(claude.readCount, 1)
    }

    func testGateOpenLogsAdmittedOnlyForActuallyAdmittedAutomaticReads() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading(used: 30))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics,
            automaticReadsAllowed: { true }
        )

        let result1 = await coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .completed = result1 else {
            XCTFail("Expected .completed, got \(result1)")
            return
        }
        XCTAssertEqual(claude.readCount, 1)
        XCTAssertEqual(diagnostics.events.count, 1)
        XCTAssertEqual(diagnostics.events.first, .automaticReadAdmission(.claude, intent: .scheduled, allowed: true))

        // Subsequent immediate scheduled read is denied by admission policy (e.g. rateLimited / notDueForRefresh)
        let result2 = await coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .denied = result2 else {
            XCTFail("Expected .denied, got \(result2)")
            return
        }
        XCTAssertEqual(claude.readCount, 1)
        // No second automaticReadAdmission event was logged because it was denied by policy, not admitted
        XCTAssertEqual(diagnostics.events.count, 1)
    }

    func testNilGatePreservesExistingBehaviorWithoutAdmissionDiagnostics() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading(used: 30))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics,
            automaticReadsAllowed: nil
        )

        let result = await coordinator.refreshOne(.claude, intent: .scheduled)
        guard case .completed = result else {
            XCTFail("Expected .completed, got \(result)")
            return
        }
        XCTAssertEqual(claude.readCount, 1)
        XCTAssertTrue(diagnostics.events.isEmpty)
    }

    // MARK: - Settings Window Tests (Plan 2026-09-24)

    // Test 8: Red first. Coordinator lastFailure state tracking
    func testCoordinatorLastFailureStateTracking() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading(used: 30))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let stream = await coordinator.observe()
        final class EmissionCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var _latest: [ProviderID: ProviderState]?

            var latestClaude: ProviderState? {
                lock.lock()
                defer { lock.unlock() }
                return _latest?[.claude]
            }

            func update(_ value: [ProviderID: ProviderState]) {
                lock.lock()
                defer { lock.unlock() }
                _latest = value
            }
        }

        let collector = EmissionCollector()
        let observationTask = Task {
            for await update in stream {
                collector.update(update)
            }
        }
        defer { observationTask.cancel() }

        func waitPublished() async throws -> ProviderState {
            for _ in 0..<100 {
                if let state = collector.latestClaude, state.status != .refreshing {
                    return state
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            return try XCTUnwrap(collector.latestClaude)
        }

        // 1. Initial state: lastFailure is nil
        let initial = try await waitPublished()
        XCTAssertNil(initial.lastFailure)

        // 2. .transport("connection refused") failure sets cause == .transport, detail containing msg, at == lastCompleted
        wallClock.advance(by: 35)
        claude.setBehaviour(.fail(.transport("connection refused")))
        await coordinator.refresh(.claude, intent: .userInitiated)
        let failClaude1 = try await waitPublished()
        XCTAssertEqual(failClaude1.status, .failed("connection refused"))
        let record1 = try XCTUnwrap(failClaude1.lastFailure)
        XCTAssertEqual(record1.cause, .transport)
        XCTAssertTrue(record1.detail.contains("connection refused"))
        XCTAssertEqual(record1.at, failClaude1.lastCompleted)

        // 3. A following success keeps lastFailure while status is .live
        wallClock.advance(by: 35)
        claude.setBehaviour(.succeed(try makeReading(used: 40)))
        await coordinator.refresh(.claude, intent: .userInitiated)
        let liveClaude = try await waitPublished()
        XCTAssertEqual(liveClaude.status, .live)
        let record2 = try XCTUnwrap(liveClaude.lastFailure)
        XCTAssertEqual(record2.cause, .transport)
        XCTAssertEqual(record2.detail, record1.detail)

        // 4. A later .invalidPayload replaces it with cause == .invalidPayload
        wallClock.advance(by: 35)
        claude.setBehaviour(.fail(.invalidPayload("malformed json")))
        await coordinator.refresh(.claude, intent: .userInitiated)
        let failClaude2 = try await waitPublished()
        let record3 = try XCTUnwrap(failClaude2.lastFailure)
        XCTAssertEqual(record3.cause, .invalidPayload)
        XCTAssertEqual(record3.detail, "malformed json")

        // 5. Timeout gives .timedOut
        wallClock.advance(by: 35)
        claude.setBehaviour(.failGeneric(TimeoutError()))
        await coordinator.refresh(.claude, intent: .userInitiated)
        let failClaude3 = try await waitPublished()
        let record4 = try XCTUnwrap(failClaude3.lastFailure)
        XCTAssertEqual(record4.cause, .timedOut)
        XCTAssertEqual(record4.detail, "Request timed out")

        // 6. 429 gives .rateLimited(until:)
        wallClock.advance(by: 35)
        let rateLimitUntil = wallClock.now.addingTimeInterval(30)
        claude.setBehaviour(.fail(.rateLimited(until: rateLimitUntil)))
        await coordinator.refresh(.claude, intent: .userInitiated)
        let failClaude4 = try await waitPublished()
        let record5 = try XCTUnwrap(failClaude4.lastFailure)
        XCTAssertEqual(record5.cause, .rateLimited(until: rateLimitUntil))

        // 7. Unknown error gives .unknown with its description
        wallClock.advance(by: 35)
        struct CustomUnknownError: Error, LocalizedError {
            var errorDescription: String? { "weird network crash" }
        }
        claude.setBehaviour(.failGeneric(CustomUnknownError()))
        await coordinator.refresh(.claude, intent: .userInitiated)
        let failClaude5 = try await waitPublished()
        let record6 = try XCTUnwrap(failClaude5.lastFailure)
        XCTAssertEqual(record6.cause, .unknown)
        XCTAssertTrue(record6.detail.contains("weird network crash"))

        // 8. Cancelled read does not set lastFailure (retains existing record6)
        wallClock.advance(by: 35)
        claude.setBehaviour(.failGeneric(CancellationError()))
        await coordinator.refresh(.claude, intent: .userInitiated)
        let cancelClaude = try await waitPublished()
        XCTAssertEqual(cancelClaude.lastFailure?.cause, .unknown)

        // 9. State restored from ProviderPollingState has no lastFailure
        let pollingState = failClaude5.pollingState(for: .claude)
        let restored = ProviderState(from: pollingState)
        XCTAssertNil(restored.lastFailure)
    }

    // Test 8a: Red first. nextScheduledReadFloor gate evaluation
    func testNextScheduledReadFloor() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let desc = try FakeReader.claudeDescriptor()

        // 1. notBefore only
        let s1 = ProviderState(notBefore: now.addingTimeInterval(500))
        XCTAssertEqual(CoordinatorStatusItem.nextScheduledReadFloor(state: s1, descriptor: desc, now: now), now.addingTimeInterval(500))

        // 2. attempt floor only (lastAttempt -10s + 30s minInterval = +20s)
        let s2 = ProviderState(lastAttempt: now.addingTimeInterval(-10))
        XCTAssertEqual(CoordinatorStatusItem.nextScheduledReadFloor(state: s2, descriptor: desc, now: now), now.addingTimeInterval(20))

        // 3. backoff only
        let s3 = ProviderState(nextAttemptAt: now.addingTimeInterval(120))
        XCTAssertEqual(CoordinatorStatusItem.nextScheduledReadFloor(state: s3, descriptor: desc, now: now), now.addingTimeInterval(120))

        // 4. all three set (latest wins: notBefore 500, attempt floor 20, backoff 120 -> 500)
        let s4 = ProviderState(
            nextAttemptAt: now.addingTimeInterval(120),
            notBefore: now.addingTimeInterval(500),
            lastAttempt: now.addingTimeInterval(-10)
        )
        XCTAssertEqual(CoordinatorStatusItem.nextScheduledReadFloor(state: s4, descriptor: desc, now: now), now.addingTimeInterval(500))

        // 5. completion floor later than all three -> ignored (attempt floor 20, completion floor 40 -> returns 20)
        let s5 = ProviderState(
            lastAttempt: now.addingTimeInterval(-10),
            lastCompleted: now.addingTimeInterval(10)
        )
        XCTAssertEqual(CoordinatorStatusItem.nextScheduledReadFloor(state: s5, descriptor: desc, now: now), now.addingTimeInterval(20))

        // 6. none set -> nil
        let s6 = ProviderState()
        XCTAssertNil(CoordinatorStatusItem.nextScheduledReadFloor(state: s6, descriptor: desc, now: now))

        // 7. future lastAttempt and no other gate -> nil (attempt floor guarded by lastAttempt <= now)
        let s7 = ProviderState(lastAttempt: now.addingTimeInterval(600))
        XCTAssertNil(CoordinatorStatusItem.nextScheduledReadFloor(state: s7, descriptor: desc, now: now))
    }
}
