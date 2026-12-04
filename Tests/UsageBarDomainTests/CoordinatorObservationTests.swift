import XCTest
@testable import UsageBarDomain

final class CoordinatorObservationTests: XCTestCase {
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

    private func makeReading(used: Double = 15) throws -> ProviderReading {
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
            pools: []
        )
    }

    func testObservationYieldsInitialStateAndUpdates() async throws {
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

        let stream = await coordinator.observe()
        var iterator = stream.makeAsyncIterator()

        // Initial emission
        let initial = await iterator.next()
        XCTAssertEqual(initial?[.claude]?.status, .idle)

        let refreshTask = Task {
            await coordinator.refresh(.claude, intent: .scheduled)
        }

        await claude.waitUntilEntered()

        // Intermediate emission: .refreshing
        let refreshing = await iterator.next()
        XCTAssertEqual(refreshing?[.claude]?.status, .refreshing)

        claude.release()
        await refreshTask.value

        // Final emission: .live
        let live = await iterator.next()
        XCTAssertEqual(live?[.claude]?.status, .live)
    }

    func testMultipleObserversReceiveBroadcasts() async throws {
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

        let stream1 = await coordinator.observe()
        let stream2 = await coordinator.observe()

        var iter1 = stream1.makeAsyncIterator()
        var iter2 = stream2.makeAsyncIterator()

        _ = await iter1.next() // initial
        _ = await iter2.next() // initial

        await coordinator.refresh(.claude, intent: .scheduled)

        // Both observers receive updates
        let update1 = await iter1.next()
        let update2 = await iter2.next()

        XCTAssertNotNil(update1)
        XCTAssertNotNil(update2)
    }

    func testSlowObserverDoesNotBlockCoordinator() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(try makeReading(used: 10))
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
        var iterator = stream.makeAsyncIterator()

        // Read initial snapshot
        let initial = await iterator.next()
        XCTAssertEqual(initial?[.claude]?.status, .idle)

        // Run multiple rapid refreshes without reading iterator (slow consumer)
        for i in 1...5 {
            wallClock.advance(by: 35) // satisfy floor
            claude.setBehaviour(.succeed(try makeReading(used: Double(10 + i))))
            await coordinator.refresh(.claude, intent: .scheduled)
        }

        // Coordinator did not hang, state is live with 15%
        let currentStates = await coordinator.states()
        XCTAssertEqual(currentStates[.claude]?.status, .live)
        XCTAssertEqual(currentStates[.claude]?.lastGood?.windows.first?.used.used, 15)

        // The buffering contract is latest-state, not an event log. A slow observer
        // must receive the NEWEST value — not a superseded intermediate one.
        // Asserting merely non-nil would pass while delivering a stale 11%.
        let nextItem = await iterator.next()
        XCTAssertEqual(
            nextItem?[.claude]?.lastGood?.windows.first?.used.used, 15,
            "bufferingNewest(1) must deliver the newest state to a slow observer"
        )
    }

    func testStreamTerminationCleansUpObserverAndDoesNotWedgeCoordinator() async throws {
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

        let observerTask = Task {
            let stream = await coordinator.observe()
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
            // Terminate task/stream
        }
        await observerTask.value
        observerTask.cancel()

        // Wait a brief moment for onTermination task cleanup to complete on actor
        await Task.yield()

        // Coordinator refresh completes normally
        wallClock.advance(by: 35)
        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        XCTAssertEqual(states[.claude]?.status, .live)
    }
}
