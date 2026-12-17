import AppKit
import Combine
import XCTest
import os
@testable import UsageBarDomain
@testable import UsageBarRuntime

/// Plan `docs/superpowers/plans/2026-12-12-icon-attention.md`, Task 3: tests 3.1-3.3 and 3.6-3.11. Tests 3.4 and 3.5
/// drive the real Settings switch, so they live in `ProviderSwitchingTests`. This file has its own small rig rather
/// than the multi-provider fixture in `CoordinatorStatusItemTests`: these tests choose the registered providers, keep
/// start-up observation off so no stream delivery stands in for the trigger under test, and own the sleeper.
@MainActor
final class MenuBarAttentionStatusItemTests: XCTestCase {
    private var clock: TestWallClock!
    private var sleeper: TestSleeper!
    private var workspaceCenter: NotificationCenter!
    private var appCenter: NotificationCenter!
    private var readers: [ProviderID: FakeReader] = [:]
    private var registry: ProviderRegistry!
    private var coordinator: UsageCoordinator!

    override func setUp() async throws {
        try await super.setUp()
        clock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        sleeper = TestSleeper()
        workspaceCenter = NotificationCenter()
        appCenter = NotificationCenter()
    }

    // MARK: - Rig

    private func makeItem(
        _ providers: [ProviderID] = [.claude, .codex, .antigravity],
        startTimer: Bool = false,
        readsAllowed: Bool = true,
        itemSleeper: (any Sleeper)? = nil
    ) throws -> CoordinatorStatusItem {
        let descriptors: [ProviderID: ReaderDescriptor] = [
            .claude: try FakeReader.claudeDescriptor(),
            .codex: try FakeReader.codexDescriptor(),
            .antigravity: try FakeReader.antigravityDescriptor(),
        ]
        readers = [:]
        for provider in providers { readers[provider] = FakeReader(descriptor: descriptors[provider]!) }
        registry = try ProviderRegistry(readers: providers.map { readers[$0]! }, pinned: providers)
        coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics(),
            automaticReadsAllowed: { readsAllowed }
        )
        return CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            sleeper: itemSleeper ?? sleeper,
            notificationCenter: workspaceCenter,
            appNotificationCenter: appCenter,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: startTimer,
            startObservation: false
        )
    }

    private func corePool(_ provider: ProviderID) -> QuotaPool {
        registry.descriptors[provider]!.presentation.corePool!
    }

    private func window(
        _ provider: ProviderID,
        _ id: String,
        _ used: Double,
        period: QuotaPeriod = .session,
        pool: QuotaPool? = nil,
        resetsIn: TimeInterval = 3_600
    ) throws -> UsageWindow {
        UsageWindow(
            id: try WindowID(validating: id),
            pool: pool ?? corePool(provider),
            period: period,
            displayLabel: id,
            used: try Percentage(used: used),
            resetsAt: clock.now.addingTimeInterval(resetsIn)
        )
    }

    private func state(
        _ provider: ProviderID,
        _ windows: [UsageWindow],
        pools: [QuotaPoolInfo] = [],
        readAt: Date? = nil,
        status: ProviderStatus = .live
    ) throws -> ProviderState {
        let descriptor = registry.descriptors[provider]!
        let snapshot = ProviderSnapshot(
            provider: provider,
            reading: ProviderReading(windows: windows, pools: pools),
            source: descriptor.source,
            sourceDisplayName: descriptor.sourceDisplayName,
            readAt: readAt ?? clock.now
        )
        return ProviderState(lastGood: snapshot, status: status)
    }

    /// A provider that read before and whose reading was then withdrawn.
    private func withdrawn(_ provider: ProviderID) throws -> ProviderState {
        var state = try state(provider, [window(provider, "s", 40)])
        state.lastGood = nil
        return state
    }

    /// Claude with a used-up 5-hour window resetting in `resetsIn` and a weekly window at 35 that keeps counting.
    private func claudeOutForAWhile(resetsIn: TimeInterval) throws -> ProviderState {
        try state(.claude, [
            window(.claude, "s", 100, resetsIn: resetsIn),
            window(.claude, "w", 35, period: .weekly, resetsIn: 86_400),
        ])
    }

    private func limit(_ provider: ProviderID, _ period: QuotaPeriod, pool: String? = nil) -> MenuBarAttentionLimit {
        MenuBarAttentionLimit(provider: provider, poolName: pool, period: period)
    }

    /// Checks the real button: today's template finch, the bar's dimming, the label on the button and the model, and
    /// the badge view's state and image.
    private func assertIcon(
        _ item: CoordinatorStatusItem,
        badge: IconRenderer.Badge?,
        dimmed: Bool,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let button = try XCTUnwrap(item.statusItem?.button, file: file, line: line)
        XCTAssertTrue(button.image === item.currentBarImage, "the button keeps the plain finch", file: file, line: line)
        XCTAssertEqual(button.image?.isTemplate, true, file: file, line: line)
        XCTAssertEqual(button.appearsDisabled, dimmed, file: file, line: line)
        XCTAssertEqual(button.accessibilityLabel(), label, file: file, line: line)
        XCTAssertEqual(item.currentAccessibility, label, file: file, line: line)
        let view = try XCTUnwrap(item.attentionBadgeView, file: file, line: line)
        XCTAssertEqual(view.isHidden, badge == nil, file: file, line: line)
        if let badge {
            XCTAssertEqual(
                view.image?.tiffRepresentation, IconRenderer.badgeImage(badge).tiffRepresentation,
                "the badge view shows the \(badge) image", file: file, line: line
            )
        }
    }

    /// Polls until `condition` holds, and fails with a message rather than hanging.
    private func waitUntil(
        _ what: String,
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end {
                XCTFail("timed out waiting for \(what)", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// Gives main-actor tasks that are ready a chance to run.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    // MARK: - 3.1 Wiring

    func testUpdateUIShowsTheLowBadgeOnTheRealButton() throws {
        let item = try makeItem()
        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "s", 90)])])
        XCTAssertEqual(item.attention, .low([limit(.claude, .session)]))
        try assertIcon(item, badge: .low, dimmed: false, label: "Quota Finch — Claude 5-hour limit low — open usage")

        // A click on the badge reaches the button, and VoiceOver reads the button's label, not the badge.
        let view = try XCTUnwrap(item.attentionBadgeView)
        XCTAssertNil(view.hitTest(NSPoint(x: view.bounds.midX, y: view.bounds.midY)))
        XCTAssertFalse(view.isAccessibilityElement())
    }

    // MARK: - 3.2 Labels

    func testLabels() throws {
        let item = try makeItem()

        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "s", 40)])])
        try assertIcon(item, badge: nil, dimmed: false, label: "Quota Finch — open usage")

        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "s", 85)])])
        try assertIcon(item, badge: .low, dimmed: false, label: "Quota Finch — Claude 5-hour limit low — open usage")

        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "w", 100, period: .weekly)])])
        try assertIcon(item, badge: .exhausted, dimmed: false, label: "Quota Finch — Claude weekly limit used up — open usage")

        let fable = try QuotaPool(validating: "fable")
        let pools = [
            QuotaPoolInfo(pool: corePool(.claude), displayName: "Claude subscription"),
            QuotaPoolInfo(pool: fable, displayName: "Fable"),
        ]
        item.updateUI(states: [.claude: try state(.claude, [
            window(.claude, "s", 35), window(.claude, "fw", 100, period: .weekly, pool: fable),
        ], pools: pools)])
        try assertIcon(item, badge: .exhausted, dimmed: false, label: "Quota Finch — Claude Fable weekly limit used up — open usage")

        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "s", 40)], readAt: clock.now.addingTimeInterval(-1_800))])
        try assertIcon(item, badge: nil, dimmed: true, label: "Quota Finch — no current reading for Claude — open usage")

        item.updateUI(states: [
            .claude: try state(.claude, [window(.claude, "s", 100)]),
            .codex: try state(.codex, [window(.codex, "w", 100, period: .weekly)]),
        ])
        try assertIcon(
            item, badge: .exhausted, dimmed: false,
            label: "Quota Finch — Claude 5-hour limit and Codex weekly limit used up — open usage"
        )

        item.updateUI(states: [
            .claude: try state(.claude, [window(.claude, "s", 100)]),
            .codex: try state(.codex, [window(.codex, "s", 100)]),
            .antigravity: try state(.antigravity, [window(.antigravity, "s", 100)]),
        ])
        try assertIcon(
            item, badge: .exhausted, dimmed: false,
            label: "Quota Finch — Claude 5-hour limit, Codex 5-hour limit and Antigravity 5-hour limit used up — open usage"
        )
    }

    // MARK: - 3.3 Return to plain

    func testReturnToPlainClearsTheBadgeAndTheDimming() throws {
        let item = try makeItem([.claude])
        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "s", 100)])])
        try assertIcon(item, badge: .exhausted, dimmed: false, label: "Quota Finch — Claude 5-hour limit used up — open usage")
        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "s", 40)])])
        try assertIcon(item, badge: nil, dimmed: false, label: "Quota Finch — open usage")

        item.updateUI(states: [.claude: try withdrawn(.claude)])
        try assertIcon(item, badge: nil, dimmed: true, label: "Quota Finch — no current reading for Claude — open usage")
        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "s", 40)])])
        try assertIcon(item, badge: nil, dimmed: false, label: "Quota Finch — open usage")
    }

    // MARK: - 3.6 The deadline fires at the right moment without a read

    func testDeadlineFiresAtTheResetWithoutARead() async throws {
        let item = try makeItem([.claude], startTimer: true)
        let hooks = OSAllocatedUnfairLock(initialState: 0)
        item.onDidUpdateUI = { _ in hooks.withLock { $0 += 1 } }

        item.updateUI(states: [.claude: try claudeOutForAWhile(resetsIn: 600)])
        XCTAssertEqual(item.attention, .exhausted([limit(.claude, .session)]))
        // The poll timer waits on `Task.sleep`, not the injected sleeper, so this one sleep is the deadline's.
        await waitUntil("the deadline's sleep") { self.sleeper.pendingCount == 1 }

        let refreshes = item.attentionRefreshCount
        let hooksBefore = hooks.withLock { $0 }
        let delaysBefore = item.scheduledDelays

        clock.advance(by: 599)
        sleeper.advance(by: .seconds(599))
        await settle()
        XCTAssertEqual(sleeper.pendingCount, 1, "1 s before the reset the deadline is still waiting")
        XCTAssertEqual(item.attentionRefreshCount, refreshes)
        XCTAssertEqual(item.attention, .exhausted([limit(.claude, .session)]))

        clock.advance(by: 1)
        sleeper.advance(by: .seconds(1))
        await waitUntil("the deadline's refresh") { item.attentionRefreshCount > refreshes }
        XCTAssertEqual(item.attention, .plain)
        try assertIcon(item, badge: nil, dimmed: false, label: "Quota Finch — open usage")

        // Three separate effects. A direct `updateUI` fires the hook without growing `scheduledDelays`.
        XCTAssertEqual(hooks.withLock { $0 }, hooksBefore, "the deadline did not go through updateUI")
        XCTAssertEqual(item.scheduledDelays, delaysBefore, "the deadline did not re-arm the poll timer")
        XCTAssertEqual(readers[.claude]!.readCount, 0, "the deadline started no read")

        // Control: a scheduled read is admitted here, so the unchanged read count above means something.
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(readers[.claude]!.readCount, 1)
    }

    // MARK: - 3.7 Replacement

    func testReplacedDeadlineDoesNotFire() async throws {
        let item = try makeItem([.claude])
        item.updateUI(states: [.claude: try claudeOutForAWhile(resetsIn: 60)])
        await waitUntil("the first deadline's sleep") { self.sleeper.pendingCount == 1 }
        let first = try XCTUnwrap(item.attentionDeadlineTask)
        // The baseline is taken before the replacement, so a displaced task that refreshed once on its way out would
        // show (Codex stage review C4).
        let beforeReplacement = item.attentionRefreshCount

        item.updateUI(states: [.claude: try claudeOutForAWhile(resetsIn: 120)])
        XCTAssertEqual(item.attentionRefreshCount, beforeReplacement + 1, "the replacement is one refresh")
        // Join the displaced task with a bound. If the refresh did not cancel it, it waits on the sleeper for good, and
        // an unbounded `await first.value` hung the test until the mutation run's 1,200 s limit (M15, 12 Dec 2026).
        let joined = OSAllocatedUnfairLock(initialState: false)
        Task { await first.value; joined.withLock { $0 = true } }
        await waitUntil("the displaced deadline task to end") { joined.withLock { $0 } }
        await waitUntil("the second deadline's sleep") { self.sleeper.pendingCount == 1 }
        XCTAssertEqual(item.attentionRefreshCount, beforeReplacement + 1, "the displaced task ran no refresh")
        let refreshes = item.attentionRefreshCount

        clock.advance(by: 60)
        sleeper.advance(by: .seconds(60))
        await settle()
        XCTAssertEqual(item.attentionRefreshCount, refreshes, "nothing runs at the first deadline")
        XCTAssertEqual(item.attention, .exhausted([limit(.claude, .session)]))

        clock.advance(by: 60)
        sleeper.advance(by: .seconds(60))
        await waitUntil("the second deadline") { item.attentionRefreshCount == refreshes + 1 }
        XCTAssertEqual(item.attention, .plain)
    }

    /// The second layer. A sleep can finish just before a newer refresh cancels its task. The sleep then returns
    /// normally, and only the `Task.isCancelled` check stops a second refresh (Codex stage review C4).
    func testCancelledTaskWhoseSleepFinishedDoesNotRefresh() async throws {
        let uncancellable = UncancellableSleeper()
        let item = try makeItem([.claude], itemSleeper: uncancellable)
        item.updateUI(states: [.claude: try claudeOutForAWhile(resetsIn: 60)])
        await waitUntil("the first deadline's sleep") { uncancellable.pendingCount == 1 }
        let first = try XCTUnwrap(item.attentionDeadlineTask)

        item.updateUI(states: [.claude: try claudeOutForAWhile(resetsIn: 120)])
        await waitUntil("the second deadline's sleep") { uncancellable.pendingCount == 2 }
        let refreshes = item.attentionRefreshCount

        uncancellable.releaseOldest()
        let joined = OSAllocatedUnfairLock(initialState: false)
        Task { await first.value; joined.withLock { $0 = true } }
        await waitUntil("the displaced task to end") { joined.withLock { $0 } }
        await settle()
        XCTAssertEqual(item.attentionRefreshCount, refreshes, "a cancelled task whose sleep finished ran no refresh")
    }

    // MARK: - The deadline is timed from when its task starts (Codex stage review C2)

    func testDeadlineIsTimedFromWhenItsTaskStarts() async throws {
        let item = try makeItem([.claude])
        item.updateUI(states: [.claude: try claudeOutForAWhile(resetsIn: 600)])
        // The test holds the main actor, so the deadline task has not started. The wall clock moves 100 s meanwhile,
        // as it does when the main actor is busy.
        clock.advance(by: 100)
        await waitUntil("the deadline's sleep") { self.sleeper.pendingCount == 1 }
        let refreshes = item.attentionRefreshCount

        clock.advance(by: 500)
        sleeper.advance(by: .seconds(500))
        await waitUntil("the refresh at the reset") { item.attentionRefreshCount > refreshes }
        XCTAssertEqual(item.attention, .plain)
    }

    // MARK: - 3.8 Clock change

    func testClockChangeRefreshesTheIcon() async throws {
        let item = try makeItem([.claude])
        item.updateUI(states: [.claude: try claudeOutForAWhile(resetsIn: 600)])
        XCTAssertEqual(item.attention, .exhausted([limit(.claude, .session)]))
        // The deadline task has started and sleeps for the full 600 s before the clock moves. A task that started
        // after the move would read the reset as passed and clear the icon itself, so the test could not see whether
        // the event did it (gate, 12 Dec 2026: M16 and M17a stayed green that way after the C2 fix).
        await waitUntil("the deadline's sleep") { self.sleeper.pendingCount == 1 }

        clock.advance(by: 700)
        appCenter.post(name: .NSSystemClockDidChange, object: nil)
        await waitUntil("the clock-change refresh") { item.attention == .plain }
    }

    // MARK: - 3.8a Wake

    /// The automatic-read gate stays closed, so the wake's recovery read is not admitted and publishes nothing. Only
    /// the wake refresh can change the icon (Codex plan re-check N1).
    func testWakeRefreshesTheIconWithoutARead() async throws {
        let item = try makeItem([.claude], readsAllowed: false)
        let hooks = OSAllocatedUnfairLock(initialState: 0)
        item.onDidUpdateUI = { _ in hooks.withLock { $0 += 1 } }
        item.updateUI(states: [.claude: try claudeOutForAWhile(resetsIn: 600)])
        XCTAssertEqual(item.attention, .exhausted([limit(.claude, .session)]))
        let hooksBefore = hooks.withLock { $0 }
        // The deadline task has started and sleeps for the full 600 s before the clock moves. A task that started
        // after the move would read the reset as passed and clear the icon itself, so the test could not see whether
        // the event did it (gate, 12 Dec 2026: M16 and M17a stayed green that way after the C2 fix).
        await waitUntil("the deadline's sleep") { self.sleeper.pendingCount == 1 }

        clock.advance(by: 700)
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await waitUntil("the wake refresh") { item.attention == .plain }
        XCTAssertEqual(readers[.claude]!.readCount, 0)
        XCTAssertEqual(hooks.withLock { $0 }, hooksBefore, "the wake did not go through updateUI")
    }

    // MARK: - 3.9 Reorder

    func testReorderChangesTheLabelsOrder() throws {
        let item = try makeItem()
        item.updateUI(states: [.claude: try withdrawn(.claude), .codex: try withdrawn(.codex)])
        XCTAssertEqual(item.currentAccessibility, "Quota Finch — no current reading for Claude and Codex — open usage")

        item.moveProviders(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        XCTAssertEqual(item.currentAccessibility, "Quota Finch — no current reading for Codex and Claude — open usage")
        XCTAssertEqual(item.statusItem?.button?.accessibilityLabel(), item.currentAccessibility)
    }

    // MARK: - 3.10 The card and the icon agree

    func testIconAndCardAgreeOnFailures() throws {
        let item = try makeItem([.claude])
        let statuses: [ProviderStatus] = [
            .authenticationRequired(remedy: "Sign in"),
            .unavailable(.providerNotRunning),
            .rateLimited(until: clock.now.addingTimeInterval(600)),
            .failed("boom"),
        ]
        for status in statuses {
            item.updateUI(states: [.claude: try state(.claude, [window(.claude, "s", 100)], status: status)])
            XCTAssertEqual(item.attention, .dimmed(missing: [.claude]), "\(status)")
            let card = try XCTUnwrap(item.popoverProviders().first { $0.provider == .claude })
            XCTAssertNotNil(card.statusBlock, "the card shows its failure block for \(status)")
            XCTAssertEqual(card.eligibleWindows, [], "the card returns no windows for \(status)")
        }

        // Control: while a read is in flight the card keeps showing the kept reading, and the icon keeps its badge.
        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "s", 100)], status: .refreshing)])
        XCTAssertEqual(item.attention, .exhausted([limit(.claude, .session)]))
        let card = try XCTUnwrap(item.popoverProviders().first { $0.provider == .claude })
        XCTAssertEqual(card.eligibleWindows.count, 1)
    }

    // MARK: - 3.11 A future snapshot starts to count on time

    func testFutureSnapshotStartsCountingOnTime() async throws {
        let item = try makeItem([.claude])
        let future = try state(
            .claude, [window(.claude, "w", 100, period: .weekly, resetsIn: 7_200)],
            readAt: clock.now.addingTimeInterval(300)
        )
        item.updateUI(states: [.claude: future])
        XCTAssertEqual(item.attention, .dimmed(missing: [.claude]))
        await waitUntil("the deadline's sleep") { self.sleeper.pendingCount == 1 }

        let refreshes = item.attentionRefreshCount
        clock.advance(by: 300)
        sleeper.advance(by: .seconds(300))
        await waitUntil("the future reading to count") { item.attentionRefreshCount > refreshes }
        XCTAssertEqual(item.attention, .exhausted([limit(.claude, .weekly)]))
        XCTAssertEqual(readers[.claude]!.readCount, 0)
    }
}

/// A sleeper whose sleep ignores cancellation and returns when released, oldest first. It stands for a sleep that
/// finished just before a newer refresh cancelled its task.
private final class UncancellableSleeper: Sleeper {
    private let waiting = OSAllocatedUnfairLock<[CheckedContinuation<Void, Never>]>(initialState: [])

    var pendingCount: Int { waiting.withLock { $0.count } }

    func sleep(for duration: Duration) async throws {
        await withCheckedContinuation { continuation in
            waiting.withLock { $0.append(continuation) }
        }
    }

    func releaseOldest() {
        let oldest = waiting.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        oldest?.resume()
    }
}

// MARK: - The popover's redraw at a reset, a clock change and a wake (pace tick plan, T5, D6 amended)

/// The popover's body reads the clock itself, so a published change is all it needs to bring its reset lines,
/// "Resetting…" slot, age and pace ticks up to date. `refreshAttention()` publishes at all three events through its
/// `currentAccessibility` set. The window is an ordinary one at 30% used, so the icon's label does not change at the
/// reset: the set must publish an unchanged value (Neon, stage review S5). Each event must publish with no read: the
/// gate stays closed or no read is due, and the reader's count stays 0.
/// Plan: docs/superpowers/plans/2026-12-14-pace-tick-and-codex-untouched.md.
extension MenuBarAttentionStatusItemTests {
    private func claudeAtThirtyPercent(resetsIn: TimeInterval) throws -> ProviderState {
        try state(.claude, [
            window(.claude, "s", 30, resetsIn: resetsIn),
            window(.claude, "w", 35, period: .weekly, resetsIn: 86_400),
        ])
    }

    private func countRedraws(of item: CoordinatorStatusItem) -> (subscription: AnyCancellable, count: OSAllocatedUnfairLock<Int>) {
        let count = OSAllocatedUnfairLock(initialState: 0)
        return (item.objectWillChange.sink { _ in count.withLock { $0 += 1 } }, count)
    }

    private func claudeRows(_ item: CoordinatorStatusItem) -> [CoordinatorStatusItem.DisplayRow] {
        item.popoverProviders().first { $0.provider == .claude }?.coreWindows ?? []
    }

    private func isResetting(_ row: CoordinatorStatusItem.DisplayRow) -> Bool {
        if case .resetting = row { return true }
        return false
    }

    func testAResetPublishesARedrawAndTheRowShowsResetting() async throws {
        let item = try makeItem([.claude])
        item.updateUI(states: [.claude: try claudeAtThirtyPercent(resetsIn: 600)])
        await waitUntil("the deadline's sleep") { self.sleeper.pendingCount == 1 }
        XCTAssertFalse(claudeRows(item).contains(where: isResetting))
        let labelBefore = item.currentAccessibility
        let redraws = countRedraws(of: item)

        clock.advance(by: 600)
        sleeper.advance(by: .seconds(600))
        await waitUntil("the redraw at the reset") { redraws.count.withLock { $0 } > 0 }
        XCTAssertEqual(item.currentAccessibility, labelBefore, "the icon's label did not change, so only the set redraws")
        XCTAssertTrue(claudeRows(item).contains(where: isResetting), "the rebuilt rows show the window as resetting")
        XCTAssertEqual(readers[.claude]!.readCount, 0, "the reset started no read")
        redraws.subscription.cancel()
    }

    func testAClockChangePublishesARedraw() async throws {
        let item = try makeItem([.claude])
        item.updateUI(states: [.claude: try claudeAtThirtyPercent(resetsIn: 600)])
        await waitUntil("the deadline's sleep") { self.sleeper.pendingCount == 1 }
        let redraws = countRedraws(of: item)

        clock.advance(by: 120)
        appCenter.post(name: .NSSystemClockDidChange, object: nil)
        await waitUntil("the redraw at the clock change") { redraws.count.withLock { $0 } > 0 }
        XCTAssertEqual(readers[.claude]!.readCount, 0)
        redraws.subscription.cancel()
    }

    /// The gate is closed, so the wake's recovery read is refused and publishes nothing: only the wake's own refresh
    /// can redraw. That refused case is the one this redraw is for (Neon, plan review F6).
    func testAWakeWhoseReadIsRefusedPublishesARedraw() async throws {
        let item = try makeItem([.claude], readsAllowed: false)
        item.updateUI(states: [.claude: try claudeAtThirtyPercent(resetsIn: 600)])
        await waitUntil("the deadline's sleep") { self.sleeper.pendingCount == 1 }
        let redraws = countRedraws(of: item)

        clock.advance(by: 120)
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await waitUntil("the redraw at the wake") { redraws.count.withLock { $0 } > 0 }
        XCTAssertEqual(readers[.claude]!.readCount, 0)
        redraws.subscription.cancel()
    }
}
