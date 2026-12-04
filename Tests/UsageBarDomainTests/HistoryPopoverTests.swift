import XCTest
import Combine
import os
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

final class CountingHistoryReader: UsageHistoryReading, Sendable {
    private struct State: Sendable {
        var readCount = 0
        var onRead: (@Sendable () -> Void)?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(onRead: (@Sendable () -> Void)? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(onRead: onRead))
    }

    var readCount: Int {
        state.withLock { $0.readCount }
    }

    func read(span: HistorySpan, now: Date) -> UsageHistoryRead {
        let cb = state.withLock { state in
            state.readCount += 1
            return state.onRead
        }
        cb?()
        return UsageHistoryRead(
            folder: .present,
            hasRecording: true,
            samples: [],
            recordingStartedAt: nil,
            skippedLines: 0,
            unreadableFiles: 0
        )
    }
}

@MainActor
final class HistoryPopoverTests: XCTestCase {
    private var cancellables: Set<AnyCancellable> = []
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryPopoverTests-\(id)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        cancellables.removeAll()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    private func makeDescriptor(
        provider: ProviderID,
        displayName: String = "Test",
        corePool: QuotaPool? = nil,
        pollInterval: TimeInterval = 300
    ) throws -> ReaderDescriptor {
        try ReaderDescriptor(
            provider: provider,
            presentation: ProviderPresentation(
                displayName: displayName,
                compactLabel: String(displayName.prefix(2)),
                accessibilityName: displayName,
                corePool: corePool
            ),
            source: try SourceID(validating: "\(provider.rawValue).test"),
            sourceDisplayName: "\(displayName) Test",
            cost: .free,
            pollInterval: pollInterval,
            minimumInterval: 30
        )
    }

    private func makeCoordinator(
        now: Date = Date(),
        readers: [any UsageReader] = [],
        pinned: [ProviderID] = [.claude],
        sampleLog: any UsageSampleLog = InMemoryUsageSampleLog()
    ) throws -> (UsageCoordinator, ProviderRegistry, TestWallClock) {
        let clock = TestWallClock(now)
        let sleeper = TestSleeper()

        let registry = try ProviderRegistry(readers: readers, pinned: pinned)
        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            sampleLog: sampleLog,
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: RecordingDiagnostics()
        )
        return (coordinator, registry, clock)
    }

    // 10. testClosingThePopoverReturnsToQuotaAndDeactivates
    func testClosingThePopoverReturnsToQuotaAndDeactivates() throws {
        let pool = try QuotaPool(validating: "claude.subscription")
        let desc = try makeDescriptor(provider: .claude, displayName: "Claude", corePool: pool)
        let fake = FakeReader(descriptor: desc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let (coordinator, registry, clock) = try makeCoordinator(readers: [fake])
        let appCenter = NotificationCenter()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            appNotificationCenter: appCenter,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false,
            startObservation: false
        )

        statusItem.selectPopoverView(.history)
        XCTAssertEqual(statusItem.popoverView, .history)
        XCTAssertTrue(statusItem.popoverHistory.isActive)

        guard let popover = statusItem.popover else {
            XCTFail("Missing popover")
            return
        }

        appCenter.post(name: NSPopover.didCloseNotification, object: popover)

        XCTAssertEqual(statusItem.popoverView, .quota)
        XCTAssertFalse(statusItem.popoverHistory.isActive)
    }

    // 11. testCompletedReadRefreshesOpenHistory
    func testCompletedReadRefreshesOpenHistory() throws {
        let pool = try QuotaPool(validating: "claude.subscription")
        let desc = try makeDescriptor(provider: .claude, displayName: "Claude", corePool: pool)
        let fake = FakeReader(descriptor: desc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let (coordinator, registry, clock) = try makeCoordinator(readers: [fake])

        let exp1 = expectation(description: "first read")
        let exp2 = expectation(description: "second read")

        let count = OSAllocatedUnfairLock(initialState: 0)
        let reader = CountingHistoryReader {
            let readCount = count.withLock { value in
                value += 1
                return value
            }
            if readCount == 1 { exp1.fulfill() }
            if readCount == 2 { exp2.fulfill() }
        }

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            historyReader: reader,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        statusItem.selectPopoverView(.history)
        wait(for: [exp1], timeout: 5.0)
        XCTAssertEqual(reader.readCount, 1)

        statusItem.updateUI(states: statusItem.currentStates)
        wait(for: [exp2], timeout: 5.0)
        XCTAssertEqual(reader.readCount, 2)
    }

    // 12. testCompletedReadDoesNotLoadWhileOnQuota
    func testCompletedReadDoesNotLoadWhileOnQuota() async throws {
        let pool = try QuotaPool(validating: "claude.subscription")
        let desc = try makeDescriptor(provider: .claude, displayName: "Claude", corePool: pool)
        let fake = FakeReader(descriptor: desc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let (coordinator, registry, clock) = try makeCoordinator(readers: [fake])
        let reader = CountingHistoryReader()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            historyReader: reader,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        statusItem.updateUI(states: statusItem.currentStates)

        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reader.readCount, 0)
    }

    // 13. testHistoryNeverReadsAProvider
    func testHistoryNeverReadsAProvider() async throws {
        let claude = try FakeReader(
            descriptor: makeDescriptor(provider: .claude, displayName: "Claude", corePool: try QuotaPool(validating: "claude.subscription")),
            behaviour: .succeed(ProviderReading(windows: [], pools: []))
        )
        let codex = try FakeReader(
            descriptor: makeDescriptor(provider: .codex, displayName: "Codex", corePool: try QuotaPool(validating: "codex.subscription")),
            behaviour: .succeed(ProviderReading(windows: [], pools: []))
        )
        let antigravity = try FakeReader(
            descriptor: makeDescriptor(provider: .antigravity, displayName: "Antigravity", corePool: try QuotaPool(validating: "gemini")),
            behaviour: .succeed(ProviderReading(windows: [], pools: []))
        )
        let (coordinator, registry, clock) = try makeCoordinator(
            readers: [claude, codex, antigravity],
            pinned: [.claude, .codex, .antigravity]
        )
        let loadsFinished = expectation(description: "both history loads returned")
        loadsFinished.expectedFulfillmentCount = 2
        let emptyRead = UsageHistoryRead(
            folder: .present,
            hasRecording: true,
            samples: [],
            recordingStartedAt: nil,
            skippedLines: 0,
            unreadableFiles: 0
        )
        let reader = BlockingHistoryReader()
        reader.queueResult(emptyRead, onFinish: { loadsFinished.fulfill() })
        reader.queueResult(emptyRead, onFinish: { loadsFinished.fulfill() })

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            historyReader: reader,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        statusItem.selectPopoverView(.history)
        statusItem.popoverHistory.selectSpan(.week)
        statusItem.popoverHistory.selectSpan(.month)
        statusItem.updateUI(states: statusItem.currentStates)
        statusItem.updateUI(states: statusItem.currentStates)

        reader.releaseAll()
        await fulfillment(of: [loadsFinished], timeout: 5)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(claude.readCount, 0)
        XCTAssertEqual(codex.readCount, 0)
        XCTAssertEqual(antigravity.readCount, 0)
    }

    // 14. testOrderedProviderIDsMatchesPopoverOrder
    func testOrderedProviderIDsMatchesPopoverOrder() throws {
        let pClaude = ProviderID.claude
        let pCodex = try ProviderID(validating: "codex")
        let pAG = ProviderID.antigravity

        var readers: [any UsageReader] = []
        for p in [pClaude, pCodex, pAG] {
            let desc = try makeDescriptor(provider: p, displayName: p.rawValue)
            let fake = FakeReader(descriptor: desc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
            readers.append(fake)
        }

        let (coordinator, registry, _) = try makeCoordinator(readers: readers, pinned: [pAG])

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let ordered = statusItem.orderedProviderIDs()
        let popover = statusItem.popoverProviders().map(\.provider)

        XCTAssertEqual(ordered, [pAG, pClaude, pCodex])
        XCTAssertEqual(ordered, popover)

        // Since v1.3 Settings the popover draws the active order and the full order keeps off providers.
        statusItem.setProvider(pClaude, on: false)
        XCTAssertEqual(statusItem.orderedProviderIDs(), [pAG, pClaude, pCodex])
        XCTAssertEqual(statusItem.popoverProviders().map(\.provider), [pAG, pCodex])
    }

    // 15. testHistoryInputsCarryDescriptorCorePoolAndInterval
    func testHistoryInputsCarryDescriptorCorePoolAndInterval() throws {
        let pool = try QuotaPool(validating: "claude.sub")
        let desc = try makeDescriptor(provider: .claude, displayName: "Claude", corePool: pool, pollInterval: 300)
        let fake = FakeReader(descriptor: desc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let (coordinator, registry, _) = try makeCoordinator(readers: [fake], pinned: [])

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let inputs = statusItem.historyInputs()
        XCTAssertEqual(inputs.registered.count, 1)
        let registered = try XCTUnwrap(inputs.registered.first)
        XCTAssertEqual(registered.provider, .claude)
        XCTAssertEqual(registered.corePool, pool)
        XCTAssertEqual(registered.pollInterval, 300)

        XCTAssertEqual(inputs.known.count, KnownProviders.descriptors.count)
        for descriptor in KnownProviders.descriptors {
            let input = try XCTUnwrap(inputs.known.first { $0.provider == descriptor.provider })
            XCTAssertEqual(input.corePool, descriptor.presentation.corePool, descriptor.provider.rawValue)
            XCTAssertEqual(input.pollInterval, descriptor.pollInterval, descriptor.provider.rawValue)
        }
    }

    // 16. testProviderDisplayNameFallsBackToKnownThenRawID
    func testProviderDisplayNameFallsBackToKnownThenRawID() throws {
        let desc = try makeDescriptor(provider: .claude, displayName: "My Claude")
        let fake = FakeReader(descriptor: desc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let (coordinator, registry, _) = try makeCoordinator(readers: [fake], pinned: [])

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        // 1. Registered name
        XCTAssertEqual(statusItem.providerDisplayName(.claude), "My Claude")
        // 2. Unregistered known name
        XCTAssertEqual(statusItem.providerDisplayName(.antigravity), "Antigravity")
        // 3. Unknown provider name
        let zeta = try ProviderID(validating: "zeta")
        XCTAssertEqual(statusItem.providerDisplayName(zeta), "Zeta")
    }

    // 17. testRenamedProviderKeepsItsHistory
    func testRenamedProviderKeepsItsHistory() throws {
        let pool = try QuotaPool(validating: "claude.sub")
        let win = UsageWindow(id: try WindowID(validating: "claude.5h"), pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 20), resetsAt: Date().addingTimeInterval(3600))
        let sample = UsageSample(
            v: 1,
            t: Date(),
            provider: .claude,
            outcome: UsageSample.liveOutcome,
            snapshot: ProviderSnapshot(
                provider: .claude,
                reading: ProviderReading(windows: [win], pools: [QuotaPoolInfo(pool: pool, displayName: "Pool")]),
                source: try SourceID(validating: "claude.test"),
                sourceDisplayName: "Test",
                readAt: Date()
            )
        )

        let read = UsageHistoryRead(folder: .present, hasRecording: true, samples: [sample], recordingStartedAt: nil, skippedLines: 0, unreadableFiles: 0)

        let descA = try makeDescriptor(provider: .claude, displayName: "Claude Alpha", corePool: pool)
        let descB = try makeDescriptor(provider: .claude, displayName: "Claude Beta", corePool: pool)

        let fakeA = FakeReader(descriptor: descA, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let fakeB = FakeReader(descriptor: descB, behaviour: .succeed(ProviderReading(windows: [], pools: [])))

        let regA = try ProviderRegistry(readers: [fakeA], pinned: [])
        let regB = try ProviderRegistry(readers: [fakeB], pinned: [])

        let inputsA = CoordinatorStatusItem.historyInputs(for: regA)
        let inputsB = CoordinatorStatusItem.historyInputs(for: regB)

        let now = Date()
        let stateA = UsageHistoryBuilder.state(read: read, span: .day, now: now, registered: inputsA.registered, known: inputsA.known)
        let stateB = UsageHistoryBuilder.state(read: read, span: .day, now: now, registered: inputsB.registered, known: inputsB.known)

        guard case .loaded(let hA) = stateA, case .loaded(let hB) = stateB else {
            XCTFail("Expected .loaded")
            return
        }

        XCTAssertEqual(hA.providers, hB.providers)
    }

    // 18. testRealSamplesFlowThroughRealReaderToState
    func testRealSamplesFlowThroughRealReaderToState() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        let writer = FileUsageSampleLog(directory: historyDir)
        let reader = FileUsageHistoryReader(directory: historyDir)

        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let clock = TestWallClock(now)

        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.five-hour")

        func makeSample(t: Date, used: Double) throws -> UsageSample {
            let win = UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: used), resetsAt: t.addingTimeInterval(3600))
            let snap = ProviderSnapshot(
                provider: .claude,
                reading: ProviderReading(windows: [win], pools: [QuotaPoolInfo(pool: pool, displayName: "Pool")]),
                source: try SourceID(validating: "claude.cli"),
                sourceDisplayName: "CLI",
                readAt: t
            )
            return UsageSample(v: 1, t: t, provider: .claude, outcome: UsageSample.liveOutcome, snapshot: snap)
        }

        let s1 = try makeSample(t: now.addingTimeInterval(-900), used: 10)
        let s2 = try makeSample(t: now.addingTimeInterval(-600), used: 20)
        let s3 = try makeSample(t: now.addingTimeInterval(-300), used: 30)
        let sFail = UsageSample(v: 1, t: now.addingTimeInterval(-100), provider: .claude, outcome: "transport")

        try writer.append(s1)
        try writer.append(s2)
        try writer.append(s3)
        try writer.append(sFail)

        let desc = try makeDescriptor(provider: .claude, displayName: "Claude", corePool: pool)
        let fake = FakeReader(descriptor: desc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let (coordinator, registry, _) = try makeCoordinator(now: now, readers: [fake], pinned: [], sampleLog: writer)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            historyReader: reader,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let exp = expectation(description: "history loaded")
        statusItem.popoverHistory.$state
            .sink { state in
                if case .loaded = state { exp.fulfill() }
            }
            .store(in: &cancellables)

        statusItem.selectPopoverView(.history)

        wait(for: [exp], timeout: 5.0)

        guard case .loaded(let history) = statusItem.popoverHistory.state else {
            XCTFail("Expected .loaded")
            return
        }

        let claudeHistory = try XCTUnwrap(history.providers.first { $0.provider == .claude })
        let line = try XCTUnwrap(claudeHistory.lines.first { $0.window == winID })
        XCTAssertEqual(line.segments.count, 1)
        let segment = try XCTUnwrap(line.segments.first)
        XCTAssertEqual(segment.count, 3)
        XCTAssertEqual(segment.map(\.used.used), [10, 20, 30])

        XCTAssertEqual(claudeHistory.failures.count, 1)
        XCTAssertEqual(try XCTUnwrap(claudeHistory.failures.first).outcome, "transport")
    }
}
