import XCTest
import AppKit
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

/// v1.3 Settings, slice 1, Task 5 (plan `docs/superpowers/plans/2026-11-04-v1.3-settings-slice-1.md`):
/// the Providers tab and what Settings says about a provider that is off.
@MainActor
final class SettingsProvidersTests: XCTestCase {
    private var scratch: ScratchDefaults!
    private let now = Date(timeIntervalSince1970: 1_786_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = try ScratchDefaults()
    }

    override func tearDown() {
        scratch?.remove()
        super.tearDown()
    }

    private func makeItem(setup: (any ClaudeDesktopSetupRunning)? = nil,
                          history: (any UsageHistoryReading)? = nil) throws -> CoordinatorStatusItem {
        let readers = [
            ScriptedReader(descriptor: try FakeReader.claudeDescriptor(), calls: []),
            ScriptedReader(descriptor: try FakeReader.codexDescriptor(), calls: []),
            ScriptedReader(descriptor: try FakeReader.antigravityDescriptor(), calls: []),
        ]
        let registry = try ProviderRegistry(readers: readers, pinned: [.claude, .codex, .antigravity])
        let clock = TestWallClock(now)
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: RecordingProviderSnapshotStore(),
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )
        return CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: NotificationCenter(),
            userDefaults: scratch.defaults,
            claudeDesktopSetup: setup,
            historyReader: history,
            createStatusItem: false,
            startTimer: false,
            startObservation: false,
            providerSwitched: { _, _ in }
        )
    }

    private func snapshot(_ provider: ProviderID, readAt: Date, credits: CreditBalance? = nil) throws -> ProviderSnapshot {
        ProviderSnapshot(
            provider: provider,
            reading: ProviderReading(
                windows: [
                    UsageWindow(
                        id: try WindowID(validating: "\(provider.rawValue).five-hour"),
                        pool: try QuotaPool(validating: "all"),
                        period: .session,
                        displayLabel: "5h",
                        used: try Percentage(used: 40),
                        resetsAt: now.addingTimeInterval(3_600)
                    ),
                ],
                pools: [],
                credits: credits
            ),
            source: try SourceID(validating: "\(provider.rawValue).fake"),
            sourceDisplayName: "Fake",
            readAt: readAt
        )
    }

    private func turnOff(_ provider: ProviderID, _ item: CoordinatorStatusItem) async {
        item.setProvider(provider, on: false)
        await item.drainProviderSwitches()
    }

    func testOffProjectionHidesOldFailure() async throws {
        let item = try makeItem()
        let failedAt = now.addingTimeInterval(-60)
        let failing = ProviderState(
            lastGood: try snapshot(.codex, readAt: now.addingTimeInterval(-120), credits: .balance("12.5")),
            status: .authenticationRequired(remedy: "Sign in to Codex"),
            lastCompleted: failedAt,
            lastFailure: ProviderFailureRecord(at: failedAt, cause: .authenticationRequired(remedy: "Sign in to Codex"), detail: "HTTP 401")
        )
        // A later good read leaves the 401 as an earlier problem.
        let recovered = ProviderState(
            lastGood: try snapshot(.codex, readAt: now, credits: .balance("12.5")),
            status: .live,
            lastCompleted: now,
            lastFailure: ProviderFailureRecord(at: failedAt, cause: .authenticationRequired(remedy: "Sign in to Codex"), detail: "HTTP 401")
        )

        item.updateUI(states: [.codex: failing])
        XCTAssertNotEqual(item.settingsConnection(for: .codex, now: now).statusTitle, "Off")
        XCTAssertNotNil(item.settingsConnection(for: .codex, now: now).creditsText)
        item.updateUI(states: [.codex: recovered])
        XCTAssertNotNil(item.settingsConnection(for: .codex, now: now).earlierProblem)

        await turnOff(.codex, item)
        for state in [failing, recovered] {
            item.updateUI(states: [.codex: state])
            let connection = item.settingsConnection(for: .codex, now: now)
            XCTAssertEqual(connection.statusTitle, "Off")
            XCTAssertEqual(connection.statusDetail, "Quota Finch does not check Codex usage while it is off.")
            XCTAssertEqual(connection.statusHint, "Tick Codex in the list to start checking again.")
            XCTAssertFalse(connection.isWarning)
            XCTAssertEqual(connection.checkInterval, "None while off")
            XCTAssertNil(connection.nextCheck)
            XCTAssertNil(connection.earlierProblem)
            XCTAssertNil(connection.details)
            XCTAssertNil(connection.creditsText)
            XCTAssertNil(connection.freeResetsText)
            XCTAssertNil(connection.cloudCreditText)
            XCTAssertNil(connection.purchasedCreditText)
            XCTAssertNil(connection.monthlySpendText)
        }
    }

    func testOffProjectionHidesExpiry() async throws {
        let item = try makeItem()
        let old = ProviderState(lastGood: try snapshot(.codex, readAt: now.addingTimeInterval(-1_801)), status: .live, lastCompleted: now.addingTimeInterval(-1_801))
        item.updateUI(states: [.codex: old])
        XCTAssertEqual(item.settingsConnection(for: .codex, now: now).statusTitle, "Reading expired")

        await turnOff(.codex, item)
        item.updateUI(states: [.codex: old])
        XCTAssertEqual(item.settingsConnection(for: .codex, now: now).statusTitle, "Off")
    }

    func testOffProjectionKeepsLastSuccessDate() async throws {
        let item = try makeItem()
        let good = ProviderState(lastGood: try snapshot(.codex, readAt: now.addingTimeInterval(-300)), status: .live, lastCompleted: now.addingTimeInterval(-300))
        item.updateUI(states: [.codex: good])
        let on = item.settingsConnection(for: .codex, now: now)

        await turnOff(.codex, item)
        item.updateUI(states: [.codex: good])
        let off = item.settingsConnection(for: .codex, now: now)
        XCTAssertEqual(off.statusTitle, "Off")
        XCTAssertEqual(off.lastSuccessfulRead, on.lastSuccessfulRead)
        XCTAssertEqual(off.lastSuccessfulSource, on.lastSuccessfulSource)
        XCTAssertNotEqual(off.lastSuccessfulRead, "Not yet")
    }

    func testClaudeSetupBlockedWhileOff() async throws {
        let setup = FakeDesktopSetup(outcome: .accessible)
        let item = try makeItem(setup: setup)
        XCTAssertTrue(item.canRunClaudeDesktopSetup)

        await turnOff(.claude, item)
        XCTAssertFalse(item.canRunClaudeDesktopSetup)
        await item.runClaudeDesktopSetup()
        let calls = await setup.callCount
        XCTAssertEqual(calls, 0)
        XCTAssertNil(item.claudeDesktopSetupResultText)
    }

    func testSettingsWindowHasGeneralAndProviders() throws {
        let item = try makeItem()
        item.presentWindow = { _ in }
        defer { item.settingsWindowController?.close() }

        item.showSettings()
        let window = try XCTUnwrap(item.settingsWindowController?.window)
        let tabVC = try XCTUnwrap(window.contentViewController as? NSTabViewController)
        XCTAssertEqual(tabVC.tabViewItems.map(\.label), ["General", "Providers"])
    }

    func testShowSettingsSelectsNamedProviderElseFirstInOrder() throws {
        let item = try makeItem()
        item.presentWindow = { _ in }
        defer { item.settingsWindowController?.close() }

        item.moveProviders(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        item.showSettings(selecting: .codex)
        XCTAssertEqual(item.settingsSelectedProvider, .codex)
        item.showSettings()
        XCTAssertEqual(item.settingsSelectedProvider, .antigravity)
    }
    /// Task 6: "Refresh" shows for a failure and for an expired reading, never for Off or a healthy state.
    func testCanRetryNowByStatus() async throws {
        let item = try makeItem()
        let fresh = try snapshot(.codex, readAt: now.addingTimeInterval(-60))
        let expired = try snapshot(.codex, readAt: now.addingTimeInterval(-1_801))
        let rows: [(String, ProviderState, Bool)] = [
            ("No reading yet", ProviderState(), false),
            ("Waiting for the next check", ProviderState(lastGood: fresh, status: .idle), false),
            ("Working", ProviderState(lastGood: fresh, status: .live), false),
            ("Refreshing", ProviderState(lastGood: fresh, status: .refreshing), false),
            ("Reading expired, live", ProviderState(lastGood: expired, status: .live), true),
            ("Reading expired, idle", ProviderState(lastGood: expired, status: .idle), true),
            ("Reading expired, refreshing", ProviderState(lastGood: expired, status: .refreshing), false),
            ("unavailable", ProviderState(status: .unavailable(.providerNotRunning)), true),
            ("authenticationRequired", ProviderState(status: .authenticationRequired(remedy: "Sign in to Codex")), true),
            ("rateLimited", ProviderState(status: .rateLimited(until: now.addingTimeInterval(600))), true),
            ("failed", ProviderState(status: .failed("boom")), true),
        ]
        for (label, state, expected) in rows {
            item.updateUI(states: [.codex: state])
            let connection = item.settingsConnection(for: .codex, now: now)
            XCTAssertEqual(connection.canRetryNow, expected, label)
            XCTAssertFalse(connection.isOff, label)
        }

        await turnOff(.codex, item)
        for (label, state, _) in rows {
            item.updateUI(states: [.codex: state])
            let connection = item.settingsConnection(for: .codex, now: now)
            XCTAssertFalse(connection.canRetryNow, "Off, \(label)")
            XCTAssertTrue(connection.isOff, "Off, \(label)")
        }
    }
    /// Codex F3 on slice 1: an open aimed at a provider lands on the Providers tab, on a new or a reused window. A
    /// plain open keeps the last tab.
    func testProviderDirectedOpenSelectsProvidersTab() throws {
        let item = try makeItem()
        item.presentWindow = { _ in }
        defer { item.settingsWindowController?.close() }

        item.showSettings(selecting: .codex)
        let tabVC = try XCTUnwrap(item.settingsWindowController?.window?.contentViewController as? NSTabViewController)
        XCTAssertEqual(tabVC.tabViewItems[tabVC.selectedTabViewItemIndex].label, "Providers")
        XCTAssertEqual(item.settingsSelectedProvider, .codex)

        tabVC.selectedTabViewItemIndex = 0
        item.showSettings()
        XCTAssertEqual(tabVC.tabViewItems[tabVC.selectedTabViewItemIndex].label, "General")
        item.showSettings(selecting: .antigravity)
        XCTAssertEqual(tabVC.tabViewItems[tabVC.selectedTabViewItemIndex].label, "Providers")
        XCTAssertEqual(item.settingsSelectedProvider, .antigravity)
    }

    /// The all-off popover's button (`FieldNotesPopoverView.allOffBody`) opens Settings at the Providers tab, the
    /// way back to turning a provider on (design, "The popover").
    func testAllOffButtonOpensProvidersTab() async throws {
        let item = try makeItem()
        item.presentWindow = { _ in }
        defer { item.settingsWindowController?.close() }
        for provider in item.orderedProviderIDs() { item.setProvider(provider, on: false) }
        await item.drainProviderSwitches()

        item.showProvidersSettings()
        let tabVC = try XCTUnwrap(item.settingsWindowController?.window?.contentViewController as? NSTabViewController)
        XCTAssertEqual(tabVC.tabViewItems[tabVC.selectedTabViewItemIndex].label, "Providers")
        XCTAssertEqual(item.settingsSelectedProvider, .claude)
    }

    /// Runs `change`, waits for the loader's next finished load, and returns its card order.
    private func historyOrder(_ loader: HistoryLoader, after change: () -> Void) async throws -> [ProviderID] {
        let finished = expectation(description: "History loaded")
        loader.finishHook = { finished.fulfill() }
        change()
        await fulfillment(of: [finished], timeout: 3)
        loader.finishHook = nil
        guard case .loaded(let history) = loader.state else {
            XCTFail("expected loaded history, got \(loader.state)")
            return []
        }
        return history.providers.map(\.provider)
    }

    /// Codex F4 on slice 1: History's cards follow the stored order at launch, and an open History follows a drag.
    func testHistoryFollowsStoredOrderAtLaunch() async throws {
        scratch.defaults.set(["antigravity", "claude", "codex"], forKey: ProviderSelectionSetting.orderKey)
        let item = try makeItem(history: RecordedEmptyHistory())
        let popover = try await historyOrder(item.popoverHistory) { item.selectPopoverView(.history) }
        XCTAssertEqual(popover, [.antigravity, .claude, .codex])
        let window = try await historyOrder(item.windowHistory) { item.windowHistory.activate() }
        XCTAssertEqual(window, [.antigravity, .claude, .codex], "the History window uses the stored order too")
        item.selectPopoverView(.quota)
        item.windowHistory.deactivate()
    }

    func testOpenHistoryFollowsOrderAfterDrag() async throws {
        let item = try makeItem(history: RecordedEmptyHistory())
        let before = try await historyOrder(item.popoverHistory) { item.selectPopoverView(.history) }
        XCTAssertEqual(before, [.claude, .codex, .antigravity])
        let after = try await historyOrder(item.popoverHistory) {
            item.moveProviders(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        }
        XCTAssertEqual(after, [.antigravity, .claude, .codex])
        item.selectPopoverView(.quota)
    }

    func testHistoryWindowFollowsOrderAfterDrag() async throws {
        let item = try makeItem(history: RecordedEmptyHistory())
        let before = try await historyOrder(item.windowHistory) { item.windowHistory.activate() }
        XCTAssertEqual(before, [.claude, .codex, .antigravity])
        let after = try await historyOrder(item.windowHistory) {
            item.moveProviders(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        }
        XCTAssertEqual(after, [.codex, .antigravity, .claude])
        item.windowHistory.deactivate()
    }

    /// Codex F7 on slice 1: the tooltip and the accessibility label share one state-specific text (design, refinement 1).
    func testProviderCheckboxTextByState() {
        XCTAssertEqual(ProvidersSettingsPane.checkboxText(name: "Claude", isOn: true), "Checking Claude usage. Untick to stop.")
        XCTAssertEqual(ProvidersSettingsPane.checkboxText(name: "Claude", isOn: false), "Not checking Claude. Tick to start.")
    }
}

/// A History folder with a recording and no samples in the span, so every registered provider gets a card.
private struct RecordedEmptyHistory: UsageHistoryReading {
    func read(span: HistorySpan, now: Date) -> UsageHistoryRead {
        UsageHistoryRead(folder: .present, hasRecording: true, samples: [],
                         recordingStartedAt: nil, skippedLines: 0, unreadableFiles: 0)
    }
}
