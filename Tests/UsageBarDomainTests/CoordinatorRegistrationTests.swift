import XCTest
@testable import UsageBarDomain

final class CoordinatorRegistrationTests: XCTestCase {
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

    func testValidRegistrationWithPinnedProviders() async throws {
        let claude = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        let codex = try FakeReader(descriptor: FakeReader.codexDescriptor())
        let ag = try FakeReader(descriptor: FakeReader.antigravityDescriptor())

        let registry = try ProviderRegistry(
            readers: [claude, codex, ag],
            pinned: [.claude, .antigravity]
        )

        XCTAssertEqual(registry.pinned, [.claude, .antigravity])
        XCTAssertEqual(registry.readers.count, 3)
        XCTAssertEqual(registry.descriptors.count, 3)

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let states = await coordinator.states()
        XCTAssertEqual(states.count, 3)
        XCTAssertEqual(states[.claude]?.status, .idle)
        XCTAssertEqual(states[.codex]?.status, .idle)
        XCTAssertEqual(states[.antigravity]?.status, .idle)
    }

    func testEmptyPinnedIsAccepted() async throws {
        let claude = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        let registry = try ProviderRegistry(readers: [claude], pinned: [])
        XCTAssertEqual(registry.pinned, [])

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )
        let states = await coordinator.states()
        XCTAssertEqual(states.count, 1)
    }

    func testRejectsNonFreeCollectionCost() throws {
        let nonFree = try FakeReader(descriptor: FakeReader.claudeDescriptor(cost: .startsModelSession))
        XCTAssertThrowsError(try ProviderRegistry(readers: [nonFree], pinned: [])) { error in
            XCTAssertEqual(error as? CoordinatorConfigurationError, .nonFreeCollectionCost(.claude))
        }
    }

    func testRejectsDuplicateProviderAcrossReaders() throws {
        let reader1 = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        let reader2 = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        XCTAssertThrowsError(try ProviderRegistry(readers: [reader1, reader2], pinned: [])) { error in
            XCTAssertEqual(error as? CoordinatorConfigurationError, .duplicateProvider(.claude))
        }
    }

    func testRejectsPinnedProviderNotRegistered() throws {
        let claude = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        XCTAssertThrowsError(try ProviderRegistry(readers: [claude], pinned: [.codex])) { error in
            XCTAssertEqual(error as? CoordinatorConfigurationError, .pinnedProviderNotRegistered(.codex))
        }
    }

    func testRejectsDuplicatePinnedProvider() throws {
        let claude = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        XCTAssertThrowsError(try ProviderRegistry(readers: [claude], pinned: [.claude, .claude])) { error in
            XCTAssertEqual(error as? CoordinatorConfigurationError, .duplicatePinnedProvider(.claude))
        }
    }

    func testRejectsInvalidTimeout() throws {
        let claude = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])

        XCTAssertThrowsError(
            try UsageCoordinator(
                registry: registry,
                stateStore: stateStore,
                snapshotStore: snapshotStore,
                wallClock: wallClock,
                sleeper: sleeper,
                diagnostics: diagnostics,
                timeout: .seconds(0)
            )
        ) { error in
            XCTAssertEqual(error as? CoordinatorConfigurationError, .invalidTimeout(.seconds(0)))
        }

        XCTAssertThrowsError(
            try UsageCoordinator(
                registry: registry,
                stateStore: stateStore,
                snapshotStore: snapshotStore,
                wallClock: wallClock,
                sleeper: sleeper,
                diagnostics: diagnostics,
                timeout: .seconds(-5)
            )
        ) { error in
            XCTAssertEqual(error as? CoordinatorConfigurationError, .invalidTimeout(.seconds(-5)))
        }
    }

    func testRestoresStateAndSnapshotOnInitialisation() async throws {
        let claude = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])

        let now = wallClock.now
        let next = now.addingTimeInterval(300)
        try stateStore.save(ProviderPollingState(
            provider: .claude,
            nextAttemptAt: next,
            consecutiveFailures: 2
        ))

        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [], pools: []),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-60)
        )
        try snapshotStore.save(snapshot)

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
        XCTAssertEqual(state.status, .idle)
        XCTAssertNil(state.flight)
        XCTAssertEqual(state.consecutiveFailures, 2)
        XCTAssertEqual(state.nextAttemptAt, next)
        XCTAssertEqual(state.lastGood, snapshot)
    }
}
