import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

/// Records runtime diagnostics so a test can count one reason. Same shape as the private one in
/// `ClaudeSourceSettingTests.swift`.
private final class RecordingRuntimeDiagnostics: RuntimeDiagnostics, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [CoordinatorDiagnosticEvent] = []
    private var _info: [String] = []
    var events: [CoordinatorDiagnosticEvent] { lock.withLock { _events } }
    var info: [String] { lock.withLock { _info } }
    func record(_ event: CoordinatorDiagnosticEvent) { lock.withLock { _events.append(event) } }
    func logInfo(_ message: String) { lock.withLock { _info.append(message) } }
}

private final class RecordingSwitchLog: ProviderSwitchRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var _records: [ProviderSwitchRecord] = []
    private var appendCalls = 0
    let throwsOnAppend: Bool
    /// 1-based append calls that throw, for a hole in the switch numbers (slice 2).
    let failingAppends: Set<Int>
    init(throwsOnAppend: Bool = false, failingAppends: Set<Int> = []) {
        self.throwsOnAppend = throwsOnAppend
        self.failingAppends = failingAppends
    }
    var records: [ProviderSwitchRecord] { lock.withLock { _records } }
    func append(_ record: ProviderSwitchRecord) throws {
        let call = lock.withLock { () -> Int in appendCalls += 1; return appendCalls }
        if throwsOnAppend || failingAppends.contains(call) { throw POSIXError(.EIO) }
        lock.withLock { _records.append(record) }
    }
}

/// The real switch log file, with chosen 1-based append calls failing before they write (slice 2).
private final class FlakyFileSwitchLog: ProviderSwitchRecording, ProviderSwitchReading, @unchecked Sendable {
    private let file: FileProviderSwitchLog
    private let lock = NSLock()
    private var calls = 0
    private let failing: Set<Int>
    init(directory: URL, failing: Set<Int> = []) {
        file = FileProviderSwitchLog(directory: directory)
        self.failing = failing
    }
    func append(_ record: ProviderSwitchRecord) throws {
        let call = lock.withLock { () -> Int in calls += 1; return calls }
        if failing.contains(call) { throw POSIXError(.EIO) }
        try file.append(record)
    }
    func readSwitches() -> ProviderSwitchRead { file.readSwitches() }
}

/// A History folder with a recording and no samples in the span: History loads, with or without off stretches.
private struct RecordedNoSamples: UsageHistoryReading {
    func read(span: HistorySpan, now: Date) -> UsageHistoryRead {
        UsageHistoryRead(folder: .present, hasRecording: true, samples: [], recordingStartedAt: nil,
                         skippedLines: 0, unreadableFiles: 0)
    }
}

/// A present History folder with no recording: History loads only from switch evidence (Codex F3 on plan v1).
private struct NoRecordingHistory: UsageHistoryReading {
    func read(span: HistorySpan, now: Date) -> UsageHistoryRead {
        UsageHistoryRead(folder: .present, hasRecording: false, samples: [], recordingStartedAt: nil,
                         skippedLines: 0, unreadableFiles: 0)
    }
}

/// Records every key written through `set(_:forKey:)`, in order, so a test can see which write came first.
/// Reading both values afterwards cannot show their order (Codex re-check S14 on the slice 2 plan, 6 Nov 2026).
private final class KeyOrderDefaults: UserDefaults, @unchecked Sendable {
    private(set) var keys: [String] = []
    override func set(_ value: Any?, forKey defaultName: String) {
        keys.append(defaultName)
        super.set(value, forKey: defaultName)
    }
}

/// The `providerSwitched` closure. It records each call and, once `hold()` is called, waits for `release()`,
/// so a test can keep the serial chain parked behind it.
private final class SwitchedRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(ProviderID, Bool)] = []
    private var holding = false
    private let gate = AsyncLatch()
    let entered = AsyncLatch()
    var calls: [(ProviderID, Bool)] { lock.withLock { _calls } }
    func hold() { lock.withLock { holding = true } }
    func release() { gate.signal() }
    func call(_ provider: ProviderID, _ on: Bool) async {
        let wait = lock.withLock { () -> Bool in _calls.append((provider, on)); return holding }
        entered.signal()
        if wait { await gate.wait() }
    }
}

/// v1.3 Settings, slice 1, Task 4 (plan `docs/superpowers/plans/2026-11-04-v1.3-settings-slice-1.md`).
@MainActor
final class ProviderSwitchingTests: XCTestCase {
    private var scratch: ScratchDefaults!
    private var defaults: UserDefaults!
    private var stateStore: InMemoryProviderStateStore!
    private var snapshotStore: RecordingProviderSnapshotStore!
    private var sampleLog: InMemoryUsageSampleLog!
    private var wallClock: TestWallClock!
    private var diagnostics: RecordingRuntimeDiagnostics!
    private var switchLog: RecordingSwitchLog!
    private var switched: SwitchedRecorder!
    private var claude: ScriptedReader!
    private var codex: ScriptedReader!
    private var antigravity: ScriptedReader!
    private var readsAllowed = true
    private var registry: ProviderRegistry!

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = try ScratchDefaults()
        defaults = scratch.defaults
        stateStore = InMemoryProviderStateStore()
        snapshotStore = RecordingProviderSnapshotStore()
        sampleLog = InMemoryUsageSampleLog()
        wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        diagnostics = RecordingRuntimeDiagnostics()
        switchLog = RecordingSwitchLog()
        switched = SwitchedRecorder()
        try script()
    }

    override func tearDown() {
        switched?.release()
        scratch?.remove()
        super.tearDown()
    }

    /// Fresh readers. A call past a reader's script fails as a transport error and still counts.
    private func script(claude claudeCalls: [ScriptedReader.Call] = [],
                        codex codexCalls: [ScriptedReader.Call] = [],
                        antigravity agCalls: [ScriptedReader.Call] = []) throws {
        claude = ScriptedReader(descriptor: try FakeReader.claudeDescriptor(), calls: claudeCalls)
        codex = ScriptedReader(descriptor: try FakeReader.codexDescriptor(), calls: codexCalls)
        antigravity = ScriptedReader(descriptor: try FakeReader.antigravityDescriptor(), calls: agCalls)
    }

    private var codexDescriptor: ReaderDescriptor { codex.descriptor }

    /// Builds the coordinator from the stored setting the way `ProductionGraph` does.
    private func makeCoordinator() throws -> UsageCoordinator {
        let registry = try ProviderRegistry(readers: [claude, codex, antigravity], pinned: [.claude, .codex, .antigravity])
        self.registry = registry
        let registered = CoordinatorStatusItem.orderedProviderIDs(for: registry)
        let cutoffs = ProviderSelectionSetting.resolveLaunchCutoffs(defaults, registered: registered, now: wallClock.now)
        let allowed = readsAllowed
        return try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            sampleLog: sampleLog,
            wallClock: wallClock,
            sleeper: TestSleeper(),
            diagnostics: diagnostics,
            automaticReadsAllowed: { allowed },
            initiallyOff: ProviderSelectionSetting.read(defaults, registered: registered).off,
            snapshotsValidFrom: cutoffs
        )
    }

    private func makeStatusItem(_ coordinator: UsageCoordinator, switchLog: (any ProviderSwitchRecording)? = nil,
                                history: (any UsageHistoryReading)? = nil,
                                switchReader: (any ProviderSwitchReading)? = nil) async -> CoordinatorStatusItem {
        let recorder = switched!
        let item = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: wallClock,
            notificationCenter: NotificationCenter(),
            userDefaults: defaults,
            historyReader: history,
            diagnostics: diagnostics,
            createStatusItem: false,
            startTimer: false,
            startObservation: false,
            providerSwitched: { provider, on in await recorder.call(provider, on) },
            switchLog: switchLog ?? self.switchLog,
            switchReader: switchReader
        )
        item.updateUI(states: await coordinator.states())
        return item
    }

    private func makeRig() async throws -> (UsageCoordinator, CoordinatorStatusItem) {
        let coordinator = try makeCoordinator()
        return (coordinator, await makeStatusItem(coordinator))
    }

    private func reading(resetsIn: TimeInterval = 3600, used: Double = 40) throws -> ProviderReading {
        ProviderReading(
            windows: [UsageWindow(id: try WindowID(validating: "w1"), pool: CodexUsageDecoder.subscriptionPoolID,
                                  period: .session, displayLabel: "5h", used: try Percentage(used: used),
                                  resetsAt: wallClock.now.addingTimeInterval(resetsIn))],
            pools: [QuotaPoolInfo(pool: CodexUsageDecoder.subscriptionPoolID, displayName: "Codex")]
        )
    }

    private func codexSnapshot(readAt: Date, used: Double = 40) throws -> ProviderSnapshot {
        ProviderSnapshot(provider: .codex, reading: try reading(used: used), source: codexDescriptor.source,
                         sourceDisplayName: codexDescriptor.sourceDisplayName, readAt: readAt)
    }

    private func codexRow(_ item: CoordinatorStatusItem) -> PopoverProviderViewModel? {
        item.popoverProviders().first { $0.provider == .codex }
    }

    private func assertNoNumbers(_ row: PopoverProviderViewModel?, _ message: String = "", line: UInt = #line) {
        guard let row else { return }
        XCTAssertEqual(row.eligibleWindows, [], message, line: line)
        XCTAssertTrue(row.coreWindows.isEmpty, message, line: line)
        XCTAssertNil(row.creditsText, message, line: line)
        XCTAssertNil(row.freeResetsText, message, line: line)
        XCTAssertNil(row.cloudCreditText, message, line: line)
        XCTAssertNil(row.purchasedCreditText, message, line: line)
    }

    private func isProviderOff(_ coordinator: UsageCoordinator, _ provider: ProviderID) async -> Bool {
        // A user refresh is refused before any reader is called, so this probe reads nothing.
        if case .denied(.providerOff, _) = await coordinator.refreshOne(provider, intent: .userInitiated) { return true }
        return false
    }

    private func drain(_ item: CoordinatorStatusItem, within seconds: TimeInterval = 2) async {
        let done = expectation(description: "switch chain drained")
        Task { await item.drainProviderSwitches(); done.fulfill() }
        await fulfillment(of: [done], timeout: seconds)
    }

    private func codexState(_ coordinator: UsageCoordinator) async throws -> ProviderState {
        let states = await coordinator.states()
        return try XCTUnwrap(states[.codex])
    }

    // MARK: - Loading

    func testSelectionLoadsFromDefaults() async throws {
        defaults.set(["antigravity", "codex", "claude"], forKey: ProviderSelectionSetting.orderKey)
        defaults.set(["codex"], forKey: ProviderSelectionSetting.offKey)
        let (_, item) = try await makeRig()
        XCTAssertEqual(item.providerSelection.order, [.antigravity, .codex, .claude])
        XCTAssertEqual(item.providerSelection.off, [.codex])
        XCTAssertEqual(item.activeProviderIDs(), [.antigravity, .claude])
    }

    func testSelectionDefaultsWhenAbsent() async throws {
        let (_, item) = try await makeRig()
        XCTAssertEqual(item.providerSelection.order, [.claude, .codex, .antigravity])
        XCTAssertEqual(item.providerSelection.off, [])
    }

    // MARK: - Off

    func testTurningOffHidesRowAndStopsReads() async throws {
        let (_, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        XCTAssertFalse(item.popoverProviders().map(\.provider).contains(.codex))
        await drain(item)

        await item.performTimerTick()
        await item.performUserRefresh()

        XCTAssertEqual(codex.callCount, 0)
    }

    func testCheckboxShowsClickAtOnce() async throws {
        let (_, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        XCTAssertEqual(item.providerSelection.off, [.codex])
        XCTAssertEqual(ProviderSelectionSetting.read(defaults, registered: [.claude, .codex, .antigravity]).off, [.codex])
        await drain(item)
    }

    func testRapidTogglesApplyInOrder() async throws {
        let (coordinator, item) = try await makeRig()
        for on in [false, true, false, true, false] {
            item.setProvider(.codex, on: on)
            XCTAssertEqual(item.providerSelection.off.contains(.codex), !on)
        }
        await drain(item)
        if let enable = item.latestEnableRead { await enable.value }

        let off = await isProviderOff(coordinator, .codex)
        XCTAssertTrue(off)
        XCTAssertEqual(ProviderSelectionSetting.read(defaults, registered: [.claude, .codex, .antigravity]).off, [.codex])
        XCTAssertEqual(switchLog.records.map(\.on), [false, true, false, true, false])
        XCTAssertEqual(Set(switchLog.records.map(\.provider)), [.codex])
        XCTAssertEqual(ProviderSelectionSetting.readOnPending(defaults, registered: [.claude, .codex, .antigravity]), [])
    }

    func testOffClearsRecoveryAndSkipsConnectivityGap() async throws {
        let (_, item) = try await makeRig()
        item.refreshAfterConnectivityGap(for: .codex)
        XCTAssertNotNil(item.pendingRecoveryGeneration(for: .codex), "precondition: a recovery started")

        item.setProvider(.codex, on: false)
        XCTAssertNil(item.pendingRecoveryGeneration(for: .codex), "off must clear the recovery before the chain runs")
        item.refreshAfterConnectivityGap()
        XCTAssertNil(item.pendingRecoveryGeneration(for: .codex))
        item.refreshAfterConnectivityGap(for: .codex)
        XCTAssertNil(item.pendingRecoveryGeneration(for: .codex))
        await drain(item)
    }

    func testNextTimerDelayIgnoresOffProvider() async throws {
        let (_, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        await drain(item)
        var states = item.currentStates
        states[.codex] = ProviderState(nextAttemptAt: wallClock.now.addingTimeInterval(-10))
        item.updateUI(states: states)

        XCTAssertEqual(item.nextTimerDelay(), 300)
    }

    /// The coordinator also refuses each off provider, so zero reads holds either way. The guard in
    /// `performTimerTick` saves the round trip.
    func testAllOffTickCallsNothing() async throws {
        let (_, item) = try await makeRig()
        for p in [ProviderID.claude, .codex, .antigravity] { item.setProvider(p, on: false) }
        await drain(item)

        await item.performTimerTick()

        XCTAssertEqual(claude.callCount + codex.callCount + antigravity.callCount, 0)
        XCTAssertTrue(item.popoverProviders().isEmpty)
    }

    // MARK: - On

    func testTurningOnReadsOnceAsScheduled() async throws {
        let first = ScriptedReader.Call(); first.open(.success(try reading()))
        let enable = ScriptedReader.Call(); enable.open(.success(try reading()))
        try script(codex: [first, enable])
        let (coordinator, item) = try await makeRig()
        await coordinator.refreshOne(.codex, intent: .userInitiated)
        wallClock.advance(by: codexDescriptor.minimumInterval + 1)

        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        if let read = item.latestEnableRead { await read.value }

        XCTAssertEqual(codex.callCount, 2)
        XCTAssertEqual(enable.intent, .scheduled)
    }

    func testEnableHoldsGenericBackoff() async throws {
        let deadline = wallClock.now.addingTimeInterval(1_800)
        try stateStore.save(ProviderPollingState(provider: .codex, nextAttemptAt: deadline,
                                                 lastAttempt: wallClock.now.addingTimeInterval(-60), consecutiveFailures: 3))
        let (coordinator, item) = try await makeRig()

        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        if let read = item.latestEnableRead { await read.value }

        XCTAssertEqual(codex.callCount, 0)
        let state = try await codexState(coordinator)
        XCTAssertEqual(state.nextAttemptAt, deadline)
        XCTAssertEqual(state.consecutiveFailures, 3)
    }

    func testEnableWithinMinimumIntervalReschedulesTimer() async throws {
        try stateStore.save(ProviderPollingState(provider: .codex, lastAttempt: wallClock.now.addingTimeInterval(-10)))
        let (_, item) = try await makeRig()

        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        if let read = item.latestEnableRead { await read.value }

        XCTAssertEqual(codex.callCount, 0)
        let delay = try XCTUnwrap(item.scheduledDelays.last)
        XCTAssertEqual(delay, codexDescriptor.minimumInterval - 10, accuracy: 0.01)
    }

    /// Codex F5 on slice 1: a denied enable read waits for every gate at once, and a tick that comes earlier (for
    /// another provider, say) does not drop it. Retry-After ends at +10, the minimum interval at +15.
    func testEnableRetryWaitsForCombinedFloorAcrossEarlierTicks() async throws {
        let read = ScriptedReader.Call()
        try script(codex: [read])
        defaults.set(["claude", "antigravity"], forKey: ProviderSelectionSetting.offKey)
        try stateStore.save(ProviderPollingState(provider: .codex,
            notBefore: wallClock.now.addingTimeInterval(10), lastAttempt: wallClock.now))
        let (coordinator, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        if let read = item.latestEnableRead { await read.value }
        XCTAssertEqual(codex.callCount, 0)
        XCTAssertEqual(try XCTUnwrap(item.scheduledDelays.last), codexDescriptor.minimumInterval, accuracy: 0.01)

        wallClock.advance(by: 10)
        await item.performTimerTick()
        XCTAssertEqual(codex.callCount, 0, "the minimum interval still holds")
        XCTAssertEqual(try XCTUnwrap(item.scheduledDelays.last), codexDescriptor.minimumInterval - 10, accuracy: 0.01)

        wallClock.advance(by: codexDescriptor.minimumInterval - 10)
        let tick = Task { await item.performTimerTick() }
        await read.entered.wait()
        read.open(.success(try reading()))
        await tick.value
        XCTAssertEqual(codex.callCount, 1, "the enable retry reads once every gate has passed")
        // Observation is off in this rig, so hand the item the coordinator's states as the observer would.
        item.updateUI(states: await coordinator.states())
        XCTAssertEqual(item.nextTimerDelay(), 300, accuracy: 0.01,
                       "a successful read spends the retry, so the five-minute cadence returns")
    }

    /// Codex R1 on slice 1, counterexample A: after the clock moves back, the attempt from before the denial has a
    /// later date than the denial. It must not spend the retry.
    func testEnableRetrySurvivesClockRewind() async throws {
        defaults.set(["claude", "antigravity"], forKey: ProviderSelectionSetting.offKey)
        let lastAttempt = wallClock.now
        let until = lastAttempt.addingTimeInterval(10)
        try stateStore.save(ProviderPollingState(provider: .codex, notBefore: until, lastAttempt: lastAttempt))
        let (_, item) = try await makeRig()
        wallClock.rewind(by: 50)
        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        if let read = item.latestEnableRead { await read.value }
        XCTAssertEqual(codex.callCount, 0)
        XCTAssertEqual(until.timeIntervalSince(wallClock.now), 60)
        XCTAssertEqual(try XCTUnwrap(item.scheduledDelays.last), 60, accuracy: 0.01,
                       "the pre-rewind lastAttempt is not an attempt after this denial")
    }

    /// Codex R1 on slice 1, counterexample B: a read after the denial spends the retry even when the clock moved
    /// back and its date is earlier than the denial.
    func testCompletedRetryIsSpentAfterClockRewind() async throws {
        defaults.set(["claude", "antigravity"], forKey: ProviderSelectionSetting.offKey)
        let read = ScriptedReader.Call()
        read.open(.success(try reading()))
        try script(codex: [read])
        try stateStore.save(ProviderPollingState(provider: .codex,
            nextAttemptAt: wallClock.now.addingTimeInterval(1800),
            lastAttempt: wallClock.now.addingTimeInterval(-100), consecutiveFailures: 3))
        let (coordinator, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        if let enable = item.latestEnableRead { await enable.value }
        XCTAssertEqual(codex.callCount, 0, "enable was denied by generic backoff")
        wallClock.rewind(by: 50)
        let result = await coordinator.refreshOne(.codex, intent: .userInitiated)
        guard case .completed = result else { return XCTFail("user refresh should be admitted: \(result)") }
        XCTAssertEqual(codex.callCount, 1)
        let states = await coordinator.states()
        XCTAssertNil(states[.codex]?.nextAttemptAt, "successful user refresh cleared the backoff")
        item.updateUI(states: states)
        XCTAssertEqual(item.nextTimerDelay(), 300, accuracy: 0.01,
                       "an admitted read after the denial spends the retry even if its wall timestamp is smaller")
    }

    /// Codex's deadline re-check, counterexample A: the minimum interval applies again by the saved deadline, so the
    /// tick there is refused. The retry must rearm for the rest of the interval, not fall back to 300 s.
    func testDeadlineAfterRewindRearmsMinimumInterval() async throws {
        defaults.set(["claude", "antigravity"], forKey: ProviderSelectionSetting.offKey)
        let read = ScriptedReader.Call(); read.open(.success(try reading()))
        try script(codex: [read])
        let lastAttempt = wallClock.now
        let until = lastAttempt.addingTimeInterval(10)
        try stateStore.save(ProviderPollingState(provider: .codex, notBefore: until, lastAttempt: lastAttempt))
        let (coordinator, item) = try await makeRig()
        wallClock.rewind(by: 50)
        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        if let enable = item.latestEnableRead { await enable.value }
        XCTAssertEqual(try XCTUnwrap(item.scheduledDelays.last), 60, accuracy: 0.01)
        wallClock.advance(by: 60)
        await item.performTimerTick()
        XCTAssertEqual(codex.callCount, 0, "at the saved deadline the minimum interval has become active again")
        XCTAssertEqual(try XCTUnwrap(item.scheduledDelays.last),
                       codexDescriptor.minimumInterval - 10, accuracy: 0.01,
                       "the unserved enable retry must rearm for its remaining minimum interval")
        wallClock.advance(by: codexDescriptor.minimumInterval - 10)
        await item.performTimerTick()
        XCTAssertEqual(codex.callCount, 1)
        item.updateUI(states: await coordinator.states())
        XCTAssertEqual(item.nextTimerDelay(), 300, accuracy: 0.01)
    }

    /// Codex's deadline re-check, counterexample B: the wall clock jumps past Codex's deadline before its timer fires,
    /// then Claude's enable read reschedules the timer. Codex's overdue retry must stay first in line.
    func testNewProviderRescheduleKeepsOverdueRetry() async throws {
        defaults.set(["claude", "antigravity"], forKey: ProviderSelectionSetting.offKey)
        let read = ScriptedReader.Call(); read.open(.success(try reading()))
        try script(codex: [read])
        try stateStore.save(ProviderPollingState(provider: .codex,
            notBefore: wallClock.now.addingTimeInterval(60), lastAttempt: wallClock.now.addingTimeInterval(-100)))
        try stateStore.save(ProviderPollingState(provider: .claude,
            notBefore: wallClock.now.addingTimeInterval(180), lastAttempt: wallClock.now.addingTimeInterval(-100)))
        let (coordinator, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        if let enable = item.latestEnableRead { await enable.value }
        XCTAssertEqual(try XCTUnwrap(item.scheduledDelays.last), 60, accuracy: 0.01)

        // Jump wall time before the old Task.sleep's real 60-second wait has elapsed.
        wallClock.advance(by: 120)
        item.setProvider(.claude, on: true)
        await drain(item)
        if let enable = item.latestEnableRead { await enable.value }
        XCTAssertEqual(codex.callCount, 0, "the saved Codex deadline has not been serviced")
        let states = await coordinator.states()
        let codexState = try XCTUnwrap(states[.codex])
        guard case .allow = AdmissionPolicy.evaluate(state: codexState, descriptor: codexDescriptor,
                                                    intent: .scheduled, now: wallClock.now) else {
            return XCTFail("Codex must already be admissible for this probe")
        }
        XCTAssertEqual(try XCTUnwrap(item.scheduledDelays.last), 0.5, accuracy: 0.01,
                       "rescheduling for Claude must not cancel the overdue, unserved Codex retry")
        await item.performTimerTick()
        XCTAssertEqual(codex.callCount, 1, "the overdue retry reads at the next tick")
    }

    func testEnableDeniedByPauseReadsNothing() async throws {
        readsAllowed = false
        let (_, item) = try await makeRig()
        let delaysBefore = item.scheduledDelays

        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        if let read = item.latestEnableRead { await read.value }

        XCTAssertEqual(codex.callCount, 0)
        XCTAssertEqual(item.scheduledDelays, delaysBefore)
    }

    /// Review focus 3: untick while the read started by ticking is still held.
    func testOffAppliesWhileEnableReadHeld() async throws {
        for outcome in [Result<ProviderReading, any Error>.success(try reading()),
                        .failure(ReadFailure.transport("connection reset"))] {
            try setUpWithError()
            let held = ScriptedReader.Call(ignoresCancellation: true)
            try script(codex: [held])
            let (coordinator, item) = try await makeRig()
            item.setProvider(.codex, on: false)
            item.setProvider(.codex, on: true)
            await drain(item)
            let entered = await held.entered.wait(timeoutSeconds: 5)
            XCTAssertTrue(entered, "the enable read never reached the reader")

            item.setProvider(.codex, on: false)
            await drain(item)
            let state = try await codexState(coordinator)
            XCTAssertNil(state.flight)
            let off = await isProviderOff(coordinator, .codex)
            XCTAssertTrue(off)

            held.open(outcome)
            if let read = item.latestEnableRead { await read.value }
            XCTAssertEqual(held.cancelledAfterGate, true)
            let after = try await codexState(coordinator)
            XCTAssertNil(after.lastGood)
            XCTAssertNil(after.lastFailure)
            XCTAssertEqual(sampleLog.samples.filter { $0.provider == .codex }, [])
        }
    }

    func testEnableReadOfOneProviderDoesNotDelayAnother() async throws {
        let held = ScriptedReader.Call(ignoresCancellation: true)
        try script(codex: [held])
        let (coordinator, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        await drain(item)
        let entered = await held.entered.wait(timeoutSeconds: 5)
        XCTAssertTrue(entered)

        item.setProvider(.claude, on: false)
        await drain(item)

        let off = await isProviderOff(coordinator, .claude)
        XCTAssertTrue(off)
        held.open(.success(try reading()))
    }

    // MARK: - Pre-off readings never show as current

    func testDelayedObservationAfterOnShowsNoNumbers() async throws {
        let (_, item) = try await makeRig()
        let t0 = wallClock.now
        var states = item.currentStates
        states[.codex] = ProviderState(lastGood: try codexSnapshot(readAt: t0), status: .live)
        item.updateUI(states: states)
        XCTAssertFalse(try XCTUnwrap(codexRow(item)).eligibleWindows.isEmpty, "precondition: T0 shows")

        item.setProvider(.codex, on: false)
        await drain(item)
        wallClock.advance(by: 60)
        item.setProvider(.codex, on: true)
        assertNoNumbers(codexRow(item), "at once after the click")
        await drain(item)
        if let read = item.latestEnableRead { await read.value }

        item.updateUI(states: states)
        assertNoNumbers(codexRow(item), "a late T0 observation")

        wallClock.advance(by: 60)
        states[.codex] = ProviderState(lastGood: try codexSnapshot(readAt: wallClock.now), status: .live)
        item.updateUI(states: states)
        XCTAssertFalse(try XCTUnwrap(codexRow(item)).eligibleWindows.isEmpty, "a reading after the On commit shows")
    }

    // MARK: - The menu bar icon follows the switch (icon attention plan 2026-12-12, tests 3.4 and 3.5)

    func testIconFollowsTheSwitchMask() async throws {
        let (_, item) = try await makeRig()
        let codexOut = [MenuBarAttentionLimit(provider: .codex, poolName: nil, period: .session)]
        var states = item.currentStates
        states[.codex] = ProviderState(lastGood: try codexSnapshot(readAt: wallClock.now, used: 100), status: .live)
        item.updateUI(states: states)
        XCTAssertEqual(item.attention, .exhausted(codexOut), "precondition: Codex is used up")

        item.setProvider(.codex, on: false)
        await drain(item)
        wallClock.advance(by: 60)
        item.setProvider(.codex, on: true)
        states[.codex] = ProviderState(lastGood: try codexSnapshot(readAt: wallClock.now, used: 100), status: .live)
        item.updateUI(states: states)
        XCTAssertEqual(item.attention, .dimmed(missing: [.codex]), "a fresh observation while the On is pending")

        await drain(item)
        if let read = item.latestEnableRead { await read.value }
        // The commit took the wall clock, which has not moved since the click.
        states[.codex] = ProviderState(lastGood: try codexSnapshot(readAt: wallClock.now, used: 100), status: .live)
        item.updateUI(states: states)
        XCTAssertEqual(item.attention, .dimmed(missing: [.codex]), "a reading at the commit time is masked")

        wallClock.advance(by: 1)
        states[.codex] = ProviderState(lastGood: try codexSnapshot(readAt: wallClock.now, used: 100), status: .live)
        item.updateUI(states: states)
        XCTAssertEqual(item.attention, .exhausted(codexOut), "a reading a second after the commit counts")
    }

    func testSwitchingOffAFailedProviderClearsTheDimming() async throws {
        let (_, item) = try await makeRig()
        var states = item.currentStates
        states[.codex] = ProviderState(lastGood: try codexSnapshot(readAt: wallClock.now), status: .failed("boom"))
        item.updateUI(states: states)
        XCTAssertEqual(item.attention, .dimmed(missing: [.codex]), "precondition: a failed provider dims the finch")

        item.setProvider(.codex, on: false)
        XCTAssertEqual(item.attention, .plain, "at once after the click")
        await drain(item)
        XCTAssertEqual(item.attention, .plain, "after the switch committed")
    }

    func testOldFlightCompletingAfterOnClickShowsNothing() async throws {
        let r = ScriptedReader.Call(ignoresCancellation: true)
        try script(codex: [r])
        let (coordinator, item) = try await makeRig()
        switched.hold()
        item.setProvider(.antigravity, on: false)
        let parked = await switched.entered.wait(timeoutSeconds: 5)
        XCTAssertTrue(parked, "precondition: the chain is parked in the Antigravity step")

        let read = Task { await coordinator.refreshOne(.codex, intent: .userInitiated) }
        let entered = await r.entered.wait(timeoutSeconds: 5)
        XCTAssertTrue(entered)
        wallClock.advance(by: 10)
        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        wallClock.advance(by: 10)
        r.open(.success(try reading()))
        _ = await read.value
        let published = try await codexState(coordinator)
        XCTAssertNotNil(published.lastGood, "precondition: R published while the coordinator still had Codex on")
        item.updateUI(states: await coordinator.states())
        assertNoNumbers(codexRow(item), "R completed after the On click")

        switched.release()
        await drain(item)
        if let enable = item.latestEnableRead { await enable.value }
        item.updateUI(states: await coordinator.states())
        assertNoNumbers(codexRow(item), "after the chain drained")

        try script()
        let (_, relaunched) = try await makeRig()
        assertNoNumbers(codexRow(relaunched), "after a relaunch")
    }

    func testRelaunchBeforeOnCommitShowsNoPreOffValues() async throws {
        let t0 = wallClock.now.addingTimeInterval(-120)
        try snapshotStore.save(try codexSnapshot(readAt: t0))
        let (_, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        await drain(item)
        switched.hold()
        item.setProvider(.antigravity, on: false)
        let parked = await switched.entered.wait(timeoutSeconds: 5)
        XCTAssertTrue(parked)
        item.setProvider(.codex, on: true)

        try script()
        let (_, relaunched) = try await makeRig()
        assertNoNumbers(codexRow(relaunched), "relaunch before the On commit")
        XCTAssertEqual(ProviderSelectionSetting.readOnPending(defaults, registered: [.claude, .codex, .antigravity]), [])

        wallClock.advance(by: 60)
        let fresh = ScriptedReader.Call(); fresh.open(.success(try reading()))
        try script(codex: [fresh])
        let (coordinator2, _) = try await makeRig()
        await coordinator2.refreshOne(.codex, intent: .scheduled)
        try script()
        let (_, third) = try await makeRig()
        XCTAssertFalse(try XCTUnwrap(codexRow(third)).eligibleWindows.isEmpty, "a reading after the cutoff restores")
    }

    func testRelaunchAfterOnShowsNoPreOffValues() async throws {
        let t0 = wallClock.now.addingTimeInterval(-300)
        let t1 = wallClock.now.addingTimeInterval(-120)
        try snapshotStore.save(try codexSnapshot(readAt: t0))
        ProviderSelectionSetting.writeOnSince([.codex: t1], to: defaults)

        let (coordinator, item) = try await makeRig()
        assertNoNumbers(codexRow(item))
        let state = try await codexState(coordinator)
        XCTAssertEqual(state.lastSuccess?.at, t0)

        let fresh = ScriptedReader.Call(); fresh.open(.success(try reading()))
        try script(codex: [fresh])
        let (coordinator2, _) = try await makeRig()
        await coordinator2.refreshOne(.codex, intent: .scheduled)
        try script()
        let (_, relaunched) = try await makeRig()
        XCTAssertFalse(try XCTUnwrap(codexRow(relaunched)).eligibleWindows.isEmpty)
    }

    // MARK: - Order, History, closure, log

    func testOrderDrivesPopoverRows() async throws {
        let (_, item) = try await makeRig()
        item.moveProviders(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(item.popoverProviders().map(\.provider), [.antigravity, .claude, .codex])
        XCTAssertEqual(ProviderSelectionSetting.read(defaults, registered: [.claude, .codex, .antigravity]).order,
                       [.antigravity, .claude, .codex])
    }

    func testHistoryKeepsOffProvider() async throws {
        let (_, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        XCTAssertTrue(item.historyInputs().registered.map(\.provider).contains(.codex))
        XCTAssertEqual(item.orderedProviderIDs(), [.claude, .codex, .antigravity])
        await drain(item)
    }

    func testSwitchedClosureCalledForAntigravity() async throws {
        let (_, item) = try await makeRig()
        item.setProvider(.antigravity, on: false)
        await drain(item)
        item.setProvider(.antigravity, on: true)
        await drain(item)
        XCTAssertEqual(switched.calls.map(\.0), [.antigravity, .antigravity])
        XCTAssertEqual(switched.calls.map(\.1), [false, true])
    }

    func testSwitchLogFailureDoesNotBlockSwitch() async throws {
        let coordinator = try makeCoordinator()
        let item = await makeStatusItem(coordinator, switchLog: RecordingSwitchLog(throwsOnAppend: true))
        item.setProvider(.codex, on: false)
        await drain(item)

        let off = await isProviderOff(coordinator, .codex)
        XCTAssertTrue(off)
        let failures = diagnostics.events.filter {
            if case .failure(.codex, reason: .switchRecordWriteFailed, _) = $0 { return true }
            return false
        }
        XCTAssertEqual(failures.count, 1)
        XCTAssertFalse(diagnostics.events.contains { if case .failure(_, reason: .sampleWriteFailed, _) = $0 { return true }; return false })
        XCTAssertTrue(diagnostics.info.contains("provider=codex switched=off"))
    }

    // MARK: Switch numbers (v1.3 slice 2, Task 2)

    func testSwitchRecordsCarryRisingSeq() async throws {
        let log = FileProviderSwitchLog(directory: scratch.directory.appendingPathComponent("switches"))
        let coordinator = try makeCoordinator()
        let item = await makeStatusItem(coordinator, switchLog: log)
        for on in [false, true, false] {
            item.setProvider(.codex, on: on)
            await drain(item)
        }
        XCTAssertEqual(log.readSwitches().records.map(\.seq), [1, 2, 3])
    }

    func testFailedAppendLeavesSeqHole() async throws {
        let log = RecordingSwitchLog(failingAppends: [2])
        let coordinator = try makeCoordinator()
        let item = await makeStatusItem(coordinator, switchLog: log)
        for on in [false, true, false] {
            item.setProvider(.codex, on: on)
            await drain(item)
        }
        XCTAssertEqual(log.records.map(\.seq), [1, 3])
    }

    func testSeqSavedBeforeSelection() async throws {
        let ordered = try XCTUnwrap(KeyOrderDefaults(suiteName: scratch.directory.appendingPathComponent("ordered").path))
        defaults = ordered
        let coordinator = try makeCoordinator()
        let item = await makeStatusItem(coordinator)
        let registered = CoordinatorStatusItem.orderedProviderIDs(for: registry)

        item.setProvider(.codex, on: false)
        XCTAssertEqual(ProviderSelectionSetting.readSwitchSeq(ordered, registered: registered)[.codex], 1,
                       "the number is saved before setProvider returns, not at the append")
        await drain(item)
        item.setProvider(.codex, on: true)
        await drain(item)

        let watched = [ProviderSelectionSetting.switchSeqKey, ProviderSelectionSetting.offKey]
        XCTAssertEqual(ordered.keys.filter(watched.contains), [watched[0], watched[1], watched[0], watched[1]])
        XCTAssertEqual(switchLog.records.map(\.seq), [1, 2])
    }

    func testOnPendingSavedBeforeSelection() async throws {
        // A quit between the two writes must leave a marker behind, or the launch sets no cutoff and an old snapshot
        // shows as current (Codex P2 on PR #19, 6 Nov 2026).
        let ordered = try XCTUnwrap(KeyOrderDefaults(suiteName: scratch.directory.appendingPathComponent("ordered").path))
        defaults = ordered
        let item = await makeStatusItem(try makeCoordinator())
        item.setProvider(.codex, on: false)
        await drain(item)

        let mark = ordered.keys.count
        item.setProvider(.codex, on: true)
        let watched = [ProviderSelectionSetting.switchSeqKey, ProviderSelectionSetting.onPendingKey,
                       ProviderSelectionSetting.offKey]
        XCTAssertEqual(ordered.keys[mark...].filter(watched.contains), watched)
        await drain(item)
    }

    func testMaxSavedCountDoesNotTrap() async throws {
        // A hand-edited count at Int.max: the click still lands, and its record repeats the number, which the fold
        // reads as a gap (Codex P2 on PR #19, 6 Nov 2026).
        ProviderSelectionSetting.writeSwitchSeq([.codex: .max], to: defaults)
        let item = await makeStatusItem(try makeCoordinator())
        item.setProvider(.codex, on: false)
        await drain(item)
        let registered = CoordinatorStatusItem.orderedProviderIDs(for: registry)
        XCTAssertTrue(item.providerSelection.off.contains(.codex))
        XCTAssertEqual(ProviderSelectionSetting.readSwitchSeq(defaults, registered: registered)[.codex], .max)
        XCTAssertEqual(switchLog.records.map(\.seq), [.max])
    }

    func testQueuedClicksCarryTheirOwnSeq() async throws {
        let (_, item) = try await makeRig()
        item.setProvider(.codex, on: false)
        item.setProvider(.codex, on: true)
        item.setProvider(.codex, on: false)
        await drain(item)
        XCTAssertEqual(switchLog.records.map(\.seq), [1, 2, 3])
        XCTAssertEqual(switchLog.records.map(\.on), [false, true, false])
    }

    func testSeqSurvivesRelaunch() async throws {
        let (_, first) = try await makeRig()
        first.setProvider(.codex, on: false)
        await drain(first)
        first.setProvider(.codex, on: true)
        await drain(first)

        let (_, second) = try await makeRig()
        second.setProvider(.codex, on: false)
        await drain(second)
        XCTAssertEqual(switchLog.records.map(\.seq), [1, 2, 3])
    }

    // MARK: History draws off (v1.3 slice 2, Task 4)

    private func switchFolder() -> URL { scratch.directory.appendingPathComponent("switches") }

    /// A load requested now, published for the current generation: `activate` sets `.loading`, and only a load whose
    /// generation is still current replaces it (`HistoryLoader.finish`). A stale finish never ends the wait.
    private func freshHistory(_ loader: HistoryLoader, file: StaticString = #filePath, line: UInt = #line) async throws
        -> UsageHistory
    {
        loader.deactivate()
        loader.activate()
        let deadline = Date().addingTimeInterval(3)
        while case .loading = loader.state, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        guard case let .loaded(history) = loader.state else {
            XCTFail("expected a loaded History, got \(loader.state)", file: file, line: line)
            throw XCTSkip("no History")
        }
        loader.deactivate()
        return history
    }

    private func codexOff(_ history: UsageHistory) -> [ProviderOffStretch] {
        history.providers.first { $0.provider == .codex }?.offStretches ?? []
    }

    /// Clicks with the wall clock moving ten minutes before each and one minute after, so every stretch, open ones
    /// included, has length when History reads it. An open stretch that starts exactly at the span's end is clipped
    /// away (`ProviderSwitchHistory`, rule 7). In the app the clock always moves on before History reloads.
    private func click(_ item: CoordinatorStatusItem, on: Bool, drained: Bool = true) async {
        wallClock.advance(by: 600)
        item.setProvider(.codex, on: on)
        if drained { await drain(item) }
        wallClock.advance(by: 60)
    }

    func testHistoryShowsOffAfterSwitch() async throws {
        let log = FileProviderSwitchLog(directory: switchFolder())
        let coordinator = try makeCoordinator()
        let item = await makeStatusItem(coordinator, switchLog: log, history: NoRecordingHistory(), switchReader: log)
        await click(item, on: false)
        let history = try await freshHistory(item.popoverHistory)
        XCTAssertEqual(codexOff(history).count, 1)
        XCTAssertNil(codexOff(history).first?.until)
        XCTAssertFalse(history.someHistoryUnreadable)
        XCTAssertFalse(history.switchNotRecorded)
    }

    func testHistoryOffClosesAfterOn() async throws {
        let log = FileProviderSwitchLog(directory: switchFolder())
        let coordinator = try makeCoordinator()
        let item = await makeStatusItem(coordinator, switchLog: log, history: NoRecordingHistory(), switchReader: log)
        await click(item, on: false)
        await click(item, on: true)
        let history = try await freshHistory(item.popoverHistory)
        XCTAssertEqual(codexOff(history).count, 1)
        XCTAssertNotNil(codexOff(history).first?.until)
        XCTAssertFalse(history.someHistoryUnreadable)
        XCTAssertFalse(history.switchNotRecorded)
    }

    func testStoredOffIsOffAtLaunch() async throws {
        let log = FileProviderSwitchLog(directory: switchFolder())
        let coordinator = try makeCoordinator()
        let writer = await makeStatusItem(coordinator, switchLog: log)
        await click(writer, on: false)

        let relaunched = await makeStatusItem(try makeCoordinator(), switchLog: log, history: RecordedNoSamples(),
                                              switchReader: log)
        for loader in [relaunched.popoverHistory, relaunched.windowHistory] {
            let history = try await freshHistory(loader)
            XCTAssertEqual(codexOff(history).count, 1)
            XCTAssertNil(codexOff(history).first?.until)
            XCTAssertFalse(history.someHistoryUnreadable)
            XCTAssertFalse(history.switchNotRecorded)
        }
    }

    func testHistoryCleanWhileSwitchIsInFlight() async throws {
        let log = FileProviderSwitchLog(directory: switchFolder())
        let coordinator = try makeCoordinator()
        let item = await makeStatusItem(coordinator, switchLog: log, history: RecordedNoSamples(), switchReader: log)
        switched.hold()
        await click(item, on: false, drained: false)
        await switched.entered.wait()
        // Held before the append: the click is in providerSelection, the number 1 is reserved, the log is empty.
        XCTAssertTrue(item.providerSelection.off.contains(.codex))
        XCTAssertTrue(log.readSwitches().records.isEmpty)
        // A reorder now rebuilds History's inputs from `historyInputs()`. Without it the loader keeps its launch
        // inputs and the committed-state lines are never read (gate mutations S32 and S32b, 6 Nov 2026).
        item.moveProviders(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        let held = try await freshHistory(item.popoverHistory)
        XCTAssertFalse(held.someHistoryUnreadable, "a click in progress is not a lost record")
        XCTAssertFalse(held.switchNotRecorded, "a click in progress is not a lost record")
        XCTAssertTrue(codexOff(held).isEmpty)

        switched.release()
        await drain(item)
        wallClock.advance(by: 60)   // the held step committed after `click` moved the clock
        let after = try await freshHistory(item.popoverHistory)
        XCTAssertEqual(codexOff(after).count, 1)
        XCTAssertFalse(after.someHistoryUnreadable)
        XCTAssertFalse(after.switchNotRecorded)
    }

    func testFailedAppendFlagsHistory() async throws {
        let log = FlakyFileSwitchLog(directory: switchFolder(), failing: [1])
        let coordinator = try makeCoordinator()
        let item = await makeStatusItem(coordinator, switchLog: log, history: RecordedNoSamples(), switchReader: log)
        await click(item, on: false)
        let history = try await freshHistory(item.popoverHistory)
        XCTAssertTrue(history.switchNotRecorded)
        XCTAssertFalse(history.someHistoryUnreadable)
        XCTAssertTrue(codexOff(history).isEmpty)
    }

    func testCommittedSeqAdvancesOnFailedAppend() async throws {
        let coordinator = try makeCoordinator()
        let item = await makeStatusItem(coordinator, switchLog: RecordingSwitchLog(throwsOnAppend: true))
        await click(item, on: false)
        XCTAssertEqual(item.historyInputs().expectedSeq[.codex], 1)
    }

    func testRelaunchKeepsGapFlag() async throws {
        let log = FlakyFileSwitchLog(directory: switchFolder(), failing: [2])
        let item = await makeStatusItem(try makeCoordinator(), switchLog: log)
        for on in [false, true, false, true] { await click(item, on: on) }
        XCTAssertEqual(log.readSwitches().records.map(\.seq), [1, 3, 4])

        let relaunched = await makeStatusItem(try makeCoordinator(), switchLog: log, history: RecordedNoSamples(),
                                              switchReader: log)
        let history = try await freshHistory(relaunched.popoverHistory)
        let records = log.readSwitches().records
        XCTAssertEqual(codexOff(history), [ProviderOffStretch(from: records[1].t, until: records[2].t)])
        XCTAssertTrue(history.switchNotRecorded)
        XCTAssertFalse(history.someHistoryUnreadable)
    }

    func testLostTailFlagsNowAndAfterRelaunch() async throws {
        let log = FlakyFileSwitchLog(directory: switchFolder(), failing: [2, 3])
        let item = await makeStatusItem(try makeCoordinator(), switchLog: log, history: RecordedNoSamples(),
                                        switchReader: log)
        for on in [false, true, false] { await click(item, on: on) }
        XCTAssertEqual(log.readSwitches().records.map(\.seq), [1])
        let now = try await freshHistory(item.popoverHistory)
        XCTAssertTrue(codexOff(now).isEmpty, "Off(1) must not stay open across the lost On and Off")
        XCTAssertTrue(now.switchNotRecorded)
        XCTAssertFalse(now.someHistoryUnreadable)

        let relaunched = await makeStatusItem(try makeCoordinator(), switchLog: log, history: RecordedNoSamples(),
                                              switchReader: log)
        let later = try await freshHistory(relaunched.popoverHistory)
        XCTAssertTrue(codexOff(later).isEmpty)
        XCTAssertTrue(later.switchNotRecorded)
        XCTAssertFalse(later.someHistoryUnreadable)

        // The launch inputs take the saved count directly. Every later input change uses `committedSeq`, which must
        // start from the saved count too, or a reorder hides the lost tail (gate mutation S14i, 6 Nov 2026).
        relaunched.moveProviders(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        let reordered = try await freshHistory(relaunched.popoverHistory)
        XCTAssertTrue(codexOff(reordered).isEmpty)
        XCTAssertTrue(reordered.switchNotRecorded)
        XCTAssertFalse(reordered.someHistoryUnreadable)
    }

    func testLostTailAtLaunchFlagsBothLoaders() async throws {
        let log = FileProviderSwitchLog(directory: switchFolder())
        let first = ProviderSwitchRecord(t: wallClock.now.addingTimeInterval(-3600), provider: .codex, on: false, seq: 1)
        try log.append(first)
        let registered = [ProviderID.claude, .codex, .antigravity]
        ProviderSelectionSetting.write(ProviderSelection.normalized(storedOrder: nil, storedOff: ["codex"],
                                                                    registered: registered), to: defaults)
        ProviderSelectionSetting.writeSwitchSeq([.codex: 3], to: defaults)

        let item = await makeStatusItem(try makeCoordinator(), switchLog: log, history: RecordedNoSamples(),
                                        switchReader: log)
        for loader in [item.popoverHistory, item.windowHistory] {
            let history = try await freshHistory(loader)
            XCTAssertTrue(codexOff(history).isEmpty)
            XCTAssertTrue(history.switchNotRecorded)
            XCTAssertFalse(history.someHistoryUnreadable)
        }
    }

    func testQuitBeforeAppendIsATailGap() async throws {
        let log = FileProviderSwitchLog(directory: switchFolder())
        let first = await makeStatusItem(try makeCoordinator(), switchLog: log)
        await click(first, on: false)
        XCTAssertEqual(log.readSwitches().records.map(\.seq), [1])

        // Click On and quit while the step is held before its append: the item is abandoned, never released.
        switched.hold()
        await click(first, on: true, drained: false)
        await switched.entered.wait()

        let second = await makeStatusItem(try makeCoordinator(), switchLog: log)
        XCTAssertFalse(second.providerSelection.off.contains(.codex), "the stored setting took the On click")
        await click(second, on: false, drained: false)
        let deadline = Date().addingTimeInterval(2)
        while switched.calls.count < 3, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(switched.calls.count, 3, "the second item's Off step is held before its append")

        let third = await makeStatusItem(try makeCoordinator(), switchLog: log, history: RecordedNoSamples(),
                                         switchReader: log)
        XCTAssertTrue(third.providerSelection.off.contains(.codex))
        XCTAssertEqual(log.readSwitches().records.map(\.seq), [1])
        let history = try await freshHistory(third.popoverHistory)
        XCTAssertTrue(codexOff(history).isEmpty, "Off(1) must not stay open across the On and Off that never landed")
        XCTAssertTrue(history.switchNotRecorded)
        XCTAssertFalse(history.someHistoryUnreadable)
    }

    func testRolledBackCountBelowFileIsFlagged() async throws {
        let log = FileProviderSwitchLog(directory: switchFolder())
        let item = await makeStatusItem(try makeCoordinator(), switchLog: log)
        await click(item, on: false)
        await click(item, on: true)
        ProviderSelectionSetting.writeSwitchSeq([.codex: 1], to: defaults)

        let relaunched = await makeStatusItem(try makeCoordinator(), switchLog: log, history: RecordedNoSamples(),
                                              switchReader: log)
        let history = try await freshHistory(relaunched.popoverHistory)
        XCTAssertEqual(codexOff(history).count, 1)
        XCTAssertNotNil(codexOff(history).first?.until)
        XCTAssertTrue(history.switchNotRecorded)
        XCTAssertFalse(history.someHistoryUnreadable)
    }
}
