import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

final class CoordinatorPersistenceTests: XCTestCase {
    private var stateStore: RecordingProviderStateStore!
    private var snapshotStore: RecordingProviderSnapshotStore!
    private var wallClock: TestWallClock!
    private var sleeper: TestSleeper!
    private var diagnostics: RecordingDiagnostics!

    override func setUp() {
        super.setUp()
        stateStore = RecordingProviderStateStore()
        snapshotStore = RecordingProviderSnapshotStore()
        wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        sleeper = TestSleeper()
        diagnostics = RecordingDiagnostics()
    }

    private func makeReading() throws -> ProviderReading {
        ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "w1"),
                    pool: try QuotaPool(validating: "p1"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 20),
                    resetsAt: wallClock.now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
    }

    private func makeDesktopDescriptor() throws -> ReaderDescriptor {
        try ReaderDescriptor(
            provider: .claude,
            presentation: ProviderPresentation(
                displayName: "Claude",
                compactLabel: "CL",
                accessibilityName: "Claude",
                corePool: ClaudeUsageDecoder.subscriptionPoolID
            ),
            source: try SourceID(validating: "claude.desktop.local"),
            sourceDisplayName: "Claude Desktop",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )
    }

    private func makeClaudeSnapshot(
        source: SourceID,
        sourceDisplayName: String,
        readAt: Date
    ) throws -> ProviderSnapshot {
        ProviderSnapshot(
            provider: .claude,
            reading: try makeReading(),
            source: source,
            sourceDisplayName: sourceDisplayName,
            readAt: readAt
        )
    }

    func testPreReadSaveRecordsInFlightStateBeforeReadCompletes() async throws {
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

        let task = Task {
            await coordinator.refresh(.claude, intent: .scheduled)
        }

        await claude.waitUntilEntered()

        // Verify that stateStore has recorded 1 save before read returns
        XCTAssertEqual(stateStore.saveCount, 1)
        let preReadState = try XCTUnwrap(stateStore.savedStates.first)
        XCTAssertEqual(preReadState.provider, .claude)
        XCTAssertEqual(preReadState.lastAttempt, wallClock.now)
        XCTAssertEqual(snapshotStore.saveCount, 0)

        claude.release()
        await task.value

        // Post-read: 2 saves on stateStore (pre-read + terminal), 1 save on snapshotStore
        XCTAssertEqual(stateStore.saveCount, 2)
        XCTAssertEqual(snapshotStore.saveCount, 1)
    }

    func testPostReadSaveOnFailurePersistsUpdatedState() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.transport("Server disconnected"))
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

        // 1 pre-read save + 1 post-failure save
        XCTAssertEqual(stateStore.saveCount, 2)
        let finalSavedState = try XCTUnwrap(stateStore.savedStates.last)
        XCTAssertEqual(finalSavedState.consecutiveFailures, 1)
        XCTAssertEqual(finalSavedState.nextAttemptAt, wallClock.now.addingTimeInterval(5))
        XCTAssertEqual(snapshotStore.saveCount, 0)

    }

    func testStoreSaveFailurePreservesInProcessProtection() async throws {
        stateStore.shouldThrowOnSave = true
        snapshotStore.shouldThrowOnSave = true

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
        XCTAssertEqual(claude.readCount, 1)

        // Diagnostics recorded save failures
        XCTAssertTrue(diagnostics.events.contains(.failure(.claude, reason: .stateSaveFailed)))

        // In-memory state remains authoritative: immediate second refresh must be refused
        await coordinator.refresh(.claude, intent: .scheduled)
        await coordinator.refresh(.claude, intent: .userInitiated)
        XCTAssertEqual(claude.readCount, 1, "In-memory Retry-After protection must survive store save failure")
    }

    func testSecondCoordinatorInstanceRestoresRetryAfterAndRefusesEarlyRead() async throws {
        let retryUntil = wallClock.now.addingTimeInterval(600)
        let claude1 = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.rateLimited(until: retryUntil))
        )
        let registry1 = try ProviderRegistry(readers: [claude1], pinned: [.claude])
        let coordinator1 = try UsageCoordinator(
            registry: registry1,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator1.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(claude1.readCount, 1)

        // Construct genuinely new Coordinator 2 over the same store
        let claude2 = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading())
        )
        let registry2 = try ProviderRegistry(readers: [claude2], pinned: [.claude])
        let coordinator2 = try UsageCoordinator(
            registry: registry2,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let states = await coordinator2.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.notBefore, retryUntil)

        // Early attempt on Coordinator 2 must be refused
        await coordinator2.refresh(.claude, intent: .scheduled)
        await coordinator2.refresh(.claude, intent: .userInitiated)
        XCTAssertEqual(claude2.readCount, 0, "Second coordinator instance must restore Retry-After and refuse early reads")
    }

    func testRestartDuringAdmittedFlightPersistsFloorAndRefusesEarlyAttempt() async throws {
        let claude1 = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .blockUntilReleased(try makeReading())
        )
        let registry1 = try ProviderRegistry(readers: [claude1], pinned: [.claude])
        let coordinator1 = try UsageCoordinator(
            registry: registry1,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let task1 = Task {
            await coordinator1.refresh(.claude, intent: .scheduled)
        }
        await claude1.waitUntilEntered()

        // Coordinator 1 is currently in-flight; pre-read admission has been persisted with lastAttempt = t0
        // Now simulate a crash/restart by constructing Coordinator 2 over the same store at t0 + 10s (inside 30s floor)
        wallClock.advance(by: 10)
        let claude2 = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading())
        )
        let registry2 = try ProviderRegistry(readers: [claude2], pinned: [.claude])
        let coordinator2 = try UsageCoordinator(
            registry: registry2,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator2.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(claude2.readCount, 0, "Restart during flight must restore persisted lastAttempt floor and refuse early read")

        claude1.release()
        await task1.value
    }

    /// Tests missing-record isolation at the coordinator level across multiple registered providers.
    ///
    /// Composition note: Store-level individual file corruption isolation is verified in:
    /// - Tests/UsageBarDomainTests/FileProviderStateStoreTests.swift:37 (testACorruptProviderFileDoesNotAffectOthers)
    /// - Tests/UsageBarDomainTests/FileSnapshotCacheTests.swift:73 (testACorruptProviderCacheDoesNotAffectOthers)
    func testMissingRecordIsolationComposedWithRealStoreCorruptionEvidence() async throws {
        let snapClaude = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [], pools: []),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: wallClock.now.addingTimeInterval(-60)
        )
        let snapAG = ProviderSnapshot(
            provider: .antigravity,
            reading: ProviderReading(windows: [], pools: []),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            readAt: wallClock.now.addingTimeInterval(-60)
        )
        try snapshotStore.save(snapClaude)
        try snapshotStore.save(snapAG)
        // Codex has missing record (nil)

        let claude = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        let codex = try FakeReader(descriptor: FakeReader.codexDescriptor())
        let ag = try FakeReader(descriptor: FakeReader.antigravityDescriptor())
        let registry = try ProviderRegistry(readers: [claude, codex, ag], pinned: [.claude, .codex, .antigravity])

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let states = await coordinator.states()
        XCTAssertEqual(states[.claude]?.lastGood?.provider, .claude)
        XCTAssertEqual(states[.antigravity]?.lastGood?.provider, .antigravity)
        XCTAssertNil(states[.codex]?.lastGood, "Missing record for one provider must leave others restoring successfully")
    }

    func testProviderWithRetainsLastGoodFalseNeverRestoresSnapshotAtStartup() async throws {
        let snapClaude = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [], pools: []),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: wallClock.now.addingTimeInterval(-60)
        )
        let snapAG = ProviderSnapshot(
            provider: .antigravity,
            reading: ProviderReading(windows: [], pools: []),
            source: try SourceID(validating: "ag.source"),
            sourceDisplayName: "Antigravity",
            readAt: wallClock.now.addingTimeInterval(-60)
        )
        try snapshotStore.save(snapClaude)
        try snapshotStore.save(snapAG)

        let claude = try FakeReader(descriptor: FakeReader.claudeDescriptor()) // retainsLastGoodOnFailure: true
        let agDescriptor = try ReaderDescriptor(
            provider: .antigravity,
            presentation: ProviderPresentation(displayName: "AG", compactLabel: "AG", accessibilityName: "AG", corePool: try! QuotaPool(validating: "gemini")),
            source: try SourceID(validating: "ag.source"),
            sourceDisplayName: "AG",
            cost: .free,
            pollInterval: 60,
            minimumInterval: 5,
            retainsLastGoodOnFailure: false
        )
        let ag = try FakeReader(descriptor: agDescriptor)
        let registry = try ProviderRegistry(readers: [claude, ag], pinned: [.claude, .antigravity])

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let states = await coordinator.states()
        XCTAssertNotNil(states[.claude]?.lastGood, "retainsLastGoodOnFailure: true must restore snapshot at startup")
        XCTAssertNil(states[.antigravity]?.lastGood, "retainsLastGoodOnFailure: false must never restore snapshot at startup")
    }

    func testStartupRestoresMatchingSourceSnapshotWithOriginalReadAtAndLoadsOnce() async throws {
        let claudeDescriptor = try FakeReader.claudeDescriptor()
        let originalReadAt = wallClock.now.addingTimeInterval(-60)
        let snapshot = try makeClaudeSnapshot(
            source: claudeDescriptor.source,
            sourceDisplayName: claudeDescriptor.sourceDisplayName,
            readAt: originalReadAt
        )
        try snapshotStore.save(snapshot)

        let reader = FakeReader(descriptor: claudeDescriptor)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let states = await coordinator.states()
        let restored = try XCTUnwrap(states[.claude]?.lastGood)
        XCTAssertEqual(restored, snapshot)
        XCTAssertEqual(restored.readAt, originalReadAt)
        XCTAssertEqual(snapshotStore.loadCount, 1, "Startup must load a retained snapshot once")
        XCTAssertEqual(reader.readCount, 0, "Startup restoration must not invoke the reader")
    }

    func testStartupRejectsCLISnapshotForDesktopDescriptorWithoutReading() async throws {
        let cliDescriptor = try FakeReader.claudeDescriptor()
        let cliSnapshot = try makeClaudeSnapshot(
            source: cliDescriptor.source,
            sourceDisplayName: cliDescriptor.sourceDisplayName,
            readAt: wallClock.now.addingTimeInterval(-60)
        )
        try snapshotStore.save(cliSnapshot)

        let desktopReader = FakeReader(descriptor: try makeDesktopDescriptor())
        let registry = try ProviderRegistry(readers: [desktopReader], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let states = await coordinator.states()
        XCTAssertNil(states[.claude]?.lastGood, "A CLI cache must not be restored as a Desktop observation")
        XCTAssertEqual(snapshotStore.loadCount, 1, "Source admission must use the single startup load")
        XCTAssertEqual(desktopReader.readCount, 0, "Startup source rejection must not invoke the reader")
    }

    func testRejectedSourceSnapshotKeepsSanitizedPollingStateWithoutReading() async throws {
        let cliDescriptor = try FakeReader.claudeDescriptor()
        let cliSnapshot = try makeClaudeSnapshot(
            source: cliDescriptor.source,
            sourceDisplayName: cliDescriptor.sourceDisplayName,
            readAt: wallClock.now.addingTimeInterval(-60)
        )
        try snapshotStore.save(cliSnapshot)

        let persistedPolling = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: wallClock.now.addingTimeInterval(120),
            notBefore: wallClock.now.addingTimeInterval(180),
            lastAttempt: wallClock.now.addingTimeInterval(-30),
            consecutiveFailures: 3
        )
        try stateStore.save(persistedPolling)

        let desktopReader = FakeReader(descriptor: try makeDesktopDescriptor())
        let registry = try ProviderRegistry(readers: [desktopReader], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertNil(state.lastGood, "Rejected source snapshot must leave lastGood nil when polling state is preserved")
        XCTAssertEqual(state.nextAttemptAt, persistedPolling.nextAttemptAt)
        XCTAssertEqual(state.notBefore, persistedPolling.notBefore)
        XCTAssertEqual(state.lastAttempt, persistedPolling.lastAttempt)
        XCTAssertEqual(state.consecutiveFailures, persistedPolling.consecutiveFailures)
        XCTAssertEqual(snapshotStore.loadCount, 1, "Source admission must use the single startup snapshot load")
        XCTAssertEqual(stateStore.loadCount, 1, "Startup polling restoration must load persisted state once")
        XCTAssertEqual(desktopReader.readCount, 0, "Startup restoration must not invoke the reader")
    }

    /// A restored snapshot also restores the time and source of the last good read. The seeded polling state makes
    /// the restore go through `ProviderState(from:lastGood:)` (`UsageCoordinator.swift:68`): the memberwise init at
    /// `:70` would leave `nextAttemptAt` nil, so the second assertion proves which init ran (Fable P3-2, 7 Oct 2026).
    func testRestoredSnapshotWithPollingStateRestoresLastSuccess() async throws {
        let cliDescriptor = try FakeReader.claudeDescriptor()
        let cliSnapshot = try makeClaudeSnapshot(
            source: cliDescriptor.source,
            sourceDisplayName: cliDescriptor.sourceDisplayName,
            readAt: wallClock.now.addingTimeInterval(-60)
        )
        try snapshotStore.save(cliSnapshot)

        let persistedPolling = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: wallClock.now.addingTimeInterval(120),
            notBefore: nil,
            lastAttempt: wallClock.now.addingTimeInterval(-30),
            consecutiveFailures: 0
        )
        try stateStore.save(persistedPolling)

        let registry = try ProviderRegistry(readers: [FakeReader(descriptor: cliDescriptor)], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.lastGood, cliSnapshot)
        XCTAssertEqual(state.nextAttemptAt, persistedPolling.nextAttemptAt, "Restore must have used the polling state")
        XCTAssertEqual(
            state.lastSuccess,
            ProviderSuccessRecord(at: cliSnapshot.readAt, sourceDisplayName: cliSnapshot.sourceDisplayName)
        )
    }

    func testReturningCLISourceRestoresItsOwnCachedSnapshot() async throws {
        let cliDescriptor = try FakeReader.claudeDescriptor()
        let cliSnapshot = try makeClaudeSnapshot(
            source: cliDescriptor.source,
            sourceDisplayName: cliDescriptor.sourceDisplayName,
            readAt: wallClock.now.addingTimeInterval(-60)
        )
        try snapshotStore.save(cliSnapshot)

        let desktopReader = FakeReader(descriptor: try makeDesktopDescriptor())
        let desktopRegistry = try ProviderRegistry(readers: [desktopReader], pinned: [.claude])
        let desktopCoordinator = try UsageCoordinator(
            registry: desktopRegistry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )
        let desktopStates = await desktopCoordinator.states()
        XCTAssertNil(desktopStates[.claude]?.lastGood, "CLI snapshot must not be admitted under Desktop descriptor")

        let returningCLIReader = FakeReader(descriptor: cliDescriptor)
        let returningCLIRegistry = try ProviderRegistry(readers: [returningCLIReader], pinned: [.claude])
        let returningCLICoordinator = try UsageCoordinator(
            registry: returningCLIRegistry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let returningStates = await returningCLICoordinator.states()
        let returningState = try XCTUnwrap(returningStates[.claude])
        XCTAssertEqual(returningState.lastGood, cliSnapshot, "Returning to the original source restores its ordinary cache")
        XCTAssertEqual(snapshotStore.loadCount, 2, "Each coordinator must use one startup snapshot load")
        XCTAssertEqual(desktopReader.readCount, 0, "Desktop reader must not be invoked during initialisation")
        XCTAssertEqual(returningCLIReader.readCount, 0, "Returning CLI reader must not be invoked during initialisation")
    }
}
