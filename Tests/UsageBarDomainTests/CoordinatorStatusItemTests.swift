import XCTest
import SwiftUI
import Combine
import os
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

private final class StatusCountingFakeReader: UsageReader, @unchecked Sendable {
    let descriptor: ReaderDescriptor
    var reading: ProviderReading
    var sleepNanoseconds: UInt64 = 0
    private(set) var readCount = 0
    private(set) var wasCancelled = false

    init(descriptor: ReaderDescriptor, reading: ProviderReading) {
        self.descriptor = descriptor
        self.reading = reading
    }

    func read() async throws -> ProviderReading {
        try await read(intent: .scheduled)
    }

    func read(intent: Intent) async throws -> ProviderReading {
        readCount += 1
        if sleepNanoseconds > 0 {
            do {
                try await Task.sleep(nanoseconds: sleepNanoseconds)
            } catch {
                wasCancelled = true
                throw error
            }
        }
        return reading
    }
}

// OrderFront makes the window neither key nor main (Apple's NSWindow.orderFront documentation),
// and alpha and mouse are set before the window is ordered in. The window is visible to AppKit,
// so isVisible and ⌘W tests still hold without flashing on screen or activating the app.
@MainActor func presentInvisibly(_ controller: NSWindowController) {
    controller.window?.alphaValue = 0
    controller.window?.ignoresMouseEvents = true
    controller.window?.orderFront(nil)
}

@MainActor
final class CoordinatorStatusItemTests: XCTestCase {
    private let claudePresentation = ProviderPresentation(
        displayName: "Claude",
        compactLabel: "CL",
        accessibilityName: "Claude",
        corePool: ClaudeUsageDecoder.subscriptionPoolID
    )

    private func makeCoordinator(
        now: Date = Date(timeIntervalSince1970: 1_700_000_000),
        reading: ProviderReading? = nil,
        initialState: ProviderPollingState? = nil,
        initialSnapshot: ProviderSnapshot? = nil
    ) throws -> (UsageCoordinator, ProviderRegistry, TestWallClock, StatusCountingFakeReader, InMemoryProviderStateStore, InMemoryProviderSnapshotStore) {
        let clock = TestWallClock(now)
        let sleeper = TestSleeper()

        let desc = try ReaderDescriptor(
            provider: .claude,
            presentation: claudePresentation,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )

        let defaultReading: ProviderReading
        if let reading {
            defaultReading = reading
        } else {
            defaultReading = try ProviderReading(
                windows: [
                    UsageWindow(
                        id: try WindowID(validating: "claude.five-hour"),
                        pool: try QuotaPool(validating: "claude.subscription"),
                        period: .session,
                        displayLabel: "5h",
                        used: try Percentage(used: 35.0),
                        resetsAt: now.addingTimeInterval(3600)
                    ),
                    UsageWindow(
                        id: try WindowID(validating: "claude.seven-day"),
                        pool: try QuotaPool(validating: "claude.subscription"),
                        period: .weekly,
                        displayLabel: "7d",
                        used: try Percentage(used: 55.0),
                        resetsAt: now.addingTimeInterval(86400 * 5)
                    )
                ],
                pools: [
                    QuotaPoolInfo(
                        pool: try QuotaPool(validating: "claude.subscription"),
                        displayName: "Claude subscription"
                    )
                ]
            )
        }

        let reader = StatusCountingFakeReader(descriptor: desc, reading: defaultReading)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let stateStore = InMemoryProviderStateStore()
        if let initialState {
            try stateStore.save(initialState)
        }
        let snapshotStore = InMemoryProviderSnapshotStore()
        if let initialSnapshot {
            try snapshotStore.save(initialSnapshot)
        }
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: RecordingDiagnostics()
        )
        return (coordinator, registry, clock, reader, stateStore, snapshotStore)
    }

    func testInitialScheduledRefreshAndStateStreamUpdatesUI() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        // Allow initial async refresh task to execute
        for _ in 0..<10 {
            if statusItem.currentHeadline != nil { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(statusItem.currentHeadline?.value.used, 55.0)
        XCTAssertEqual(statusItem.currentTitle, "")
        XCTAssertEqual(statusItem.currentAccessibility, "Quota Finch — open usage")
        XCTAssertNotNil(statusItem.currentBarImage)
        XCTAssertTrue(statusItem.currentBarImage?.isTemplate == true)
        XCTAssertEqual(statusItem.eligibleWindows(for: .claude).count, 2)
    }

    func testStartObservationFalseSuppressesObservationAndInitialRefresh() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        // Sleep briefly to ensure no background refresh task executed
        try? await Task.sleep(nanoseconds: 50_000_000)

        // States and headline must remain empty because initial refresh and observation were suppressed
        XCTAssertTrue(statusItem.currentStates.isEmpty)
        XCTAssertNil(statusItem.currentHeadline)
        XCTAssertEqual(statusItem.currentTitle, "")
        XCTAssertEqual(statusItem.currentAccessibility, "Quota Finch — open usage")
        XCTAssertNotNil(statusItem.currentBarImage)
    }

    // Test 10: suite absent, CLI registry -> savedClaudeSource == .cli, claudeSourceAppliesNextLaunch == false
    func testClaudeSourceSettingAbsent() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let defaults = scratch.defaults

        let (coordinator, registry, clock, _, _, _) = try makeCoordinator()
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: defaults,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        XCTAssertEqual(statusItem.savedClaudeSource, .cli)
        XCTAssertFalse(statusItem.claudeSourceAppliesNextLaunch)
    }

    // Test 11: selectClaudeSource(.desktop) -> key equals claude.desktop.usage; claudeSourceAppliesNextLaunch == true
    func testSelectClaudeSourceDesktopWritesKeyAndDoesNotRefresh() async throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let defaults = scratch.defaults

        let (coordinator, registry, clock, reader, _, _) = try makeCoordinator()
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: defaults,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        statusItem.selectClaudeSource(.desktop)

        XCTAssertEqual(defaults.string(forKey: ClaudeSourceSetting.key), ClaudeSource.desktop.rawValue)
        XCTAssertEqual(statusItem.savedClaudeSource, .desktop)
        XCTAssertTrue(statusItem.claudeSourceAppliesNextLaunch)

        // Ensure no background refresh task was dispatched
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(reader.readCount, 0)
        XCTAssertTrue(statusItem.scheduledDelays.isEmpty)
        XCTAssertTrue(statusItem.currentStates.isEmpty)
    }

    // Test 12: selectClaudeSource(.cli) when already .cli and key absent -> key still absent
    func testSelectClaudeSourceSameValueNoOp() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let defaults = scratch.defaults

        let (coordinator, registry, clock, _, _, _) = try makeCoordinator()
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: defaults,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        statusItem.selectClaudeSource(.cli)
        XCTAssertNil(defaults.object(forKey: ClaudeSourceSetting.key))
    }

    // Test 13: suite holds "bogus", CLI registry -> savedClaudeSource == .cli, claudeSourceAppliesNextLaunch == false
    func testClaudeSourceSettingBogusFallsBackToCli() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let defaults = scratch.defaults
        defaults.set("bogus", forKey: ClaudeSourceSetting.key)

        let (coordinator, registry, clock, _, _, _) = try makeCoordinator()
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: defaults,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        XCTAssertEqual(statusItem.savedClaudeSource, .cli)
        XCTAssertFalse(statusItem.claudeSourceAppliesNextLaunch)
    }

    // Test 14: userDefaults: nil -> selectClaudeSource(.desktop) updates savedClaudeSource and writes nothing
    func testClaudeSourceUserDefaultsNilUpdatesInMemoryOnly() throws {
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator()
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: nil,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        XCTAssertEqual(statusItem.savedClaudeSource, .cli)
        statusItem.selectClaudeSource(.desktop)
        XCTAssertEqual(statusItem.savedClaudeSource, .desktop)
        XCTAssertTrue(statusItem.claudeSourceAppliesNextLaunch)
    }

    // Test 15: A Desktop-descriptor registry built by hand -> popoverProviders() status block
    func testDesktopDescriptorPopoverProvidersRemedies() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)
        let sleeper = TestSleeper()

        let reader = FakeReader(
            descriptor: ClaudeDesktopUsageReader.defaultDescriptor,
            behaviour: .succeed(ProviderReading(windows: [], pools: []))
        )
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: RecordingDiagnostics()
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: nil,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        // Case A: .authorizationNeededNotAsked -> Desktop hint
        statusItem.updateUI(states: [.claude: ProviderState(status: .unavailable(.authorizationNeededNotAsked))])
        let providersA = statusItem.popoverProviders()
        XCTAssertEqual(providersA.count, 1)
        XCTAssertEqual(providersA.first?.statusBlock?.hint, "Use Set up Claude Desktop in Settings → Providers → Claude. Keychain access for Claude Desktop is not authorised.")

        // Case B: .providerBinaryMissing -> title Helper not found, detail and hint Desktop text
        statusItem.updateUI(states: [.claude: ProviderState(status: .unavailable(.providerBinaryMissing))])
        let providersB = statusItem.popoverProviders()
        XCTAssertEqual(providersB.count, 1)
        XCTAssertEqual(providersB.first?.statusBlock?.title, "Helper not found")
        XCTAssertEqual(providersB.first?.statusBlock?.detail, "Claude Desktop helper not found in the app bundle")
        XCTAssertEqual(providersB.first?.statusBlock?.hint, "Reinstall Quota Finch. The Claude Desktop helper is missing from this build.")
    }

    // Test 17: claudeSourceStatusText(): CLI registry, saved .cli -> Active: Claude Code CLI; after selectClaudeSource(.desktop) -> Active: Claude Code CLI · Claude Desktop applies next launch
    func testClaudeSourceStatusText() throws {
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator()
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: nil,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        XCTAssertEqual(statusItem.claudeSourceStatusText(), "Active: Claude Code CLI")
        statusItem.selectClaudeSource(.desktop)
        XCTAssertEqual(statusItem.claudeSourceStatusText(), "Active: Claude Code CLI · Claude Desktop applies next launch")
    }

    func testScheduledPollAndUserRefreshDistinguishIntentsUnderGenericBackoff() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        // Setup initial persisted state in generic backoff: lastAttempt 40s ago, nextAttemptAt in 80s
        let backoffState = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: now.addingTimeInterval(80),
            notBefore: nil,
            lastAttempt: now.addingTimeInterval(-40),
            consecutiveFailures: 2
        )

        let (coordinator, registry, clock, reader, _, _) = try makeCoordinator(now: now, initialState: backoffState)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        // Give initial refresh task a moment to finish (it should be denied due to generic backoff)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(reader.readCount, 0, "Initial scheduled refresh must be denied under generic backoff")

        // 1. Scheduled poll tick: must be denied by generic backoff
        await statusItem.performScheduledPoll()
        XCTAssertEqual(reader.readCount, 0, "Scheduled poll must be denied during generic backoff")

        // 2. User-initiated refresh: must clear generic backoff and admit one read
        await statusItem.performUserRefresh()
        XCTAssertEqual(reader.readCount, 1, "User-initiated refresh must clear generic backoff and read")
    }

    func testHostileTimeExpirySuppressesIneligibleWindowsOnTimerTickWhenRefreshDenied() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // Initial state with notBefore in future (at now + 2500s) and a fresh snapshot at now
        let notBeforeState = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: nil,
            notBefore: now.addingTimeInterval(2500),
            lastAttempt: now.addingTimeInterval(-10),
            consecutiveFailures: 0
        )

        let initialSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: try ProviderReading(
                windows: [
                    UsageWindow(
                        id: try WindowID(validating: "claude.five-hour"),
                        pool: try QuotaPool(validating: "claude.subscription"),
                        period: .session,
                        displayLabel: "5h",
                        used: try Percentage(used: 35.0),
                        resetsAt: now.addingTimeInterval(3600)
                    )
                ],
                pools: []
            ),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now
        )

        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(
            now: now,
            initialState: notBeforeState,
            initialSnapshot: initialSnapshot
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        // Immediately update presentation to reflect the loaded snapshot
        statusItem.updateUI(states: await coordinator.states())
        XCTAssertNotNil(statusItem.currentHeadline, "Initial snapshot is fresh and eligible")
        XCTAssertEqual(statusItem.eligibleWindows(for: .claude).count, 1)

        // Advance wall clock by 2000s (snapshot is now 2000s old > maxStaleness 1800s, but notBefore is at 2500s so scheduled refresh will be denied)
        clock.advance(by: 2000)

        // Trigger the exact timer presentation tick seam
        await statusItem.performTimerTick()

        // Assert headline is suppressed and popover eligible windows are empty
        XCTAssertNil(statusItem.currentHeadline, "Stale headline must be suppressed on timer tick")
        XCTAssertTrue(statusItem.eligibleWindows(for: .claude).isEmpty, "Stale popover windows must be suppressed")
        XCTAssertEqual(statusItem.currentTitle, "")
        // Since the icon attention slice (12 Dec 2026) a provider that has read before and has no current reading dims
        // the finch, and the label says so.
        XCTAssertEqual(statusItem.currentAccessibility, "Quota Finch — no current reading for Claude — open usage")
    }

    func testIdleRollingWindowDisplaysAvailableWithoutCountdownOrAbsoluteReset() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let idleWindow = UsageWindow(
            id: try WindowID(validating: "antigravity.3p-5h"),
            pool: try QuotaPool(validating: "3p"),
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: now.addingTimeInterval(18000), // 5 hours in future
            semantics: .idleRolling
        )

        let formatted = try XCTUnwrap(CoordinatorStatusItem.formatReset(window: idleWindow, now: now))
        XCTAssertEqual(formatted, "No usage reported; window rolls while idle")
        XCTAssertFalse(formatted.contains("resets"))
        XCTAssertFalse(formatted.contains("in 5h"))
    }

    func testStartupTransportFailureAdaptsTimerDelayToShortRetry() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        let failureState = ProviderState(
            lastGood: nil,
            status: .failed("The Internet connection appears to be offline"),
            nextAttemptAt: clock.now.addingTimeInterval(5.0),
            consecutiveFailures: 1
        )
        statusItem.updateUI(states: [.claude: failureState])

        let delay = statusItem.nextTimerDelay(at: clock.now)
        XCTAssertEqual(delay, 5.0, accuracy: 1e-6, "Timer delay must adapt to short retry deadline")
    }

    private func makeRealClockCoordinator(
        reading: ProviderReading? = nil,
        initialState: ProviderPollingState? = nil,
        initialSnapshot: ProviderSnapshot? = nil,
        minimumInterval: TimeInterval = 0
    ) throws -> (UsageCoordinator, ProviderRegistry, SystemWallClock, StatusCountingFakeReader) {
        let clock = SystemWallClock()
        let sleeper = SystemSleeper()
        let desc = try ReaderDescriptor(
            provider: .claude,
            presentation: claudePresentation,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: minimumInterval
        )
        let defaultReading: ProviderReading
        if let reading {
            defaultReading = reading
        } else {
            defaultReading = ProviderReading(
                windows: [
                    UsageWindow(
                        id: try WindowID(validating: "claude.five-hour"),
                        pool: try QuotaPool(validating: "claude.subscription"),
                        period: .session,
                        displayLabel: "5h",
                        used: try Percentage(used: 35.0),
                        resetsAt: clock.now.addingTimeInterval(3600)
                    )
                ],
                pools: [
                    QuotaPoolInfo(
                        pool: try QuotaPool(validating: "claude.subscription"),
                        displayName: "Claude subscription"
                    )
                ]
            )
        }
        let reader = StatusCountingFakeReader(descriptor: desc, reading: defaultReading)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let stateStore = InMemoryProviderStateStore()
        if let initialState {
            try stateStore.save(initialState)
        }
        let snapshotStore = InMemoryProviderSnapshotStore()
        if let initialSnapshot {
            try snapshotStore.save(initialSnapshot)
        }
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: RecordingDiagnostics()
        )
        return (coordinator, registry, clock, reader)
    }

    func testDueRetryTimerTickDoesNotCancelReaderAndCommitsResultWithoutSubsecondLoop() async throws {
        let clock = SystemWallClock()
        let now = clock.now
        let initialPolling = ProviderPollingState(
            provider: ProviderID.claude,
            nextAttemptAt: now.addingTimeInterval(0.2),
            notBefore: nil,
            lastAttempt: now.addingTimeInterval(-10),
            consecutiveFailures: 1
        )

        let (coordinator, registry, realClock, reader) = try makeRealClockCoordinator(
            initialState: initialPolling
        )
        reader.sleepNanoseconds = 30_000_000 // 30ms sleep across .refreshing

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: realClock,
            createStatusItem: false,
            startTimer: true,
            startObservation: true
        )

        // Give the timer enough time to fire at 0.5s and allow the 30ms reader to finish,
        // and wait past 1.0s where any spurious subsecond timer would fire.
        try await Task.sleep(nanoseconds: 1_200_000_000)

        // 1. Reader must not have been cancelled and must run exactly once
        XCTAssertFalse(reader.wasCancelled, "In-flight reader must not be cancelled by timer reschedule")
        XCTAssertEqual(reader.readCount, 1, "Reader must have executed exactly once, not re-triggered by a subsecond loop")

        // 2. Terminal result must commit
        let claudeState = statusItem.currentStates[ProviderID.claude]
        XCTAssertNotNil(claudeState?.lastGood, "Terminal successful reading must commit to lastGood")
        XCTAssertEqual(claudeState?.status, .live, "Provider state must be live after successful read")

        // 3. No subsecond loop: timers scheduled must be initial startTimer (300s), initial observation retry (0.5s), then terminal cadence (300s).
        // If the subsecond loop is reintroduced, intermediate 0.5s delays are scheduled during refresh and readCount > 1.
        XCTAssertEqual(statusItem.scheduledDelays, [300.0, 0.5, 300.0], "Timers scheduled must be initial start (300s), retry (0.5s), then normal cadence (300s) with no intermediate subsecond rescheduling")
        let nextDelay = statusItem.nextTimerDelay(at: realClock.now)
        XCTAssertEqual(nextDelay, 300.0, accuracy: 1e-6, "Scheduler must return to normal 300s cadence, not spin at 0.5s")
    }

    func testScheduledDelaysIsBoundedToSixteenMostRecentEntries() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        // Drive 20 scheduleTimer calls with distinct delays 1.0 ... 20.0
        for i in 1...20 {
            statusItem.scheduleTimer(after: TimeInterval(i))
        }

        // Array must cap at 16 entries and retain the 16 MOST RECENT (5.0 ... 20.0), dropping older entries
        XCTAssertEqual(statusItem.scheduledDelays.count, 16, "scheduledDelays must not exceed 16 entries")
        let expected = (5...20).map { TimeInterval($0) }
        XCTAssertEqual(statusItem.scheduledDelays, expected, "scheduledDelays must retain the most recent 16 entries, dropping older ones")
    }

    func testStartupAuthFailureMaintainsNormalTimerCadence() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        let authState = ProviderState(
            lastGood: nil,
            status: .authenticationRequired(remedy: "Sign in"),
            nextAttemptAt: nil,
            consecutiveFailures: 1
        )
        statusItem.updateUI(states: [.claude: authState])

        let delay = statusItem.nextTimerDelay(at: clock.now)
        XCTAssertEqual(delay, 300.0, accuracy: 1e-6, "Auth failure must maintain normal 300s cadence")
    }

    func testStartupPayloadFailureMaintainsNormalTimerCadence() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        let payloadState = ProviderState(
            lastGood: nil,
            status: .failed("Invalid json"),
            nextAttemptAt: clock.now.addingTimeInterval(300.0),
            consecutiveFailures: 1
        )
        statusItem.updateUI(states: [.claude: payloadState])

        let delay = statusItem.nextTimerDelay(at: clock.now)
        XCTAssertEqual(delay, 300.0, accuracy: 1e-6, "Payload failure must maintain normal 300s cadence")
    }

    // MARK: - Fix Round 1: Next Timer Delay Gates (T17–T20)

    func testTimerWaitsForAttemptFloorWhenDeadlinePassed() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        let state = ProviderState(
            lastGood: nil,
            status: .failed("Transport error"),
            nextAttemptAt: now.addingTimeInterval(-1),
            notBefore: nil,
            lastAttempt: now.addingTimeInterval(-5),
            consecutiveFailures: 1
        )
        statusItem.updateUI(states: [.claude: state])

        let delay = statusItem.nextTimerDelay(at: now)
        XCTAssertEqual(delay, 25.0, accuracy: 1e-6, "Timer must wait for attempt floor when nextAttemptAt has passed")
    }

    func testTimerWaitsForNotBeforeWhenDeadlinePassed() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        let state = ProviderState(
            lastGood: nil,
            status: .failed("Rate limited"),
            nextAttemptAt: now.addingTimeInterval(-1),
            notBefore: now.addingTimeInterval(120),
            lastAttempt: now.addingTimeInterval(-1000),
            consecutiveFailures: 1
        )
        statusItem.updateUI(states: [.claude: state])

        let delay = statusItem.nextTimerDelay(at: now)
        XCTAssertEqual(delay, 120.0, accuracy: 1e-6, "Timer must wait for notBefore when nextAttemptAt has passed")
    }

    func testTimerFiresAtOnceWhenDeadlinePassedAndNoGate() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        let state = ProviderState(
            lastGood: nil,
            status: .failed("Transport error"),
            nextAttemptAt: now.addingTimeInterval(-1),
            notBefore: nil,
            lastAttempt: now.addingTimeInterval(-1000),
            consecutiveFailures: 1
        )
        statusItem.updateUI(states: [.claude: state])

        let delay = statusItem.nextTimerDelay(at: now)
        XCTAssertEqual(delay, 0.5, accuracy: 1e-6, "Timer must fire at once (0.5s minimum) when deadline passed and no gate applies")
    }

    func testWakeFailureDoesNotDriveSubsecondGlobalTicks() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)
        let sleeper = TestSleeper()

        let claudeDesc = try ReaderDescriptor(
            provider: .claude,
            presentation: claudePresentation,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )
        let codexDesc = try ReaderDescriptor(
            provider: .codex,
            presentation: ProviderPresentation(
                displayName: "Codex",
                compactLabel: "CDX",
                accessibilityName: "Codex",
                corePool: try QuotaPool(validating: "codex.subscription")
            ),
            source: try SourceID(validating: "codex.oauth.usage"),
            sourceDisplayName: "Codex OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )

        let failingReader = FakeReader(descriptor: claudeDesc, behaviour: .fail(.transport("offline")))
        let healthyReading = ProviderReading(windows: [], pools: [])
        let healthyReader = FakeReader(descriptor: codexDesc, behaviour: .succeed(healthyReading))

        let registry = try ProviderRegistry(readers: [failingReader, healthyReader], pinned: [.claude, .codex])
        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()

        let retainedSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [], pools: []),
            source: claudeDesc.source,
            sourceDisplayName: claudeDesc.sourceDisplayName,
            readAt: now.addingTimeInterval(-60)
        )
        try snapshotStore.save(retainedSnapshot)
        let seededClaudeState = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: now.addingTimeInterval(1),
            notBefore: nil,
            lastAttempt: now.addingTimeInterval(-60),
            consecutiveFailures: 0
        )
        try stateStore.save(seededClaudeState)

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: RecordingDiagnostics()
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false
        )

        // Seed healthy provider with an initial scheduled read at now
        _ = await coordinator.refreshOne(.codex, intent: .scheduled)
        let initialHealthyCount = healthyReader.readCount
        XCTAssertEqual(initialHealthyCount, 1)

        // Run failing provider's .wake read so it fails and keeps that deadline
        let result = await coordinator.refreshOne(.claude, intent: .wake)
        guard case .completed = result else {
            XCTFail("Expected .completed for wake read")
            return
        }

        // Arm the status item timer and sync UI state
        statusItem.scheduleTimer(after: 300)
        let states = await coordinator.states()
        statusItem.updateUI(states: states)

        let claudeState = states[.claude]
        XCTAssertEqual(claudeState?.nextAttemptAt, now.addingTimeInterval(1))
        XCTAssertTrue(claudeState?.isCurrentTransportFailure == true)

        // Advance the clock 2 s
        clock.advance(by: 2)

        // Call performTimerTick()
        await statusItem.performTimerTick()

        // Assert the re-armed delay is about 28 s, not 0.5 s, and healthy reader did not rise
        let lastDelay = try XCTUnwrap(statusItem.scheduledDelays.last)
        XCTAssertEqual(lastDelay, 28.0, accuracy: 1e-4, "Re-armed delay must be ~28s (30s floor - 2s elapsed), not 0.5s")
        XCTAssertEqual(healthyReader.readCount, initialHealthyCount, "Healthy reader's read count must not rise during tick")
    }

    func testLastGoodReadingPreservedDuringRefresh() throws {


        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let reading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "claude.five-hour"),
                    pool: try! QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 40.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: try! SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now
        )

        let refreshingState = ProviderState(
            lastGood: snapshot,
            status: .refreshing
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: try! makeCoordinator(now: now).0,
            registry: try! makeCoordinator(now: now).1,
            clock: TestWallClock(now),
            createStatusItem: false,
            startTimer: false
        )

        let states: [ProviderID: ProviderState] = [.claude: refreshingState]
        statusItem.updateUI(states: states)
        XCTAssertEqual(statusItem.currentTitle, "")
        XCTAssertEqual(statusItem.currentAccessibility, "Quota Finch — open usage")
        XCTAssertTrue(statusItem.currentHeadline?.isRefreshing == true)
        XCTAssertEqual(statusItem.eligibleWindows(for: .claude).count, 1)
    }

    func testStaleAndResetPassedSuppression() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Reading is 2000s old (exceeds maxStaleness 1800s)
        let staleReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "claude.five-hour"),
                    pool: try! QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 40.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
        let staleSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: staleReading,
            source: try! SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-2000)
        )

        let staleState = ProviderState(lastGood: staleSnapshot, status: .idle)

        let statusItem = CoordinatorStatusItem(
            coordinator: try! makeCoordinator(now: now).0,
            registry: try! makeCoordinator(now: now).1,
            clock: TestWallClock(now),
            createStatusItem: false,
            startTimer: false
        )

        let staleStates: [ProviderID: ProviderState] = [.claude: staleState]
        statusItem.updateUI(states: staleStates)
        XCTAssertNil(statusItem.currentHeadline, "Stale reading must not produce headline")
        XCTAssertEqual(statusItem.currentTitle, "")
        // A stale reading dims the finch since the icon attention slice (12 Dec 2026).
        XCTAssertEqual(statusItem.currentAccessibility, "Quota Finch — no current reading for Claude — open usage")

        // 2. Reset time has already passed
        let expiredReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "claude.five-hour"),
                    pool: try! QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 40.0),
                    resetsAt: now.addingTimeInterval(-10) // In the past
                )
            ],
            pools: []
        )
        let expiredResetSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: expiredReading,
            source: try! SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-60)
        )

        let expiredState = ProviderState(lastGood: expiredResetSnapshot, status: .idle)
        let expiredStates: [ProviderID: ProviderState] = [.claude: expiredState]
        statusItem.updateUI(states: expiredStates)
        XCTAssertNil(statusItem.currentHeadline, "Reset-passed window must not produce headline")
        XCTAssertTrue(statusItem.eligibleWindows(for: .claude).isEmpty, "Reset-passed windows must be suppressed in popover")
    }

    @MainActor
    func testFormatsZeroPercentDistinctFromAbsent() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let harness = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: harness.0,
            registry: harness.1,
            clock: harness.2,
            createStatusItem: false,
            startTimer: false
        )
        let liveZeroReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "claude.five-hour"),
                    pool: try QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 0.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
        let liveZeroSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: liveZeroReading,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: liveZeroSnapshot, status: .live)
        ])
        let liveRows = CoordinatorStatusItem.makeDisplayRows(
            windows: statusItem.eligibleWindows(for: .claude),
            pools: [],
            now: now
        )
        XCTAssertEqual(liveRows.count, 1)
        guard case .active(let liveWin) = liveRows[0] else {
            return XCTFail("Expected active window for live zero")
        }
        XCTAssertEqual(liveWin.used.used, 0.0, "Live 0% must be preserved as active zero")

        // Absent / no snapshot
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .idle)
        ])
        let absentRows = CoordinatorStatusItem.makeDisplayRows(
            windows: statusItem.eligibleWindows(for: .claude),
            pools: [],
            now: now
        )
        XCTAssertTrue(absentRows.isEmpty, "Absent provider has no active rows")
        XCTAssertEqual(statusItem.currentTitle, "")
        XCTAssertEqual(statusItem.currentAccessibility, "Quota Finch — open usage")
    }

    func testTogglePopoverReadsWithScheduledIntent() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        final class IntentRecordingReader: UsageReader, @unchecked Sendable {
            let descriptor: ReaderDescriptor
            let reading: ProviderReading
            private let lock = NSLock()
            private var _recordedIntents: [Intent] = []
            var recordedIntents: [Intent] {
                lock.lock()
                defer { lock.unlock() }
                return _recordedIntents
            }

            init(descriptor: ReaderDescriptor, reading: ProviderReading) {
                self.descriptor = descriptor
                self.reading = reading
            }

            func read() async throws -> ProviderReading {
                try await read(intent: .scheduled)
            }

            func read(intent: Intent) async throws -> ProviderReading {
                lock.lock()
                _recordedIntents.append(intent)
                lock.unlock()
                return reading
            }
        }

        let desc = try ReaderDescriptor(
            provider: .claude,
            presentation: claudePresentation,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 0
        )
        let defaultReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "claude.five-hour"),
                    pool: try QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 35.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: [QuotaPoolInfo(pool: try QuotaPool(validating: "claude.subscription"), displayName: "Claude")]
        )
        let reader = IntentRecordingReader(descriptor: desc, reading: defaultReading)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: TestWallClock(now),
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: TestWallClock(now),
            mouseDownMonitor: RecordingMouseDownMonitor(),
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false,
            startObservation: false
        )

        statusItem.togglePopover()
        // Wait briefly for Task to run
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(reader.recordedIntents.last, .scheduled, "Opening popover must read with .scheduled intent, never .userInitiated")
    }

    @MainActor
    func testFormatsUnavailableStatusItem() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let harness = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: harness.0,
            registry: harness.1,
            clock: harness.2,
            createStatusItem: false,
            startTimer: false
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .unavailable(.providerNotRunning))
        ])
        XCTAssertEqual(statusItem.currentTitle, "")
        XCTAssertEqual(statusItem.currentAccessibility, "Quota Finch — open usage")
        let providers = statusItem.popoverProviders()
        XCTAssertEqual(providers.first?.state.status, .unavailable(.providerNotRunning))
    }

    @MainActor
    func testFormatsRefreshingPreservesSnapshot() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let harness = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: harness.0,
            registry: harness.1,
            clock: harness.2,
            createStatusItem: false,
            startTimer: false
        )
        let reading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "claude.five-hour"),
                    pool: try QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 72.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: snapshot, status: .refreshing)
        ])
        XCTAssertEqual(statusItem.currentTitle, "")
        XCTAssertEqual(statusItem.currentAccessibility, "Quota Finch — open usage")
        XCTAssertEqual(statusItem.currentStates[.claude]?.status, .refreshing)
        XCTAssertEqual(statusItem.eligibleWindows(for: .claude).count, 1)
        XCTAssertEqual(statusItem.eligibleWindows(for: .claude).first?.used.used, 72.0)

        // Projection assertions: refreshing preserves snapshot rows, has no error status block, and displays live age
        let popoverProviders = statusItem.popoverProviders()
        let claudePopover = popoverProviders.first { $0.provider == .claude }
        XCTAssertNotNil(claudePopover)
        XCTAssertNil(claudePopover?.statusBlock)
        XCTAssertEqual(claudePopover?.coreWindows.count, 1)
        XCTAssertEqual(claudePopover?.headerAgeText, "Updated less than 1m ago")
    }

    @MainActor
    func testPopoverHeaderAgeTextWhenIdleWithEligibleSnapshotShowsLastSuccessfulRead() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let harness = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: harness.0,
            registry: harness.1,
            clock: harness.2,
            createStatusItem: false,
            startTimer: false
        )
        let reading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "claude.five-hour"),
                    pool: try QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 50.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-600) // 10m ago
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: snapshot, status: .idle)
        ])
        let popover = statusItem.popoverProviders().first { $0.provider == .claude }
        XCTAssertEqual(popover?.headerAgeText, "Last successful read 10m ago")
    }

    // MARK: - Popover Anchor & Geometry Invariants

    func testPopoverIsInitializedWithFittingContentSize() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false
        )

        let popover = try XCTUnwrap(statusItem.popover)
        XCTAssertEqual(popover.contentSize.width, 420.0)
        XCTAssertGreaterThan(popover.contentSize.height, 0.0)

        if let vc = popover.contentViewController {
            XCTAssertEqual(popover.contentSize, vc.view.fittingSize)
        }
    }

    /// 21 Sep 2026: Mark opened Details on each provider and the popover kept its opening
    /// height, so the new rows fell below the edge. The show-time sync alone cannot follow a
    /// disclosure; the hosting controller must publish its ideal size as preferredContentSize.
    func testPopoverHostingTracksPreferredContentSizeSoDisclosuresGrowIt() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false
        )

        let popover = try XCTUnwrap(statusItem.popover)
        let hosting = try XCTUnwrap(popover.contentViewController as? NSHostingController<SingleProviderPopoverView>)
        XCTAssertTrue(hosting.sizingOptions.contains(.preferredContentSize),
                      "popover must follow the content's ideal height after a disclosure opens")

        // Real provider data, so there is a Details disclosure to open.
        let (_, fixture) = RenderProbe.makeThreeProvidersManyPoolsPopover(now: now)
        statusItem.updateUI(states: fixture.currentStates)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.view.layoutSubtreeIfNeeded()
        let collapsed = hosting.view.fittingSize.height
        let collapsedPreferred = hosting.preferredContentSize.height

        statusItem.toggleResetTimesExpanded(provider: .claude)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.view.layoutSubtreeIfNeeded()
        let expanded = hosting.view.fittingSize.height
        XCTAssertGreaterThan(expanded, collapsed, "opening Details must grow the content the popover follows")
        XCTAssertGreaterThan(hosting.preferredContentSize.height, collapsedPreferred,
                             "preferredContentSize must follow the content, or NSPopover has nothing to track")
    }

    func testPopoverHostingHeightFollowsCapWhenDetailsDisclosuresAreExpanded() throws {
        let now = RenderProbe.fixtureCapturedAt
        let (_, fixture) = RenderProbe.makeThreeProvidersManyPoolsPopover(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: fixture.coordinator,
            registry: fixture.registry,
            clock: fixture.clock,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false,
            startObservation: false
        )

        let popover = try XCTUnwrap(statusItem.popover)
        let hosting = try XCTUnwrap(popover.contentViewController as? NSHostingController<SingleProviderPopoverView>)

        // (i) load fixture states; assert resetItems non-empty and expand Details for each
        statusItem.updateUI(states: fixture.currentStates)
        for (provider, pools) in fixture.expandedPools {
            for pool in pools {
                statusItem.togglePoolExpanded(provider: provider, pool: pool)
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.view.layoutSubtreeIfNeeded()

        let providers = statusItem.popoverProviders()
        for providerID in [ProviderID.claude, .antigravity, .codex] {
            let providerModel = try XCTUnwrap(providers.first(where: { $0.provider == providerID }))
            XCTAssertFalse(providerModel.resetItems.isEmpty, "Provider \(providerID) must have resetItems in fixture")
            statusItem.toggleResetTimesExpanded(provider: providerID)
            XCTAssertTrue(statusItem.isResetTimesExpanded(provider: providerID), "Provider \(providerID) Details must be expanded")
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.view.layoutSubtreeIfNeeded()

        // (ii) control: generous cap (5000) → content really exceeds 838 pt
        hosting.rootView = SingleProviderPopoverView(model: statusItem, maxPopoverHeight: 5000)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.view.layoutSubtreeIfNeeded()

        XCTAssertGreaterThan(hosting.view.fittingSize.height, 838, "Control fitting height must exceed 838 pt")
        XCTAssertGreaterThan(hosting.preferredContentSize.height, 838, "Control preferred height must exceed 838 pt")

        // (iii) capped: rootView at maxPopoverHeight: 838 → both heights <= 838 pt, useful scroller viewport
        hosting.rootView = SingleProviderPopoverView(model: statusItem, maxPopoverHeight: 838)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.view.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(hosting.view.fittingSize.height, 838, "Capped fitting height must be <= 838 pt")
        XCTAssertLessThanOrEqual(hosting.preferredContentSize.height, 838, "Capped preferred height must be <= 838 pt")

        hosting.view.frame = NSRect(origin: .zero, size: hosting.view.fittingSize)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: hosting.view.fittingSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting.view
        hosting.view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let scrollView = try XCTUnwrap(RenderProbe.findScrollView(in: hosting.view))
        let docView = try XCTUnwrap(scrollView.documentView)
        let clipView = scrollView.contentView
        docView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(clipView.bounds.height, 0, "Clip view height must be > 0 (laid out viewport)")
        XCTAssertGreaterThan(docView.frame.height, clipView.bounds.height, "Document height must exceed clip view height")

        // (iv) collapse one provider's Details and expand again → both heights still <= 838 pt
        statusItem.toggleResetTimesExpanded(provider: .claude)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.view.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(hosting.view.fittingSize.height, 838)
        XCTAssertLessThanOrEqual(hosting.preferredContentSize.height, 838)

        statusItem.toggleResetTimesExpanded(provider: .claude)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.view.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(hosting.view.fittingSize.height, 838)
        XCTAssertLessThanOrEqual(hosting.preferredContentSize.height, 838)
    }

    /// 14 Nov 2026 live check: each switch to Tokens showed the reading state in 98 pt and then the rows in 261 pt, so
    /// the popover grew 163 pt when a read ended. Both probe scenarios use the same three active providers, and the
    /// loaded one has no notes, so the heights must match.
    func testTokensReadingStateHasTheLoadedHeight() throws {
        let scenarios = RenderProbe.makeTokensPopoverScenarios(directory: FileManager.default.temporaryDirectory)
        func height(_ name: String) throws -> CGFloat {
            let scenario = try XCTUnwrap(scenarios.first { $0.filename == "\(name).png" })
            let hosting = NSHostingView(rootView: scenario.view)
            hosting.layoutSubtreeIfNeeded()
            return hosting.fittingSize.height
        }
        let loaded = try height("popover_tokens")
        XCTAssertEqual(try height("popover_tokens_loading"), loaded, accuracy: 0.5,
                       "the reading state must take the loaded view's height (loaded: \(loaded) pt)")
    }

    func testPopoverInternalChromeMeasurementPinnedAtZeroContentHeight() throws {
        let now = RenderProbe.fixtureCapturedAt
        let (_, fixture) = RenderProbe.makeThreeProvidersManyPoolsPopover(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: fixture.coordinator,
            registry: fixture.registry,
            clock: fixture.clock,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false,
            startObservation: false
        )

        let popover = try XCTUnwrap(statusItem.popover)
        let hosting = try XCTUnwrap(popover.contentViewController as? NSHostingController<SingleProviderPopoverView>)

        statusItem.updateUI(states: fixture.currentStates)
        hosting.rootView = SingleProviderPopoverView(model: statusItem, maxPopoverHeight: 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.view.layoutSubtreeIfNeeded()

        hosting.view.frame = NSRect(origin: .zero, size: hosting.view.fittingSize)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: hosting.view.fittingSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting.view
        hosting.view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let scrollView = try XCTUnwrap(RenderProbe.findScrollView(in: hosting.view))
        let clipView = scrollView.contentView

        XCTAssertEqual(clipView.bounds.height, 0, "Scroller clip height must be 0 when maxPopoverHeight is 0")
        XCTAssertEqual(
            hosting.view.fittingSize.height,
            SingleProviderPopoverView.internalChromeHeight,
            accuracy: 1.0,
            "Fitting height at zero content budget must equal internalChromeHeight within 1 pt"
        )
    }

    func testPopoverMaxHeightFormula() {
        XCTAssertEqual(
            CoordinatorStatusItem.popoverMaxHeight(anchorBottom: 954.5, visibleMinY: 81),
            843.5,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CoordinatorStatusItem.popoverMaxHeight(anchorBottom: 700, visibleMinY: 0),
            670,
            accuracy: 0.001
        )
    }

    func testTogglePopoverSynchronizesContentSizeBeforeShow() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            mouseDownMonitor: RecordingMouseDownMonitor(),
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false
        )

        let recordingPopover = RecordingPopover()
        recordingPopover.behavior = .transient
        let hosting = NSHostingController(
            rootView: SingleProviderPopoverView(model: statusItem)
        )
        recordingPopover.contentViewController = hosting
        let trueFittingSize = hosting.view.fittingSize
        XCTAssertGreaterThan(trueFittingSize.width, 0.0)
        XCTAssertGreaterThan(trueFittingSize.height, 0.0)

        // Deliberately set contentSize to wrong/stale dimensions before show
        recordingPopover.contentSize = CGSize(width: 1.0, height: 1.0)
        statusItem.popover = recordingPopover

        // Calling togglePopover must restore/synchronize contentSize to fittingSize at the show boundary
        statusItem.togglePopover()

        XCTAssertEqual(recordingPopover.showCallCount, 1)
        XCTAssertEqual(recordingPopover.recordedContentSizeAtShow, trueFittingSize)
        XCTAssertNotEqual(recordingPopover.recordedContentSizeAtShow, CGSize(width: 1.0, height: 1.0))
    }

    /// After the gear menu has been used, a `.transient` popover no longer closes on a click in
    /// another app, and `didResignActiveNotification` is never posted for that click: a watcher on
    /// NSWorkspace activation saw zero events across the whole gesture (16 Sep 2026 13:00,
    /// `scratch/two-defects-install-evidence-2026-09-16/activation-watch-1.txt`). So the popover
    /// closes on the outside mouse-down itself, through a monitor that exists only while it is shown.
    func testPopoverClosesOnOutsideMouseDownWhileShownAndTheMonitorIsRemovedOnClose() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let appCenter = NotificationCenter()
        let monitor = RecordingMouseDownMonitor()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            appNotificationCenter: appCenter,
            mouseDownMonitor: monitor,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false,
            startObservation: false
        )

        let popover = RecordingPopover()
        popover.contentViewController = NSHostingController(rootView: SingleProviderPopoverView(model: statusItem))
        statusItem.popover = popover

        // Nothing is watched while the popover is closed.
        XCTAssertEqual(monitor.startCallCount, 0)

        statusItem.togglePopover()
        XCTAssertTrue(popover.isShown)
        XCTAssertEqual(monitor.startCallCount, 1, "showing the popover must start the outside-click monitor")

        monitor.fire()
        XCTAssertEqual(popover.closeCallCount, 1, "an outside mouse-down must close the shown popover")
        XCTAssertFalse(popover.isShown)

        // The fake's performClose does not post didClose; production NSPopover does. Post it as
        // AppKit would and require the monitor to go with it.
        appCenter.post(name: NSPopover.didCloseNotification, object: popover)
        XCTAssertEqual(monitor.stopCallCount, 1, "closing the popover must stop the monitor")

        // A stale handler firing after close must not close again.
        monitor.fire()
        XCTAssertEqual(popover.closeCallCount, 1)
    }

    /// main.swift builds the app's status item from the defaults, so the default bar must be the system one or the
    /// installed app loses its finch.
    func testProductionStatusItemUsesTheSystemStatusBar() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        XCTAssertTrue(statusItem.statusBar === NSStatusBar.system)
    }

    /// The tests' private bar only keeps finches out of the menu bar if setupUI asks that bar for the item.
    func testTestStatusItemsGoToTheStatusBarTheyAreGiven() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let bar = NSStatusBar()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: true,
            statusBar: bar,
            startTimer: false,
            startObservation: false
        )

        XCTAssertTrue(statusItem.statusItem?.statusBar === bar)
        XCTAssertTrue(statusItem.statusItem?.statusBar !== NSStatusBar.system)
    }

    // MARK: - Wake-Triggered Refresh

    func testWakeNotificationTriggersRefreshWhenAllowed() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, reader, _, _) = try makeCoordinator(now: now)
        let notificationCenter = NotificationCenter()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: notificationCenter,
            createStatusItem: false,
            startTimer: false
        )

        // Wait for initial scheduled refresh task from init to complete
        for _ in 0..<20 {
            if reader.readCount >= 1 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(reader.readCount, 1, "Init kicks off initial refresh")

        // Advance clock past minimum interval (minimumInterval is 30s)
        clock.advance(by: 31)

        // Post wake notification
        notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)

        // Allow wake task to execute
        for _ in 0..<20 {
            if reader.readCount >= 2 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(reader.readCount, 2, "Wake notification should trigger performTimerTick and cause a second read")
    }

    func testWakeAfterLongCompletedScheduledReadDoesNotStartSequentialSecondRead() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)
        let sleeper = TestSleeper()
        let reader = try FakeReader(
            descriptor: FakeReader.antigravityDescriptor(), // 5-second floor
            behaviour: .blockUntilReleased(
                ProviderReading(windows: [], pools: [])
            )
        )
        let registry = try ProviderRegistry(
            readers: [reader],
            pinned: [.antigravity]
        )
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: RecordingDiagnostics()
        )
        let notificationCenter = NotificationCenter()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: notificationCenter,
            createStatusItem: false,
            startTimer: false
        )

        // The init-triggered scheduled read is definitely in flight.
        await reader.waitUntilEntered()
        XCTAssertEqual(reader.readCount, 1)

        // Elapse more than Antigravity's floor while the same read remains open.
        clock.advance(by: 6)
        reader.release()

        // Establish completion, not merely read entry.
        while (await coordinator.states())[.antigravity]?.isRefreshing == true {
            await Task.yield()
        }
        let completedStates = await coordinator.states()
        XCTAssertEqual(
            completedStates[.antigravity]?.status,
            .live
        )
        XCTAssertEqual(reader.readCount, 1)

        // Now wake after completion, when the start-based floor has expired.
        notificationCenter.post(
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        // Let the observer's MainActor task execute. The existing positive-control
        // wake test separately proves that posting reaches performTimerTick().
        for _ in 0..<100 {
            await Task.yield()
            if reader.readCount > 1 { break }
        }

        XCTAssertEqual(
            reader.readCount,
            1,
            "Wake immediately after a long completed scheduled read must not start a sequential duplicate"
        )

        _ = statusItem
    }

    func testWakeObserverRemovedOnDeinit() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let notificationCenter = RecordingNotificationCenter()

        var registeredTokens: [NSObjectProtocol] = []
        do {
            let statusItem = CoordinatorStatusItem(
                coordinator: coordinator,
                registry: registry,
                clock: clock,
                notificationCenter: notificationCenter,
                createStatusItem: false,
                startTimer: false
            )
            XCTAssertEqual(notificationCenter.registeredTokens.count, 2, "Must register exactly two observers (wake + appearance)")
            registeredTokens = notificationCenter.registeredTokens
            _ = statusItem
        }

        // statusItem is deallocated here.
        XCTAssertEqual(notificationCenter.removedTokens.count, 2, "Must call removeObserver for both tokens on deinit")
        for token in registeredTokens {
            XCTAssertTrue(notificationCenter.removedTokens.contains(where: { ($0 as? NSObjectProtocol) === token }), "Each registered token must be removed")
        }
    }

    // MARK: - Multi-Provider Popover & Formatting Tests

    private func makeMultiProviderCoordinator(
        now: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) throws -> (CoordinatorStatusItem, UsageCoordinator, ProviderRegistry, TestWallClock) {
        let clock = TestWallClock(now)
        let sleeper = TestSleeper()

        let claudeDesc = try ReaderDescriptor(
            provider: .claude,
            presentation: claudePresentation,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )
        let claudeReading = try ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "claude.five-hour"),
                    pool: try QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 35.0),
                    resetsAt: now.addingTimeInterval(3600)
                ),
                UsageWindow(
                    id: try WindowID(validating: "claude.seven-day"),
                    pool: try QuotaPool(validating: "claude.subscription"),
                    period: .weekly,
                    displayLabel: "7d",
                    used: try Percentage(used: 55.0),
                    resetsAt: now.addingTimeInterval(86400 * 5)
                )
            ],
            pools: [
                QuotaPoolInfo(
                    pool: try QuotaPool(validating: "claude.subscription"),
                    displayName: "Claude subscription"
                )
            ]
        )
        let claudeReader = StatusCountingFakeReader(descriptor: claudeDesc, reading: claudeReading)

        let agDesc = try ReaderDescriptor(
            provider: .antigravity,
            presentation: ProviderPresentation(
                displayName: "Antigravity",
                compactLabel: "AG",
                accessibilityName: "Antigravity",
                corePool: try! QuotaPool(validating: "gemini")
            ),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 5
        )
        let agReading = try ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "antigravity.gemini-5h"),
                    pool: try QuotaPool(validating: "gemini"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 2.0),
                    resetsAt: now.addingTimeInterval(1800)
                ),
                UsageWindow(
                    id: try WindowID(validating: "antigravity.gemini-weekly"),
                    pool: try QuotaPool(validating: "gemini"),
                    period: .weekly,
                    displayLabel: "wk",
                    used: try Percentage(used: 4.0),
                    resetsAt: now.addingTimeInterval(86400 * 3)
                ),
                UsageWindow(
                    id: try WindowID(validating: "antigravity.3p-5h"),
                    pool: try QuotaPool(validating: "3p"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 0.0),
                    resetsAt: now.addingTimeInterval(1800)
                ),
                UsageWindow(
                    id: try WindowID(validating: "antigravity.3p-weekly"),
                    pool: try QuotaPool(validating: "3p"),
                    period: .weekly,
                    displayLabel: "wk",
                    used: try Percentage(used: 0.0),
                    resetsAt: now.addingTimeInterval(86400 * 3)
                )
            ],
            pools: [
                QuotaPoolInfo(
                    pool: try QuotaPool(validating: "gemini"),
                    displayName: "Gemini Models"
                ),
                QuotaPoolInfo(
                    pool: try QuotaPool(validating: "3p"),
                    displayName: "Claude and GPT models"
                )
            ]
        )
        let agReader = StatusCountingFakeReader(descriptor: agDesc, reading: agReading)

        let registry = try ProviderRegistry(
            readers: [claudeReader, agReader],
            pinned: [.claude, .antigravity]
        )

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: RecordingDiagnostics()
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false
        )

        return (statusItem, coordinator, registry, clock)
    }

    func testPopoverLoopRendersAllPinnedProviders() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)

        // Wait for initial refresh
        for _ in 0..<20 {
            if statusItem.eligibleWindows(for: .antigravity).count == 4 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let providers = statusItem.popoverProviders()
        XCTAssertEqual(providers.count, 2, "Must render both pinned providers")

        // Claude: 1 pool -> header is just provider name, rows have no prefix
        XCTAssertEqual(providers[0].provider, .claude)
        XCTAssertEqual(providers[0].displayName, "Claude")
        XCTAssertNil(providers[0].subtitle)
        XCTAssertEqual(providers[0].pools.count, 1)
        XCTAssertEqual(providers[0].eligibleWindows.count, 2)
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[0].eligibleWindows[0], pools: providers[0].pools), "Session · 5h")
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[0].eligibleWindows[1], pools: providers[0].pools), "Week")

        // Antigravity: 2 pools -> header is just provider name, rows prefixed with pool name
        XCTAssertEqual(providers[1].provider, .antigravity)
        XCTAssertEqual(providers[1].displayName, "Antigravity")
        XCTAssertEqual(providers[1].subtitle, "Gemini models")
        XCTAssertEqual(providers[1].pools.count, 2)
        XCTAssertEqual(providers[1].eligibleWindows.count, 4)
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[1].eligibleWindows[0], pools: providers[1].pools), "Gemini Models · Session · 5h")
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[1].eligibleWindows[1], pools: providers[1].pools), "Gemini Models · Week")
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[1].eligibleWindows[2], pools: providers[1].pools), "Claude and GPT models · Session · 5h")
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[1].eligibleWindows[3], pools: providers[1].pools), "Claude and GPT models · Week")

        // Check fitting height increases when two providers are present
        let (singleCoord, singleReg, singleClock, _, _, _) = try makeCoordinator(now: now)
        let singleStatusItem = CoordinatorStatusItem(
            coordinator: singleCoord,
            registry: singleReg,
            clock: singleClock,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false
        )
        for _ in 0..<20 {
            if singleStatusItem.eligibleWindows(for: .claude).count == 2 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let singleHeight = singleStatusItem.popover!.contentViewController!.view.fittingSize.height
        let multiHeight = statusItem.popover!.contentViewController!.view.fittingSize.height
        XCTAssertGreaterThan(multiHeight, singleHeight + 50, "Multi-provider popover must render taller than single-provider")
    }

    func testPopoverFooterUpdatedAcrossMultiplePinnedProviders() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)

        // Case A: Claude reading 10m ago (eligible), Antigravity reading 2m ago (eligible)
        let claudeReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "claude.five-hour"),
                    pool: try! QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 35.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
        let claudeSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: claudeReading,
            source: try! SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-600) // 10m ago
        )

        let agReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "antigravity.gemini-5h"),
                    pool: try! QuotaPool(validating: "gemini"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 2.0),
                    resetsAt: now.addingTimeInterval(1800)
                )
            ],
            pools: []
        )
        let agSnapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: agReading,
            source: try! SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            readAt: now.addingTimeInterval(-120) // 2m ago
        )

        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claudeSnapshot, status: .live),
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])

        // Footer reports the OLDEST age (10m ago, not 2m ago)
        XCTAssertEqual(statusItem.footerUpdatedText(), "updated 10m ago", "Footer must show oldest age among eligible providers")
        let providersA = statusItem.popoverProviders()
        XCTAssertEqual(providersA[0].headerAgeText, "Updated 10m ago", "Claude header must report its own age")
        XCTAssertEqual(providersA[1].headerAgeText, "Updated 2m ago", "Antigravity header must report its own age")

        // Case B: Partial expiry - Claude expired (> 1800s ago), Antigravity fresh (2m ago)
        let oldSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: claudeReading,
            source: try! SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-2500)
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: oldSnapshot, status: .idle),
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])
        XCTAssertEqual(statusItem.footerUpdatedText(), "reading expired", "Partial expiry must reach reading expired branch")
        let providersB = statusItem.popoverProviders()
        XCTAssertEqual(providersB[0].headerAgeText, "Last successful read 41m ago", "Claude header must report last successful read when wholly ineligible")
        XCTAssertEqual(providersB[1].headerAgeText, "Updated 2m ago", "Antigravity header must report its own age")

        // Case C: Neither has reading
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .idle),
            .antigravity: ProviderState(lastGood: nil, status: .idle)
        ])
        XCTAssertEqual(statusItem.footerUpdatedText(), "no reading yet")
        let providersC = statusItem.popoverProviders()
        XCTAssertNil(providersC[0].headerAgeText)
        XCTAssertNil(providersC[1].headerAgeText)
    }

    func testResetFormattingInsideTodayAndBeyondToday() {
        let tz = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz

        // Reference now: 2026-08-27 12:00:00 UTC
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 8
        comps.day = 27
        comps.hour = 12
        comps.minute = 0
        comps.second = 0
        let now = cal.date(from: comps)!

        // Case 1: Inside today, 45 minutes remaining (12:45 UTC)
        let insideToday45m = now.addingTimeInterval(45 * 60)
        let formatted45m = CoordinatorStatusItem.formatReset(
            resetsAt: insideToday45m,
            now: now,
            calendar: cal,
            timeZone: tz
        )
        XCTAssertEqual(formatted45m, "resets 12:45 · in 45m")

        // Case 2: Inside today, 2h 15m remaining (14:15 UTC)
        let insideToday2h15m = now.addingTimeInterval(2 * 3600 + 15 * 60)
        let formatted2h15m = CoordinatorStatusItem.formatReset(
            resetsAt: insideToday2h15m,
            now: now,
            calendar: cal,
            timeZone: tz
        )
        XCTAssertEqual(formatted2h15m, "resets 14:15 · in 2h 15m")

        // Case 3: Inside today, exactly 3 hours remaining (15:00 UTC)
        let insideToday3h = now.addingTimeInterval(3 * 3600)
        let formatted3h = CoordinatorStatusItem.formatReset(
            resetsAt: insideToday3h,
            now: now,
            calendar: cal,
            timeZone: tz
        )
        XCTAssertEqual(formatted3h, "resets 15:00 · in 3h")

        // Case 4: Beyond today: Tuesday 1 Sep 2026, 07:00 UTC
        var sep1Comps = DateComponents()
        sep1Comps.year = 2026
        sep1Comps.month = 9
        sep1Comps.day = 1
        sep1Comps.hour = 7
        sep1Comps.minute = 0
        sep1Comps.second = 0
        let sep1 = cal.date(from: sep1Comps)!
        let formattedSep1 = CoordinatorStatusItem.formatReset(
            resetsAt: sep1,
            now: now,
            calendar: cal,
            timeZone: tz
        )
        XCTAssertEqual(formattedSep1, "resets Tue 1 Sep, 07:00")
    }

    func testWindowLabelsBecomeSessionAndWeek() {
        XCTAssertEqual(CoordinatorStatusItem.windowLabel(for: .session), "Session · 5h")
        XCTAssertEqual(CoordinatorStatusItem.windowLabel(for: .weekly), "Week")
    }

    func testUsageColorBandsMatchSpec() {
        // Below 60%: normal
        XCTAssertEqual(UsageColorBand.of(percentage: 0.0), .normal)
        XCTAssertEqual(UsageColorBand.of(percentage: 59.99), .normal)

        // 60% to below 85%: warning
        XCTAssertEqual(UsageColorBand.of(percentage: 60.0), .warning)
        XCTAssertEqual(UsageColorBand.of(percentage: 84.99), .warning)

        // 85% and above: danger
        XCTAssertEqual(UsageColorBand.of(percentage: 85.0), .danger)
        XCTAssertEqual(UsageColorBand.of(percentage: 100.0), .danger)
        // Verify RGB definitions for warning (#E8A33D) and danger (#FF6159)
        let warnNS = UsageColorBand.warning.nsColor
        XCTAssertEqual(warnNS.redComponent, 232 / 255.0, accuracy: 1e-4)
        XCTAssertEqual(warnNS.greenComponent, 163 / 255.0, accuracy: 1e-4)
        let dangerNS = UsageColorBand.danger.nsColor
        XCTAssertEqual(dangerNS.redComponent, 255 / 255.0, accuracy: 1e-4)
        XCTAssertEqual(dangerNS.greenComponent, 97 / 255.0, accuracy: 1e-4)
        XCTAssertEqual(dangerNS.blueComponent, 89 / 255.0, accuracy: 1e-4)
    }

    // MARK: - Popover Rows & Windows Invariants

    func testMakeDisplayRowsIncludesInactiveSessionRowForPoolsWithoutSessionWindow() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let subPool = QuotaPoolInfo(pool: try QuotaPool(validating: "claude.subscription"), displayName: "Claude subscription")
        let weeklyWin = UsageWindow(
            id: try WindowID(validating: "claude.seven-day"),
            pool: try QuotaPool(validating: "claude.subscription"),
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 50.0),
            resetsAt: now.addingTimeInterval(86400 * 3)
        )

        let rows = CoordinatorStatusItem.makeDisplayRows(windows: [weeklyWin], pools: [subPool], now: now)
        XCTAssertEqual(rows.count, 2)
        guard case .inactiveSession(let pool) = rows[0] else {
            return XCTFail("Expected first row to be inactiveSession, got \(rows[0])")
        }
        XCTAssertEqual(pool.rawValue, "claude.subscription")

        guard case .active(let win) = rows[1] else {
            return XCTFail("Expected second row to be active, got \(rows[1])")
        }
        XCTAssertEqual(win.id.rawValue, "claude.seven-day")
    }

    func testEligibleWindowsRechecksClockAtReadTime() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, clock) = try makeMultiProviderCoordinator(now: now)

        let reading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "claude.five-hour"),
                    pool: try! QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 35.0),
                    resetsAt: now.addingTimeInterval(60) // resets in 60s
                )
            ],
            pools: []
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: try! SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now
        )

        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: snapshot, status: .live)
        ])

        XCTAssertEqual(statusItem.eligibleWindows(for: .claude).count, 1, "Window is eligible at now")

        // Advance clock past reset time WITHOUT calling updateUI
        clock.advance(by: 61)

        XCTAssertEqual(statusItem.eligibleWindows(for: .claude).count, 0, "Window whose reset passed must be filtered at read time, not served stale")
    }

    @MainActor
    func testAppearanceChangeNotificationUpdatesAppearance() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let notificationCenter = NotificationCenter()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: notificationCenter,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.aboutWindowController?.close()
        }

        // 1. Initial .system: popover has nil appearance (inherits system)
        XCTAssertEqual(statusItem.savedAppearance, .system)
        XCTAssertNil(statusItem.popover?.appearance)
        XCTAssertNotNil(statusItem.currentBarImage)
        XCTAssertTrue(statusItem.currentBarImage?.isTemplate == true)

        // 2. Select explicit dark: popover and About window gain .darkAqua
        statusItem.selectAppearance(.dark)
        XCTAssertEqual(statusItem.savedAppearance, .dark)
        XCTAssertEqual(statusItem.resolvedAppearance?.name, NSAppearance.Name.darkAqua)
        XCTAssertEqual(statusItem.popover?.appearance?.name, NSAppearance.Name.darkAqua)

        statusItem.showAbout()
        XCTAssertEqual(statusItem.aboutWindowController?.window?.appearance?.name, NSAppearance.Name.darkAqua)

        // 3. Post appearance change notification: explicit preference and window appearances survive
        notificationCenter.post(name: CoordinatorStatusItem.appearanceDidChangeNotification, object: nil)
        XCTAssertEqual(statusItem.savedAppearance, .dark)
        XCTAssertEqual(statusItem.popover?.appearance?.name, NSAppearance.Name.darkAqua)
        XCTAssertEqual(statusItem.aboutWindowController?.window?.appearance?.name, NSAppearance.Name.darkAqua)

        // 4. Rebuilt popover root maintains appearance
        statusItem.togglePopover()
        XCTAssertEqual(statusItem.popover?.appearance?.name, NSAppearance.Name.darkAqua)

        // 5. Close and reopen About window reuses window controller with dark appearance
        statusItem.aboutWindowController?.close()
        statusItem.showAbout()
        XCTAssertEqual(statusItem.aboutWindowController?.window?.appearance?.name, NSAppearance.Name.darkAqua)

        // 6. Select explicit light: updates popover and About window to .aqua
        statusItem.selectAppearance(.light)
        XCTAssertEqual(statusItem.savedAppearance, .light)
        XCTAssertEqual(statusItem.resolvedAppearance?.name, NSAppearance.Name.aqua)
        XCTAssertEqual(statusItem.popover?.appearance?.name, NSAppearance.Name.aqua)
        XCTAssertEqual(statusItem.aboutWindowController?.window?.appearance?.name, NSAppearance.Name.aqua)

        // 7. Revert to system: clears popover and About window appearance overrides (nil inherits system)
        statusItem.selectAppearance(.system)
        XCTAssertEqual(statusItem.savedAppearance, .system)
        XCTAssertNil(statusItem.resolvedAppearance)
        XCTAssertNil(statusItem.popover?.appearance)
        XCTAssertNil(statusItem.aboutWindowController?.window?.appearance)
    }

    func testStatusItemInitializesWithFinchTemplateImageAndNeverStartsContentless() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: NotificationCenter(),
            createStatusItem: false,
            startTimer: false
        )

        // Must immediately have a non-nil finch template image
        guard let image = statusItem.currentBarImage else {
            return XCTFail("currentBarImage must be non-nil immediately after initialization")
        }
        XCTAssertEqual(image.size.width, 18.0)
        XCTAssertEqual(image.size.height, 18.0)
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(statusItem.currentTitle, "")
        XCTAssertEqual(statusItem.currentAccessibility, "Quota Finch — open usage")
    }

    func testEligibleWindowsOrdersSessionBeforeWeeklyEvenWhenSnapshotHasWeeklyFirst() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: NotificationCenter(),
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let pool = try QuotaPool(validating: "test.pool")
        let weeklyWindow = UsageWindow(
            id: try WindowID(validating: "test.weekly"),
            pool: pool,
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 50.0),
            resetsAt: now.addingTimeInterval(86400 * 3)
        )
        let sessionWindow = UsageWindow(
            id: try WindowID(validating: "test.session"),
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 35.0),
            resetsAt: now.addingTimeInterval(3600)
        )

        // Intentionally hand over weekly first in the snapshot windows array
        let reading = ProviderReading(
            windows: [weeklyWindow, sessionWindow],
            pools: [QuotaPoolInfo(pool: pool, displayName: "Test Pool")]
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-60)
        )

        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: snapshot, status: .live)
        ])

        // Direct eligibleWindows call must return session first, then weekly
        let eligible = statusItem.eligibleWindows(for: .claude)
        XCTAssertEqual(eligible.count, 2)
        XCTAssertEqual(eligible[0].period, .session, "First eligible window must be session even when weekly was first in snapshot")
        XCTAssertEqual(eligible[0].id.rawValue, "test.session")
        XCTAssertEqual(eligible[1].period, .weekly, "Second eligible window must be weekly")
        XCTAssertEqual(eligible[1].id.rawValue, "test.weekly")

        // Popover provider view model must also render session first, then weekly
        let providers = statusItem.popoverProviders()
        XCTAssertEqual(providers.first?.eligibleWindows[0].period, .session)
        XCTAssertEqual(providers.first?.eligibleWindows[1].period, .weekly)
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[0].eligibleWindows[0], pools: providers[0].pools), "Session · 5h")
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[0].eligibleWindows[1], pools: providers[0].pools), "Week")
    }

    func testAntigravityUnavailabilityHintSpecifiesIDE() {
        let agyHint = CoordinatorStatusItem.unavailabilityHint(provider: .antigravity, reason: .providerNotRunning)
        XCTAssertEqual(agyHint, "Start Antigravity, or install the agy CLI.")

        let claudeHint = CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .providerNotRunning, displayName: "Claude")
        XCTAssertEqual(claudeHint, "Check that Claude is running. Then refresh.")
    }

    func testNewUnavailabilityHints() {
        // Antigravity hints
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityHint(provider: .antigravity, reason: .providerBinaryMissing), "Install agy, or start Antigravity.")
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityHint(provider: .antigravity, reason: .providerSpawnFailed("process failed")), "Check that agy runs from a terminal.")
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityHint(provider: .antigravity, reason: .providerNotReady), "Refresh.")

        // Claude hints (P1: must never suggest agy for Claude)
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .providerBinaryMissing), "Check that /usr/bin/security is installed on macOS.")
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .providerSpawnFailed("spawn err 13")), "Refresh, or check system resources. Quota Finch could not start the helper.")
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .authorizationDeclined), "Refresh. Keychain access was denied.")

        // Details (P1: must distinguish Claude from Antigravity)
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityDetail(.providerBinaryMissing, provider: .claude), "/usr/bin/security not found")
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityDetail(.providerBinaryMissing, provider: .antigravity), "agy CLI not found")
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityDetail(.providerSpawnFailed("errno 13"), provider: .claude), "Could not run /usr/bin/security (errno 13)")
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityDetail(.providerSpawnFailed("errno 13"), provider: .antigravity), "Could not start the agy CLI (errno 13)")
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityDetail(.authorizationDeclined), "Keychain access was denied")
    }

    func testUnavailableNoticeUsesOrangeTint() {
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityNoticeTint, .orange, "Unavailable notice must use .orange tint, preserving severity distinction")
    }

    func testClaudeSourceRemedyTableAssertions() {
        // 1. .credentialMissing hint
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .credentialMissing, claudeSource: .desktop),
            "Open Claude Desktop and sign in. Then refresh."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .credentialMissing, claudeSource: .cli),
            "Check the Claude Code login keychain entry. Then refresh."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .credentialMissing, claudeSource: nil),
            "Check the Claude Code login keychain entry. Then refresh."
        )

        // 2. .credentialMissing detail
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.credentialMissing, provider: .claude, claudeSource: .desktop),
            "Claude Desktop credential not found"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.credentialMissing, provider: .claude, claudeSource: .cli),
            "Credential missing in login keychain"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.credentialMissing, provider: .claude, claudeSource: nil),
            "Credential missing in login keychain"
        )

        // 3. .credentialUnreadable detail
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.credentialUnreadable, provider: .claude, claudeSource: .desktop),
            "Could not read or validate Claude Desktop credentials"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.credentialUnreadable, provider: .claude, claudeSource: .cli),
            "Credential absent, or the keychain search failed"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.credentialUnreadable, provider: .claude, claudeSource: nil),
            "Credential absent, or the keychain search failed"
        )

        // 4. .authorizationNeededNotAsked hint
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .authorizationNeededNotAsked, claudeSource: .desktop),
            "Use Set up Claude Desktop in Settings → Providers → Claude. Keychain access for Claude Desktop is not authorised."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .authorizationNeededNotAsked, claudeSource: .cli),
            "Refresh. Keychain access is not authorised."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .authorizationNeededNotAsked, claudeSource: nil),
            "Refresh. Keychain access is not authorised."
        )

        // 5. .providerBinaryMissing title
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityNoticeTitle(.providerBinaryMissing, claudeSource: .desktop),
            "Helper not found"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityNoticeTitle(.providerBinaryMissing, claudeSource: .cli),
            "CLI not found"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityNoticeTitle(.providerBinaryMissing, claudeSource: nil),
            "CLI not found"
        )

        // 6. .providerBinaryMissing hint
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .providerBinaryMissing, claudeSource: .desktop),
            "Reinstall Quota Finch. The Claude Desktop helper is missing from this build."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .providerBinaryMissing, claudeSource: .cli),
            "Check that /usr/bin/security is installed on macOS."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .providerBinaryMissing, claudeSource: nil),
            "Check that /usr/bin/security is installed on macOS."
        )

        // 7. .providerBinaryMissing detail
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.providerBinaryMissing, provider: .claude, claudeSource: .desktop),
            "Claude Desktop helper not found in the app bundle"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.providerBinaryMissing, provider: .claude, claudeSource: .cli),
            "/usr/bin/security not found"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.providerBinaryMissing, provider: .claude, claudeSource: nil),
            "/usr/bin/security not found"
        )

        // 8. .providerSpawnFailed hint
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .providerSpawnFailed("spawn err 13"), claudeSource: .desktop),
            "Refresh. Quota Finch could not start the Claude Desktop helper."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .providerSpawnFailed("spawn err 13"), claudeSource: .cli),
            "Refresh, or check system resources. Quota Finch could not start the helper."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .providerSpawnFailed("spawn err 13"), claudeSource: nil),
            "Refresh, or check system resources. Quota Finch could not start the helper."
        )

        // 9. .providerSpawnFailed detail
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.providerSpawnFailed("errno 13"), provider: .claude, claudeSource: .desktop),
            "Could not start the Claude Desktop helper (errno 13)"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.providerSpawnFailed("errno 13"), provider: .claude, claudeSource: .cli),
            "Could not run /usr/bin/security (errno 13)"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.providerSpawnFailed("errno 13"), provider: .claude, claudeSource: nil),
            "Could not run /usr/bin/security (errno 13)"
        )

        // 10. .providerSpawnFailed detail (empty message)
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.providerSpawnFailed(""), provider: .claude, claudeSource: .desktop),
            "Could not start the Claude Desktop helper"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.providerSpawnFailed(""), provider: .claude, claudeSource: .cli),
            "Could not run /usr/bin/security"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityDetail(.providerSpawnFailed(""), provider: .claude, claudeSource: nil),
            "Could not run /usr/bin/security"
        )
    }

    func testDiagnosticFailureWithStaleReadingSuppressesExpiredInHeaderAndFooter() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)

        let staleReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "antigravity.gemini-5h"),
                    pool: try! QuotaPool(validating: "gemini"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 10.0),
                    resetsAt: now.addingTimeInterval(1800)
                )
            ],
            pools: []
        )
        let staleSnapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: staleReading,
            source: try! SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            readAt: now.addingTimeInterval(-2500) // 41m ago (>1800s stale)
        )

        // 1. All pinned providers in diagnostic failure with stale reading:
        // Header must show actual age (41m ago), NOT "expired".
        // Footer must show "no current reading", NOT "reading expired".
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .unavailable(.providerNotRunning)),
            .antigravity: ProviderState(lastGood: staleSnapshot, status: .unavailable(.providerNotRunning))
        ])

        let providers = statusItem.popoverProviders()
        let agProvider = try XCTUnwrap(providers.first { $0.provider == .antigravity })
        XCTAssertEqual(agProvider.headerAgeText, "Last successful read 41m ago", "Header must report last successful read, never 'expired' when in diagnostic failure")
        XCTAssertEqual(statusItem.footerUpdatedText(), "no current reading", "Footer must report 'no current reading', never 'reading expired' when in diagnostic failure")

        // 2. Fresh live Claude + stale unavailable Antigravity:
        // Footer reports Claude's fresh update age.
        let freshClaudeReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "claude.five-hour"),
                    pool: try! QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 25.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
        let freshClaudeSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: freshClaudeReading,
            source: try! SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-120) // 2m ago
        )

        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: freshClaudeSnapshot, status: .live),
            .antigravity: ProviderState(lastGood: staleSnapshot, status: .unavailable(.providerNotRunning))
        ])

        let providersMixed = statusItem.popoverProviders()
        let agProviderMixed = try XCTUnwrap(providersMixed.first { $0.provider == .antigravity })
        XCTAssertEqual(agProviderMixed.headerAgeText, "Last successful read 41m ago")
        XCTAssertEqual(statusItem.footerUpdatedText(), "updated 2m ago", "Footer must report live provider's age rather than 'reading expired'")

        // 3. Failed provider with stale lastGood:
        // Header must show actual age, footer "no current reading"
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .idle),
            .antigravity: ProviderState(lastGood: staleSnapshot, status: .failed("Socket dropped"))
        ])
        let providersFailed = statusItem.popoverProviders()
        let agProviderFailed = try XCTUnwrap(providersFailed.first { $0.provider == .antigravity })
        XCTAssertEqual(agProviderFailed.headerAgeText, "Last successful read 41m ago", "Header must report actual age when status is .failed")
        XCTAssertEqual(statusItem.footerUpdatedText(), "no current reading", "Footer must report 'no current reading' when failed provider has stale lastGood")
    }

    func testDiagnosticProviderWithEligibleSnapshotReportsTruthfulAgeInFooterAloneAndBesideLive() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)

        let eligibleReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "antigravity.gemini-5h"),
                    pool: try! QuotaPool(validating: "gemini"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 10.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )

        // 1. Eligible diagnostic snapshot alone (Claude has no snapshot):
        // Footer must report the truthful age of the eligible data ("updated 5m ago"), NOT "no current reading".
        let agEligibleSnapshot5m = ProviderSnapshot(
            provider: .antigravity,
            reading: eligibleReading,
            source: try! SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            readAt: now.addingTimeInterval(-300) // 5m ago (eligible)
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .idle),
            .antigravity: ProviderState(lastGood: agEligibleSnapshot5m, status: .unavailable(.providerNotRunning))
        ])

        let providersAlone = statusItem.popoverProviders()
        let agProviderAlone = try XCTUnwrap(providersAlone.first { $0.provider == .antigravity })
        XCTAssertTrue(agProviderAlone.eligibleWindows.isEmpty, "Eligible windows must be withdrawn at terminal failure")
        XCTAssertEqual(agProviderAlone.headerAgeText, "Last successful read 5m ago", "Header must report last successful read")
        XCTAssertEqual(
            statusItem.footerUpdatedText(),
            "updated 5m ago",
            "Footer must report truthful age of eligible data for diagnostic provider, not 'no current reading'"
        )

        // 2. Eligible diagnostic snapshot beside live provider:
        // Claude is live (2m ago), Antigravity is unavailable with eligible snapshot (8m ago).
        // Footer must report the oldest eligible displayed reading ("updated 8m ago").
        let claudeReading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try! WindowID(validating: "claude.five-hour"),
                    pool: try! QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try! Percentage(used: 25.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
        let claudeSnapshot2m = ProviderSnapshot(
            provider: .claude,
            reading: claudeReading,
            source: try! SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-120) // 2m ago
        )
        let agEligibleSnapshot8m = ProviderSnapshot(
            provider: .antigravity,
            reading: eligibleReading,
            source: try! SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            readAt: now.addingTimeInterval(-480) // 8m ago
        )

        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claudeSnapshot2m, status: .live),
            .antigravity: ProviderState(lastGood: agEligibleSnapshot8m, status: .unavailable(.providerNotRunning))
        ])

        XCTAssertEqual(
            statusItem.footerUpdatedText(),
            "updated 8m ago",
            "Footer must report the oldest eligible reading among displayed pinned data"
        )
    }

    // Reboot: the app launches before Wi-Fi is up, every read fails with -1009 and the
    // provider lands on a 300s backoff. The network coming back must break that backoff
    // rather than leaving a stale menu until the user clicks Refresh.
    func testNetworkRestoredRefreshesProviderStuckInBackoff() async throws {
        let now = Date()
        let backedOff = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: now.addingTimeInterval(300),
            notBefore: nil,
            lastAttempt: now.addingTimeInterval(-4),
            consecutiveFailures: 1
        )
        let (coordinator, registry, realClock, reader) = try makeRealClockCoordinator(
            initialState: backedOff
        )
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: realClock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        // Scheduled polling stays denied — that is the bug being fixed, not a side effect.
        await statusItem.performScheduledPoll()
        XCTAssertEqual(reader.readCount, 0, "Backoff must still suppress an ordinary scheduled poll")

        statusItem.refreshAfterConnectivityGap()
        for _ in 0..<100 where reader.readCount == 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(reader.readCount, 1, "Network coming back must trigger a read despite the backoff deadline")
    }

    // Wake takes the two-shot too. Mark's MacBook was closed half a day; on the lid opening the
    // single wake refresh went out before Wi-Fi was routable, failed, and the row stayed grey
    // until he clicked Refresh (2026-09-06). NWPathMonitor does not cover it — the path reports
    // .satisfied on wake without ever reporting .unsatisfied, so there is no transition to fire on.
    func testWakeNotificationRetriesAfterTheMinimumIntervalFloor() async throws {
        let (coordinator, registry, realClock, reader) = try makeRealClockCoordinator(
            minimumInterval: 1
        )
        let notificationCenter = NotificationCenter()
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: realClock,
            notificationCenter: notificationCenter,
            createStatusItem: false,
            startTimer: false
        )

        for _ in 0..<100 where reader.readCount == 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(reader.readCount, 1, "Init kicks off the first read")

        // Posting immediately means the first wake attempt lands inside the floor and is denied —
        // the case a single-shot wake refresh loses. Only the delayed second attempt can read.
        notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        for _ in 0..<150 where reader.readCount < 2 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(reader.readCount, 2, "Wake must retry once the floor clears, not give up after one denied attempt")

        _ = statusItem
    }

    func testCodexWeeklyOnlyDoesNotInventSessionRow() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let codexPool = QuotaPoolInfo(
            pool: try QuotaPool(validating: "codex.subscription"),
            displayName: "Codex subscription"
        )
        let weeklyWin = UsageWindow(
            id: try WindowID(validating: "codex.secondary"),
            pool: try QuotaPool(validating: "codex.subscription"),
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 43.0),
            resetsAt: now.addingTimeInterval(86400 * 5)
        )

        // 1. Direct helper verification: showsInactiveSessionWhenAbsent == false produces no inactiveSession row
        let codexRows = CoordinatorStatusItem.makeDisplayRows(
            windows: [weeklyWin],
            pools: [codexPool],
            showsInactiveSessionWhenAbsent: false,
            now: now
        )
        XCTAssertEqual(codexRows.count, 1)
        guard case .active(let win) = codexRows[0] else {
            return XCTFail("Expected only active window row, got \(codexRows[0])")
        }
        XCTAssertEqual(win.id.rawValue, "codex.secondary")

        // 2. Default (Claude/Antigravity) policy: showsInactiveSessionWhenAbsent == true DOES produce inactiveSession row
        let defaultRows = CoordinatorStatusItem.makeDisplayRows(
            windows: [weeklyWin],
            pools: [codexPool],
            showsInactiveSessionWhenAbsent: true,
            now: now
        )
        XCTAssertEqual(defaultRows.count, 2)
        guard case .inactiveSession = defaultRows[0] else {
            return XCTFail("Expected first row to be inactiveSession under default policy, got \(defaultRows[0])")
        }

        // 3. Provider descriptor integration: CodexUsageReader.defaultDescriptor declares showsInactiveSessionWhenAbsent == false
        XCTAssertFalse(CodexUsageReader.defaultDescriptor.presentation.showsInactiveSessionWhenAbsent)
    }

    func testSyntheticProviderWithAbsentSessionPolicyFalsePropagatesThroughDescriptorModelRowsAndPreservesGaugeHeadlineSplit() throws {
        let now = Date(timeIntervalSince1970: 1_788_699_604)
        let syntheticProvider = try ProviderID(validating: "synthetic.vendor")
        let presentation = ProviderPresentation(
            displayName: "Synthetic Vendor",
            compactLabel: "SYN",
            accessibilityName: "Synthetic Vendor",
            corePool: nil,
            showsInactiveSessionWhenAbsent: false
        )
        let desc = try ReaderDescriptor(
            provider: syntheticProvider,
            presentation: presentation,
            source: try SourceID(validating: "synthetic.usage"),
            sourceDisplayName: "Synthetic Usage Source",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )
        let pool = QuotaPoolInfo(
            pool: try QuotaPool(validating: "synthetic.primary"),
            displayName: "Synthetic Primary Pool"
        )
        let weeklyWin = UsageWindow(
            id: try WindowID(validating: "synthetic.weekly"),
            pool: try QuotaPool(validating: "synthetic.primary"),
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 43.0),
            resetsAt: now.addingTimeInterval(86400 * 5)
        )
        let reading = ProviderReading(windows: [weeklyWin], pools: [pool])
        let reader = StatusCountingFakeReader(descriptor: desc, reading: reading)
        let registry = try ProviderRegistry(readers: [reader], pinned: [syntheticProvider])

        let snapshot = ProviderSnapshot(
            provider: syntheticProvider,
            reading: reading,
            source: desc.source,
            sourceDisplayName: desc.sourceDisplayName,
            readAt: now
        )
        let state = ProviderState(lastGood: snapshot, status: .live)
        let states = [syntheticProvider: state]

        // 1. CoordinatorStatusItem descriptor -> PopoverProviderViewModel -> rows propagation
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: TestWallClock(now),
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: TestWallClock(now),
            createStatusItem: false,
            startTimer: false
        )
        statusItem.updateUI(states: states)

        let viewModels = statusItem.popoverProviders()
        XCTAssertEqual(viewModels.count, 1)
        let vm = viewModels[0]
        XCTAssertEqual(vm.provider, syntheticProvider)
        XCTAssertEqual(vm.displayName, "Synthetic Vendor")
        // Descriptor -> model: showsInactiveSessionWhenAbsent must propagate the false policy
        XCTAssertFalse(vm.showsInactiveSessionWhenAbsent)

        // Model -> rows: makeDisplayRows must emit only active row, zero inactiveSession rows
        let rows = CoordinatorStatusItem.makeDisplayRows(
            windows: vm.eligibleWindows,
            pools: vm.pools,
            showsInactiveSessionWhenAbsent: vm.showsInactiveSessionWhenAbsent,
            now: now
        )
        XCTAssertEqual(rows.count, 1)
        guard case .active(let win) = rows[0] else {
            return XCTFail("Expected only active window row, got \(rows[0])")
        }
        XCTAssertEqual(win.id.rawValue, "synthetic.weekly")
        XCTAssertEqual(win.period, .weekly)
        XCTAssertEqual(win.used.used, 43.0)

        // 2. Real-weekly domain headline in MenuBarModel.headline:
        // MenuBarModel.headline independently considers all real eligible periods (including weekly)
        let headline = MenuBarModel.headline(states: states, registry: registry, now: now)
        XCTAssertNotNil(headline)
        XCTAssertEqual(headline?.provider, syntheticProvider)
        XCTAssertEqual(headline?.compactLabel, "SYN")
        XCTAssertEqual(headline?.value.used, 43.0, "Domain headline must reflect the real weekly usage")
        XCTAssertEqual(headline?.resetsAt, weeklyWin.resetsAt)
    }

    // MARK: - WP0–2 Native Field Notes & Observer Wiring Tests

    func testProductionObserverWiringDeliversStateUpdatesToUI() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)

        let expectation = expectation(description: "onDidUpdateUI called upon observation stream delivery")
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        // Register hook before starting observation to guarantee no race
        statusItem.onDidUpdateUI = { states in
            if states[.claude]?.status == .live {
                expectation.fulfill()
            }
        }

        // Start observation stream
        statusItem.startObserving()

        // Trigger a refresh through coordinator to emit state into stream
        await coordinator.refresh(.claude, intent: .userInitiated)

        await fulfillment(of: [expectation], timeout: 5.0)

        // Teardown: cancel observation
        await statusItem.stopObserving()
        XCTAssertFalse(statusItem.popoverProviders()[0].eligibleWindows.isEmpty)
    }

    func testAllProviderIterationOrdersPinnedThenUnpinnedWithSectionBoundaryAtPinnedCount() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)

        let claudeDesc = try ReaderDescriptor(
            provider: .claude,
            presentation: ProviderPresentation(displayName: "Claude", compactLabel: "CL", accessibilityName: "Claude", corePool: ClaudeUsageDecoder.subscriptionPoolID),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )
        let agyDesc = try ReaderDescriptor(
            provider: .antigravity,
            presentation: ProviderPresentation(displayName: "Antigravity", compactLabel: "AGY", accessibilityName: "Antigravity", corePool: try! QuotaPool(validating: "gemini")),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            cost: .free,
            pollInterval: 120,
            minimumInterval: 5
        )
        let codexDesc = try ReaderDescriptor(
            provider: .codex,
            presentation: ProviderPresentation(displayName: "Codex", compactLabel: "CDX", accessibilityName: "Codex", corePool: CodexUsageDecoder.subscriptionPoolID),
            source: try SourceID(validating: "codex.oauth.usage"),
            sourceDisplayName: "Codex OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )

        let claudeReader = StatusCountingFakeReader(descriptor: claudeDesc, reading: try ProviderReading(windows: [], pools: []))
        let agyReader = StatusCountingFakeReader(descriptor: agyDesc, reading: try ProviderReading(windows: [], pools: []))
        let codexReader = StatusCountingFakeReader(descriptor: codexDesc, reading: try ProviderReading(windows: [], pools: []))

        // Scenario A: Pinned subset [.claude], unpinned Antigravity and Codex
        let registryA = try ProviderRegistry(readers: [claudeReader, agyReader, codexReader], pinned: [.claude])
        let coordinatorA = try UsageCoordinator(
            registry: registryA,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )
        let statusItemA = CoordinatorStatusItem(
            coordinator: coordinatorA,
            registry: registryA,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let providersA = statusItemA.popoverProviders()
        XCTAssertEqual(providersA.count, 3)
        guard providersA.count == 3 else { return XCTFail("Expected 3 providers in Scenario A, got \(providersA.count)") }
        XCTAssertEqual(providersA[0].provider, ProviderID.claude, "Pinned provider must come first")
        // Unpinned sorted by rawValue: antigravity ("antigravity") then codex ("codex")
        XCTAssertEqual(providersA[1].provider, ProviderID.antigravity)
        XCTAssertEqual(providersA[2].provider, ProviderID.codex)
        XCTAssertEqual(registryA.pinned.count, 1, "Section boundary occurs at pinned.count = 1")

        // Scenario B: Pinned empty [], all unpinned sorted by rawValue
        let registryB = try ProviderRegistry(readers: [claudeReader, agyReader, codexReader], pinned: [])
        let coordinatorB = try UsageCoordinator(
            registry: registryB,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )
        let statusItemB = CoordinatorStatusItem(
            coordinator: coordinatorB,
            registry: registryB,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let providersB = statusItemB.popoverProviders()
        XCTAssertEqual(providersB.count, 3)
        guard providersB.count == 3 else { return XCTFail("Expected 3 providers in Scenario B, got \(providersB.count)") }
        XCTAssertEqual(providersB[0].provider, ProviderID.antigravity)
        XCTAssertEqual(providersB[1].provider, ProviderID.claude)
        XCTAssertEqual(providersB[2].provider, ProviderID.codex)
        XCTAssertEqual(registryB.pinned.count, 0, "No boundary rendered when pinned.count = 0")
    }

    func testTransientExpansionStateSurvivesPopoverToggleAndPrunesOnSnapshotReplacement() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)
        let (coordinator, registry, _, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let poolSub = try QuotaPool(validating: "claude.subscription")
        let poolExtra = try QuotaPool(validating: "claude.extra")

        // 1. Initially unexpanded
        XCTAssertFalse(statusItem.isPoolExpanded(provider: .claude, pool: poolExtra))
        XCTAssertFalse(statusItem.isResetTimesExpanded(provider: .claude))

        // 2. Toggle expansion in model
        statusItem.togglePoolExpanded(provider: .claude, pool: poolExtra)
        statusItem.toggleResetTimesExpanded(provider: .claude)
        XCTAssertTrue(statusItem.isPoolExpanded(provider: .claude, pool: poolExtra))
        XCTAssertTrue(statusItem.isResetTimesExpanded(provider: .claude))

        // 3. Expansion survives togglePopover (which reconstructs hosting.rootView)
        statusItem.togglePopover()
        XCTAssertTrue(statusItem.isPoolExpanded(provider: .claude, pool: poolExtra))
        XCTAssertTrue(statusItem.isResetTimesExpanded(provider: .claude))

        // 4. Snapshot with both pools keeps both expanded
        let winSub = try UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: poolSub,
            period: .session,
            displayLabel: "Session",
            used: Percentage(used: 20),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let winExtra = try UsageWindow(
            id: try WindowID(validating: "claude.extra.window"),
            pool: poolExtra,
            period: .weekly,
            displayLabel: "Weekly",
            used: Percentage(used: 80),
            resetsAt: now.addingTimeInterval(86400),
            semantics: .fixedBoundary
        )
        let snap1 = try ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(
                windows: [winSub, winExtra],
                pools: [
                    QuotaPoolInfo(pool: poolSub, displayName: "Subscription"),
                    QuotaPoolInfo(pool: poolExtra, displayName: "Extra")
                ]
            ),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now
        )
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snap1, status: .live)])
        XCTAssertTrue(statusItem.isPoolExpanded(provider: .claude, pool: poolExtra), "Expanded pool present in accepted snapshot remains expanded")

        // 5. Window expiration alone does NOT prune expandedPools
        clock.advance(by: 100_000) // All windows now expired relative to clock
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snap1, status: .live)])
        XCTAssertTrue(statusItem.isPoolExpanded(provider: .claude, pool: poolExtra), "Expiry alone must NOT prune expandedPools")

        // 6. Replacement snapshot omitting poolExtra prunes it
        let snap2 = try ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(
                windows: [winSub],
                pools: [QuotaPoolInfo(pool: poolSub, displayName: "Subscription")]
            ),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: clock.now
        )
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snap2, status: .live)])
        XCTAssertFalse(statusItem.isPoolExpanded(provider: .claude, pool: poolExtra), "Pool departed from accepted snapshot must be pruned")
    }

    func testMakeDisplayRowsDoesNotConvertExpiredSessionToInactiveSession() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let pool = try QuotaPool(validating: "claude.subscription")

        let expiredSessionWin = try UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: Percentage(used: 50),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )

        // Case A: Session window was NEVER in the snapshot -> showsInactive emits .inactiveSession
        let rowsA = CoordinatorStatusItem.makeDisplayRows(
            windows: [],
            pools: [QuotaPoolInfo(pool: pool, displayName: "Claude subscription")],
            showsInactiveSessionWhenAbsent: true,
            acceptedSnapshotWindows: [],
            now: now
        )
        XCTAssertTrue(rowsA.isEmpty, "A pool absent from the accepted windows cannot create an inactive core row")
        let weekly = UsageWindow(id: try WindowID(validating: "claude.week"), pool: pool,
                                 period: .weekly, displayLabel: "7d", used: try Percentage(used: 0),
                                 resetsAt: now.addingTimeInterval(86400))
        let presentRows = CoordinatorStatusItem.makeDisplayRows(
            windows: [weekly],
            pools: [QuotaPoolInfo(pool: pool, displayName: "Claude")],
            acceptedSnapshotWindows: [weekly],
            now: now
        )
        XCTAssertEqual(presentRows.count, 2)
        guard case .inactiveSession = presentRows[0] else { return XCTFail("Accepted weekly-only Claude pool must retain inactive session semantics") }

        // Case B: Session window was in the accepted snapshot with a future reset time (unreset, resetsAt > now)
        // but omitted from eligible windows by the caller -> must NOT convert to .inactiveSession nor emit .resetting!
        let rowsB = CoordinatorStatusItem.makeDisplayRows(
            windows: [], // eligible windows is empty
            pools: [QuotaPoolInfo(pool: pool, displayName: "Claude subscription")],
            showsInactiveSessionWhenAbsent: true,
            acceptedSnapshotWindows: [expiredSessionWin], // was present in snapshot with future reset
            now: now
        )
        XCTAssertEqual(rowsB.count, 0, "Unreset session window in accepted snapshot must NOT be converted to inactiveSession or resetting")
    }

    func testWhollyIneligibleSnapshotShowsReadingExpiredAndWithdrawnDetails() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)
        let (coordinator, registry, _, _, _, _) = try makeCoordinator(now: now)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let pool = try QuotaPool(validating: "claude.subscription")
        let readAt = now.addingTimeInterval(-2400) // 40m ago (expired under 1800s TTL)
        let expiredWin = try UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: Percentage(used: 50),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let snap = try ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(
                windows: [expiredWin],
                pools: [QuotaPoolInfo(pool: pool, displayName: "Subscription")]
            ),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: readAt
        )

        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snap, status: .live)])

        let providers = statusItem.popoverProviders()
        XCTAssertEqual(providers.count, 1)
        let p = providers[0]

        // Truthful age reports last successful read
        XCTAssertEqual(p.headerAgeText, "Last successful read 40m ago")

        // Status block indicates reading expired
        XCTAssertNotNil(p.statusBlock)
        XCTAssertEqual(p.statusBlock?.title, "Reading expired")
        XCTAssertEqual(p.statusBlock?.detail, "The cached usage reading has expired.")

        // Numbers and detail disclosures are withdrawn
        XCTAssertTrue(p.coreWindows.isEmpty, "Core windows must be withdrawn on expired reading")
        XCTAssertTrue(p.secondaryPools.isEmpty, "Secondary pools must be withdrawn on expired reading")
        XCTAssertTrue(p.resetItems.isEmpty, "Reset items must be withdrawn on expired reading")
    }

    func testDisplayedPercentagePreservesSeverityBoundary() throws {
        // Whole numbers, rounded down so a label never claims more than is left (Mark, 10 Oct 2026), with the
        // boundary and tiny-nonzero guards. 27.758353999999997 is Antigravity's live week on 10 Oct 2026.
        for (raw, label, severity) in [
            (0.0, "100% left", nil),
            (0.00000000000001, "<100% left", nil),
            (0.0000000001, "99% left", nil),
            (0.0000001, "99% left", nil),
            (0.04, "99% left", nil),
            (0.06, "99% left", nil),
            (27.758353999999997, "72% left", nil),
            (59.5, ">40% left", nil),
            (59.99, ">40% left", nil),
            (60.0, "40% left", "Getting low"),
            (84.5, ">15% left", "Getting low"),
            (84.99, ">15% left", "Getting low"),
            (85.0, "15% left", "Low"),
            (99.5, "<1% left", "Low"),
            (99.6, "<1% left", "Low"),
            (99.99, "<1% left", "Low"),
            (100.0, "0% left", "Exhausted"),
            // Genuine values a hair from a whole number, on both sides (Sol, plan review F1): none may round up.
            (57.9999999, "42% left", nil),
            (58.0000001, "41% left", nil),
            (60.0000001, "39% left", "Getting low"),
            (85.0000001, "14% left", "Low"),
            (99.0000001, "<1% left", "Low"),
            (99.00000049, "<1% left", "Low"),
            // Closer still, inside the 1e-9 margin an earlier version used (Sol, code review R1).
            (58.0000000005, "41% left", nil),
            (60.0000000005, "39% left", "Getting low"),
            (85.0000000005, "14% left", "Low"),
            (99.0000000005, "<1% left", "Low")
        ] {
            XCTAssertEqual(CoordinatorStatusItem.formatRemainingPercentage(try Percentage(used: raw)), label)
            XCTAssertEqual(UsageColorBand.severityBadgeText(for: raw), severity)
        }

        // The same, arriving as remaining fractions through the real conversion.
        for (fraction, label) in [
            (0.009999999, "<1% left"), (0.419999999, "41% left"),
            (0.009999999995, "<1% left"), (0.419999999995, "41% left")
        ] {
            XCTAssertEqual(
                CoordinatorStatusItem.formatRemainingPercentage(try PercentageConversion.usedFromRemainingFraction(fraction)),
                label
            )
        }

        // Regression for all remaining fractions k/100 for k=0...100 through real PercentageConversion.usedFromRemainingFraction
        for k in 0...100 {
            let remFraction = Double(k) / 100.0
            let percentage = try PercentageConversion.usedFromRemainingFraction(remFraction)
            let expectedLabel = "\(k)% left"
            XCTAssertEqual(
                CoordinatorStatusItem.formatRemainingPercentage(percentage),
                expectedLabel,
                "Remaining fraction \(remFraction) (k=\(k)) must format to integer percentage label without binary noise"
            )
        }
    }

    func testPopoverAttributesSnapshotResponderAndConciseReset() throws {
        let (_, model) = RenderProbe.makeCodexMultipleLimitsPopover()
        let previous = try XCTUnwrap(model.currentStates[.codex]?.lastGood)
        let snapshot = ProviderSnapshot(provider: .codex,
            reading: ProviderReading(windows: previous.windows, pools: previous.pools),
            source: previous.source, sourceDisplayName: "Actual responding source", readAt: previous.readAt)
        model.updateUI(states: [.codex: ProviderState(lastGood: snapshot, status: .live)])
        let provider = try XCTUnwrap(model.popoverProviders().first { $0.provider == .codex })
        XCTAssertEqual(provider.sourceDisplayName, "Actual responding source")
        XCTAssertNil(provider.subtitle, "Source attribution belongs in details")
        let window = try XCTUnwrap(provider.eligibleWindows.first)
        let reset = CoordinatorStatusItem.formatConciseReset(window: window, now: try XCTUnwrap(window.resetsAt).addingTimeInterval(-3660))
        XCTAssertEqual(reset, "Resets in 1h 1m")
    }

    // Item 4 (Mark, 10 Oct 2026): under a day away the line counts down and hover gives the clock; a day or more away
    // the line gives the day and time and hover gives the countdown.
    func testResetLineCountsDownUnderADayAndShowsDayAndTimeBeyond() throws {
        let brisbane = try XCTUnwrap(TimeZone(identifier: "Australia/Brisbane"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = brisbane
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-10T08:20:00Z"))  // Sat 18:20 Brisbane
        let pool = try QuotaPool(validating: "codex.subscription")
        func window(_ resetsAt: Date, _ semantics: WindowSemantics = .fixedBoundary) throws -> UsageWindow {
            UsageWindow(
                id: try WindowID(validating: "codex.weekly"),
                pool: pool,
                period: .weekly,
                displayLabel: "7d",
                used: try Percentage(used: 54.0),
                resetsAt: resetsAt,
                semantics: semantics
            )
        }
        func line(_ window: UsageWindow) -> [String?]? {
            CoordinatorStatusItem.resetLine(window: window, now: now, calendar: cal, timeZone: brisbane).map { [$0.text, $0.help] }
        }

        XCTAssertEqual(line(try window(now.addingTimeInterval(59 * 60))), ["Resets in 59m", "Resets 19:19"])
        XCTAssertEqual(line(try window(now.addingTimeInterval(86_400 - 60))), ["Resets in 23h 59m", "Resets Sun 18:19"])
        XCTAssertEqual(line(try window(now.addingTimeInterval(86_400))), ["Resets Sun 18:20", "Resets in 1 day"])
        // Codex's live week on 10 Oct: "Resets in 3 days" hid that it resets on Wednesday afternoon.
        let codexWeek = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-14T04:16:19Z"))
        XCTAssertEqual(line(try window(codexWeek)), ["Resets Wed 14:16", "Resets in 3 days"])
        XCTAssertEqual(line(try window(now.addingTimeInterval(7 * 86_400))), ["Resets 17 Oct 18:20", "Resets in 7 days"])
        XCTAssertEqual(
            line(try window(now.addingTimeInterval(7 * 86_400), .idleRolling)),
            ["No usage reported; window rolls while idle", nil]
        )
        XCTAssertNil(line(try window(now.addingTimeInterval(7 * 86_400), .unknown)))
    }

    func testFormatResetClock() throws {
        let brisbane = try XCTUnwrap(TimeZone(identifier: "Australia/Brisbane"))
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc

        let pool = try QuotaPool(validating: "claude.default")
        let winId = try WindowID(validating: "claude.session")

        var baseComp = DateComponents()
        baseComp.year = 2026
        baseComp.month = 9
        baseComp.day = 22
        baseComp.hour = 1
        baseComp.minute = 0
        baseComp.second = 0
        baseComp.timeZone = brisbane
        let now = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: baseComp))

        // 1. Same display day (Tue 21:00 Brisbane) -> "Resets 21:00"
        var sameDayComp = DateComponents()
        sameDayComp.year = 2026
        sameDayComp.month = 9
        sameDayComp.day = 22
        sameDayComp.hour = 21
        sameDayComp.minute = 0
        sameDayComp.second = 0
        sameDayComp.timeZone = brisbane
        let sameDayReset = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: sameDayComp))
        let winSameDay = UsageWindow(
            id: winId,
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: sameDayReset,
            semantics: .fixedBoundary
        )
        XCTAssertEqual(
            CoordinatorStatusItem.formatResetClock(window: winSameDay, now: now, calendar: cal, timeZone: brisbane),
            "Resets 21:00"
        )

        // 2. Next day (Wed 07:00 Brisbane) -> "Resets Wed 07:00"
        var nextDayComp = DateComponents()
        nextDayComp.year = 2026
        nextDayComp.month = 9
        nextDayComp.day = 23
        nextDayComp.hour = 7
        nextDayComp.minute = 0
        nextDayComp.second = 0
        nextDayComp.timeZone = brisbane
        let nextDayReset = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: nextDayComp))
        let winNextDay = UsageWindow(
            id: winId,
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: nextDayReset,
            semantics: .fixedBoundary
        )
        XCTAssertEqual(
            CoordinatorStatusItem.formatResetClock(window: winNextDay, now: now, calendar: cal, timeZone: brisbane),
            "Resets Wed 07:00"
        )

        // 3. Exactly six days (Mon 28 Sep 2026 07:00 Brisbane) -> "Resets Mon 07:00"
        var sixDaysComp = DateComponents()
        sixDaysComp.year = 2026
        sixDaysComp.month = 9
        sixDaysComp.day = 28
        sixDaysComp.hour = 7
        sixDaysComp.minute = 0
        sixDaysComp.second = 0
        sixDaysComp.timeZone = brisbane
        let sixDaysReset = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: sixDaysComp))
        let winSixDays = UsageWindow(
            id: winId,
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: sixDaysReset,
            semantics: .fixedBoundary
        )
        XCTAssertEqual(
            CoordinatorStatusItem.formatResetClock(window: winSixDays, now: now, calendar: cal, timeZone: brisbane),
            "Resets Mon 07:00"
        )

        // 4. Exactly seven days (Tue 29 Sep 2026 07:00 Brisbane) -> "Resets 29 Sep 07:00"
        var sevenDaysComp = DateComponents()
        sevenDaysComp.year = 2026
        sevenDaysComp.month = 9
        sevenDaysComp.day = 29
        sevenDaysComp.hour = 7
        sevenDaysComp.minute = 0
        sevenDaysComp.second = 0
        sevenDaysComp.timeZone = brisbane
        let sevenDaysReset = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: sevenDaysComp))
        let winSevenDays = UsageWindow(
            id: winId,
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: sevenDaysReset,
            semantics: .fixedBoundary
        )
        XCTAssertEqual(
            CoordinatorStatusItem.formatResetClock(window: winSevenDays, now: now, calendar: cal, timeZone: brisbane),
            "Resets 29 Sep 07:00"
        )

        // 5. Prior display day (Mon 21 Sep 2026 07:00 Brisbane) -> "Resets 21 Sep 07:00"
        var priorDayComp = DateComponents()
        priorDayComp.year = 2026
        priorDayComp.month = 9
        priorDayComp.day = 21
        priorDayComp.hour = 7
        priorDayComp.minute = 0
        priorDayComp.second = 0
        priorDayComp.timeZone = brisbane
        let priorDayReset = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: priorDayComp))
        let winPriorDay = UsageWindow(
            id: winId,
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: priorDayReset,
            semantics: .fixedBoundary
        )
        XCTAssertEqual(
            CoordinatorStatusItem.formatResetClock(window: winPriorDay, now: now, calendar: cal, timeZone: brisbane),
            "Resets 21 Sep 07:00"
        )

        // 6. Adversarial pair 1: different UTC days (Mon 23:30 vs Tue 00:30 UTC), but both Tuesday in Brisbane
        var adv1NowComp = DateComponents()
        adv1NowComp.year = 2026
        adv1NowComp.month = 9
        adv1NowComp.day = 21
        adv1NowComp.hour = 23
        adv1NowComp.minute = 30
        adv1NowComp.second = 0
        adv1NowComp.timeZone = utc
        let adv1Now = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: adv1NowComp))

        var adv1ResetComp = DateComponents()
        adv1ResetComp.year = 2026
        adv1ResetComp.month = 9
        adv1ResetComp.day = 22
        adv1ResetComp.hour = 0
        adv1ResetComp.minute = 30
        adv1ResetComp.second = 0
        adv1ResetComp.timeZone = utc
        let adv1Reset = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: adv1ResetComp))
        let winAdv1 = UsageWindow(
            id: winId,
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: adv1Reset,
            semantics: .fixedBoundary
        )
        XCTAssertEqual(
            CoordinatorStatusItem.formatResetClock(window: winAdv1, now: adv1Now, calendar: cal, timeZone: brisbane),
            "Resets 10:30"
        )

        // 7. Adversarial pair 2: same UTC day (Mon 13:30 vs Mon 14:30 UTC), but different Brisbane days (Mon 23:30 vs Tue 00:30)
        var adv2NowComp = DateComponents()
        adv2NowComp.year = 2026
        adv2NowComp.month = 9
        adv2NowComp.day = 21
        adv2NowComp.hour = 13
        adv2NowComp.minute = 30
        adv2NowComp.second = 0
        adv2NowComp.timeZone = utc
        let adv2Now = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: adv2NowComp))

        var adv2ResetComp = DateComponents()
        adv2ResetComp.year = 2026
        adv2ResetComp.month = 9
        adv2ResetComp.day = 21
        adv2ResetComp.hour = 14
        adv2ResetComp.minute = 30
        adv2ResetComp.second = 0
        adv2ResetComp.timeZone = utc
        let adv2Reset = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: adv2ResetComp))
        let winAdv2 = UsageWindow(
            id: winId,
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: adv2Reset,
            semantics: .fixedBoundary
        )
        XCTAssertEqual(
            CoordinatorStatusItem.formatResetClock(window: winAdv2, now: adv2Now, calendar: cal, timeZone: brisbane),
            "Resets Tue 00:30"
        )

        // 8. Semantics: .idleRolling -> nil
        let winRolling = UsageWindow(
            id: winId,
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: sameDayReset,
            semantics: .idleRolling
        )
        XCTAssertNil(CoordinatorStatusItem.formatResetClock(window: winRolling, now: now, calendar: cal, timeZone: brisbane))

        // 9. Semantics: .unknown -> nil
        let winUnknown = UsageWindow(
            id: winId,
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: sameDayReset,
            semantics: .unknown
        )
        XCTAssertNil(CoordinatorStatusItem.formatResetClock(window: winUnknown, now: now, calendar: cal, timeZone: brisbane))
    }

    // VoiceOver read "<1% left" with "<" as a symbol (Fable P3-3, 10 Oct 2026). The screen keeps the short form; the
    // spoken label says "less than" or "more than", as the freshness line already does.
    func testSpokenPercentSaysLessThanAndMoreThan() {
        let cell = SingleProviderPopoverView.quotaCellAccessibilityLabel(
            providerName: "Claude", poolName: "Fable", periodName: "Weekly", valueText: "<1% left",
            badgeText: "Low", resetText: nil, resetHelp: nil, headerAgeText: nil
        )
        XCTAssertEqual(cell, "Claude, Fable, Weekly, less than 1% left, Low")
        XCTAssertEqual(SingleProviderPopoverView.spokenPercentText(">40% left"), "more than 40% left")
        XCTAssertEqual(SingleProviderPopoverView.spokenPercentText("<100% left"), "less than 100% left")
        XCTAssertEqual(SingleProviderPopoverView.spokenPercentText("83% left"), "83% left")

        XCTAssertEqual(
            SingleProviderPopoverView.foldedPoolAccessibilityLabel(poolName: "Fable", valueText: "<1% left", badge: "Low", isExpanded: false),
            "Fable, less than 1% left, Low, collapsed"
        )
        XCTAssertEqual(
            SingleProviderPopoverView.foldedPoolAccessibilityLabel(poolName: "Fable", valueText: "<1% left", badge: nil, isExpanded: true),
            "Fable, expanded"
        )
        XCTAssertEqual(
            SingleProviderPopoverView.foldedPoolAccessibilityLabel(poolName: "Fable", valueText: nil, badge: nil, isExpanded: false),
            "Fable, collapsed"
        )
    }

    func testQuotaCellAccessibilityLabelComposition() throws {
        let label1 = SingleProviderPopoverView.quotaCellAccessibilityLabel(
            providerName: "Claude",
            poolName: "Default",
            periodName: "5-hour session",
            valueText: "83% left",
            badgeText: nil,
            resetText: "Resets in 59m",
            resetHelp: "Resets 21:00",
            headerAgeText: "Updated less than 1m ago"
        )
        XCTAssertEqual(
            label1,
            "Claude, Default, 5-hour session, 83% left, Resets in 59m, Resets 21:00, Updated less than 1m ago"
        )

        let label2 = SingleProviderPopoverView.quotaCellAccessibilityLabel(
            providerName: "Claude",
            poolName: "Default",
            periodName: "5-hour session",
            valueText: "10% left",
            badgeText: "Low",
            resetText: "Resets in 12m",
            resetHelp: "Resets 19:00",
            headerAgeText: "Updated 2m ago"
        )
        XCTAssertEqual(
            label2,
            "Claude, Default, 5-hour session, 10% left, Low, Resets in 12m, Resets 19:00, Updated 2m ago"
        )

        let label3 = SingleProviderPopoverView.quotaCellAccessibilityLabel(
            providerName: "Antigravity",
            poolName: "Default",
            periodName: "5-hour session",
            valueText: "100% left",
            badgeText: nil,
            resetText: "No usage reported; window rolls while idle",
            resetHelp: nil,
            headerAgeText: "Updated 1m ago"
        )
        XCTAssertEqual(
            label3,
            "Antigravity, Default, 5-hour session, 100% left, No usage reported; window rolls while idle, Updated 1m ago"
        )

        let label4 = SingleProviderPopoverView.quotaCellAccessibilityLabel(
            providerName: "Codex",
            poolName: "Default",
            periodName: "5-hour session",
            valueText: "50% left",
            badgeText: nil,
            resetText: nil,
            resetHelp: nil,
            headerAgeText: "Updated 1m ago"
        )
        XCTAssertEqual(
            label4,
            "Codex, Default, 5-hour session, 50% left, Updated 1m ago"
        )
    }

    /// The header the card actually shows for a failed read under a minute old. Until 7 Oct 2026 this branch kept
    /// `formatRelativeAge`'s capital ("Last successful read Less than 1m ago", Mark's Wi-Fi-off screenshot), so the
    /// case-sensitive `abbreviateFreshness` never fired on it; `testAbbreviateFreshness` below feeds hand-written
    /// strings and could not see that. This test feeds it the production string.
    func testFailedReadUnderAMinuteOldHeaderIsLowercaseAndAbbreviates() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)
        let reading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "claude.five-hour"),
                    pool: try QuotaPool(validating: "claude.subscription"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 42.0),
                    resetsAt: now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-30)
        )
        // A transport failure straight after a success: Claude keeps lastGood (`UsageCoordinator.swift:270-271`).
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: snapshot, status: .failed("Network request failed: offline (-1009)"))
        ])

        let header = try XCTUnwrap(statusItem.popoverProviders().first { $0.provider == .claude }?.headerAgeText)
        XCTAssertEqual(header, "Last successful read less than 1m ago")
        XCTAssertEqual(CoordinatorStatusItem.abbreviateFreshness(header), "Last successful read <1m ago")
    }

    func testAbbreviateFreshness() throws {
        XCTAssertEqual(
            CoordinatorStatusItem.abbreviateFreshness("Updated less than 1m ago"),
            "Updated <1m ago"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.abbreviateFreshness("Last successful read less than 1m ago"),
            "Last successful read <1m ago"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.abbreviateFreshness("Updated 5m ago"),
            "Updated 5m ago"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.abbreviateFreshness("Updated just now"),
            "Updated just now"
        )
    }


    func testRetainedSnapshotWithdrawsAllQuotaDetailsAcrossAllTerminalStatuses() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)
        let (coordinator, registry, _, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let pool = try QuotaPool(validating: "claude.subscription")
        let win = try UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: Percentage(used: 35),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let extraPool = try QuotaPool(validating: "claude.extra")
        let extraWin = try UsageWindow(
            id: try WindowID(validating: "claude.extra.window"),
            pool: extraPool,
            period: .session,
            displayLabel: "Extra Window",
            used: Percentage(used: 10),
            resetsAt: now.addingTimeInterval(7200),
            semantics: .fixedBoundary
        )
        let snapshot = try ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(
                windows: [win, extraWin],
                pools: [
                    QuotaPoolInfo(pool: pool, displayName: "Claude Subscription"),
                    QuotaPoolInfo(pool: extraPool, displayName: "Claude Extra")
                ]
            ),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: now.addingTimeInterval(-120) // 2m ago (well within TTL)
        )

        // Positive control: when .live, core, secondary, resetItems, and eligibleWindows are all nonempty
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: .live)])
        let liveProviders = statusItem.popoverProviders()
        XCTAssertEqual(liveProviders.count, 1, "Positive control: must have 1 provider")
        let liveProvider = try XCTUnwrap(liveProviders.first)
        XCTAssertFalse(liveProvider.coreWindows.isEmpty, "Positive control: coreWindows must be nonempty")
        XCTAssertFalse(liveProvider.secondaryPools.isEmpty, "Positive control: secondaryPools must be nonempty")
        XCTAssertFalse(liveProvider.resetItems.isEmpty, "Positive control: resetItems must be nonempty")
        XCTAssertFalse(liveProvider.eligibleWindows.isEmpty, "Positive control: eligibleWindows must be nonempty")

        let terminalStatuses: [(ProviderStatus, String)] = [
            (.unavailable(.credentialMissing), "unavailable"),
            (.authenticationRequired(remedy: "Sign in with Claude Code"), "authenticationRequired"),
            (.rateLimited(until: now.addingTimeInterval(60)), "rateLimited"),
            (.failed("Connection failed"), "failed")
        ]

        for (status, name) in terminalStatuses {
            statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: status)])
            let providers = statusItem.popoverProviders()
            XCTAssertEqual(providers.count, 1, "Status \(name): must have 1 provider")
            guard let provider = providers.first else { continue }

            XCTAssertNotNil(provider.statusBlock, "Status \(name): must present status block")
            XCTAssertTrue(provider.headerAgeText?.hasPrefix("Last successful read") == true, "Status \(name): headerAgeText '\(provider.headerAgeText ?? "nil")' must report last successful read")
            XCTAssertTrue(provider.coreWindows.isEmpty, "Status \(name): coreWindows must be withdrawn on terminal failure")
            XCTAssertTrue(provider.secondaryPools.isEmpty, "Status \(name): secondaryPools must be withdrawn on terminal failure")
            XCTAssertTrue(provider.resetItems.isEmpty, "Status \(name): resetItems must be withdrawn on terminal failure")
            XCTAssertTrue(provider.eligibleWindows.isEmpty, "Status \(name): eligibleWindows must be withdrawn on terminal failure")
        }
    }

    // Mark's decision 21 Sep 2026: quota left rather than used throughout;
    // secondary pool badges reflect remaining status (warning -> "Getting low", danger -> "Low")
    // and provide collapsedBand for view styling without string matching.
    func testSecondaryPoolCollapsedBandAndBadgeMatchWarningAndDanger() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)

        let agCorePool = try QuotaPool(validating: "gemini")
        let agSecPool = try QuotaPool(validating: "3p")
        let agPools = [
            QuotaPoolInfo(pool: agCorePool, displayName: "Gemini Models"),
            QuotaPoolInfo(pool: agSecPool, displayName: "Claude and GPT models")
        ]

        // Branch 1 (recognized core): Warning case: 70% used -> warning band and "Getting low" badge
        let warningReading = ProviderReading(
            windows: [
                UsageWindow(id: try WindowID(validating: "antigravity.gemini-5h"), pool: agCorePool, period: .session, displayLabel: "5h", used: try Percentage(used: 20), resetsAt: now.addingTimeInterval(3600)),
                UsageWindow(id: try WindowID(validating: "antigravity.3p-5h"), pool: agSecPool, period: .session, displayLabel: "5h", used: try Percentage(used: 70), resetsAt: now.addingTimeInterval(3600))
            ],
            pools: agPools
        )
        let warningSnapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: warningReading,
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity",
            readAt: now.addingTimeInterval(-60)
        )

        // Branch 2 (unrecognized core): Danger case: 90% used -> danger band and "Low" badge
        let claudeSecPool = try QuotaPool(validating: "custom.pool")
        let claudePools = [QuotaPoolInfo(pool: claudeSecPool, displayName: "Custom Pool")]
        let dangerReading = ProviderReading(
            windows: [
                UsageWindow(id: try WindowID(validating: "custom.window"), pool: claudeSecPool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 90), resetsAt: now.addingTimeInterval(86400))
            ],
            pools: claudePools
        )
        let dangerSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: dangerReading,
            source: try SourceID(validating: "claude.keychain.claude-code"),
            sourceDisplayName: "Claude",
            readAt: now.addingTimeInterval(-60)
        )

        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: warningSnapshot, status: .live),
            .claude: ProviderState(lastGood: dangerSnapshot, status: .live)
        ])

        let providers = statusItem.popoverProviders()
        let agProvider = try XCTUnwrap(providers.first { $0.provider == .antigravity })
        let warningSec = try XCTUnwrap(agProvider.secondaryPools.first)
        XCTAssertEqual(warningSec.collapsedBand, UsageColorBand.warning)
        XCTAssertEqual(warningSec.collapsedBadge, "Getting low")

        let claudeProvider = try XCTUnwrap(providers.first { $0.provider == .claude })
        let dangerSec = try XCTUnwrap(claudeProvider.secondaryPools.first)
        XCTAssertEqual(dangerSec.collapsedBand, UsageColorBand.danger)
        XCTAssertEqual(dangerSec.collapsedBadge, "Low")
    }

    // MARK: - Step 3b: Setup Claude Desktop Tests (Tests 7–13)

    private func makeCoordinatorWithSource(
        sourceID: String,
        setup: (any ClaudeDesktopSetupRunning)? = nil,
        now: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) throws -> (CoordinatorStatusItem, StatusCountingFakeReader) {
        let clock = TestWallClock(now)
        let sleeper = TestSleeper()
        let desc = try ReaderDescriptor(
            provider: .claude,
            presentation: claudePresentation,
            source: try SourceID(validating: sourceID),
            sourceDisplayName: sourceID == "claude.desktop.usage" ? "Claude Desktop" : "Claude OAuth",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )
        let reading = try ProviderReading(windows: [], pools: [])
        let reader = StatusCountingFakeReader(descriptor: desc, reading: reading)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: RecordingDiagnostics()
        )
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            claudeDesktopSetup: setup,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        return (statusItem, reader)
    }

    // Test 7: runClaudeDesktopSetup() with .accessible under a Desktop registry
    func testRunClaudeDesktopSetupAccessibleUnderDesktopRegistryRefreshes() async throws {
        let fakeSetup = FakeDesktopSetup(outcome: .accessible)
        let (statusItem, reader) = try makeCoordinatorWithSource(
            sourceID: "claude.desktop.usage",
            setup: fakeSetup
        )
        XCTAssertEqual(reader.readCount, 0)
        XCTAssertTrue(statusItem.canRunClaudeDesktopSetup)

        await statusItem.runClaudeDesktopSetup()

        let setupCallCount = await fakeSetup.callCount
        XCTAssertEqual(setupCallCount, 1)
        XCTAssertEqual(
            statusItem.claudeDesktopSetupResultText,
            "Access check passed. If you chose Allow rather than Always Allow, silent reads will fail; run setup again and choose Always Allow."
        )
        XCTAssertEqual(reader.readCount, 1)
    }

    // Test 8: runClaudeDesktopSetup() with .accessible under a CLI registry
    func testRunClaudeDesktopSetupAccessibleUnderCLIRegistryDoesNotRefresh() async throws {
        let fakeSetup = FakeDesktopSetup(outcome: .accessible)
        let (statusItem, reader) = try makeCoordinatorWithSource(
            sourceID: "claude.oauth.usage",
            setup: fakeSetup
        )
        XCTAssertEqual(reader.readCount, 0)
        XCTAssertTrue(statusItem.canRunClaudeDesktopSetup)

        await statusItem.runClaudeDesktopSetup()

        let setupCallCount = await fakeSetup.callCount
        XCTAssertEqual(setupCallCount, 1)
        XCTAssertEqual(
            statusItem.claudeDesktopSetupResultText,
            "Access check passed. If you chose Allow rather than Always Allow, run setup again once Claude Desktop is active."
        )
        XCTAssertEqual(reader.readCount, 0)
    }

    // Test 9: runClaudeDesktopSetup() with .declined under Desktop registry
    func testRunClaudeDesktopSetupDeclinedUnderDesktopRegistryDoesNotRefresh() async throws {
        let fakeSetup = FakeDesktopSetup(outcome: .declined)
        let (statusItem, reader) = try makeCoordinatorWithSource(
            sourceID: "claude.desktop.usage",
            setup: fakeSetup
        )
        XCTAssertEqual(reader.readCount, 0)

        await statusItem.runClaudeDesktopSetup()

        let setupCallCount = await fakeSetup.callCount
        XCTAssertEqual(setupCallCount, 1)
        XCTAssertEqual(
            statusItem.claudeDesktopSetupResultText,
            "Access was denied in the dialog"
        )
        XCTAssertEqual(reader.readCount, 0)
    }

    // Test 10: claudeDesktopSetupResultText distinctness and claudeDesktopSetupFailureText tokens
    func testClaudeDesktopSetupResultTextAndFailureTextDistinctness() {
        let outcomes = ClaudeDesktopSetupOutcome.allCases
        XCTAssertEqual(outcomes.count, 10)

        let resultTextsDesktop = Set(outcomes.map { CoordinatorStatusItem.claudeDesktopSetupResultText($0, desktopLoaded: true) })
        XCTAssertEqual(resultTextsDesktop.count, 10)

        let resultTextsCLI = Set(outcomes.map { CoordinatorStatusItem.claudeDesktopSetupResultText($0, desktopLoaded: false) })
        XCTAssertEqual(resultTextsCLI.count, 10)

        let failure1: ReadFailure = .unavailable(.providerBinaryMissing)
        let token2 = "claude_desktop_helper_identity_outer_invalid"
        let failure2: ReadFailure = .unavailable(.providerSpawnFailed(token2))
        let token3 = "claude_desktop_helper_runner_timed_out_clean"
        let failure3: ReadFailure = .transport(token3)
        let token4 = "claude_desktop_helper_runner_output_drain_timed_out_child_running"
        let failure4: ReadFailure = .transport(token4)

        let text1 = CoordinatorStatusItem.claudeDesktopSetupFailureText(failure1)
        let text2 = CoordinatorStatusItem.claudeDesktopSetupFailureText(failure2)
        let text3 = CoordinatorStatusItem.claudeDesktopSetupFailureText(failure3)
        let text4 = CoordinatorStatusItem.claudeDesktopSetupFailureText(failure4)

        let failureTexts = Set([text1, text2, text3, text4])
        XCTAssertEqual(failureTexts.count, 4)

        XCTAssertTrue(text1.contains("missing from this build"))
        XCTAssertTrue(text2.contains(token2))
        XCTAssertTrue(text3.contains(token3))
        XCTAssertTrue(text4.contains(token4))
    }

    // Test 11: claudeDesktopSetup: nil -> canRunClaudeDesktopSetup == false, runClaudeDesktopSetup() returns without running
    func testRunClaudeDesktopSetupNilSetupCannotRun() async throws {
        let (statusItem, reader) = try makeCoordinatorWithSource(
            sourceID: "claude.desktop.usage",
            setup: nil
        )
        XCTAssertFalse(statusItem.canRunClaudeDesktopSetup)
        XCTAssertNil(statusItem.claudeDesktopSetupResultText)

        await statusItem.runClaudeDesktopSetup()

        XCTAssertFalse(statusItem.isClaudeDesktopSetupRunning)
        XCTAssertNil(statusItem.claudeDesktopSetupResultText)
        XCTAssertEqual(reader.readCount, 0)
    }

    // Test 12: Re-entrancy guard
    func testRunClaudeDesktopSetupReentrancyGuard() async throws {
        let suspendingSetup = SuspendingFakeDesktopSetup()
        let (statusItem, _) = try makeCoordinatorWithSource(
            sourceID: "claude.desktop.usage",
            setup: suspendingSetup
        )

        let expectation = expectation(description: "setup started")
        await suspendingSetup.setOnStarted {
            expectation.fulfill()
        }

        let task1 = Task { @MainActor in
            await statusItem.runClaudeDesktopSetup()
        }

        await fulfillment(of: [expectation], timeout: 2.0)
        XCTAssertTrue(statusItem.isClaudeDesktopSetupRunning)

        // Second call while first is still running: must be a no-op
        await statusItem.runClaudeDesktopSetup()
        let midCallCount = await suspendingSetup.callCount
        XCTAssertEqual(midCallCount, 1)
        XCTAssertTrue(statusItem.isClaudeDesktopSetupRunning)

        // Release first call
        await suspendingSetup.resume(with: .accessible)
        await task1.value

        XCTAssertFalse(statusItem.isClaudeDesktopSetupRunning)
        let finalCallCount = await suspendingSetup.callCount
        XCTAssertEqual(finalCallCount, 1)
    }

    // Test 13: The updated Desktop .authorizationNeededNotAsked hint string, verbatim; CLI strings unchanged
    func testClaudeDesktopAuthorizationNeededNotAskedHintVerbatim() {
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .authorizationNeededNotAsked, claudeSource: .desktop),
            "Use Set up Claude Desktop in Settings → Providers → Claude. Keychain access for Claude Desktop is not authorised."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .authorizationNeededNotAsked, claudeSource: .cli),
            "Refresh. Keychain access is not authorised."
        )
        XCTAssertEqual(
            CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .authorizationNeededNotAsked, claudeSource: nil),
            "Refresh. Keychain access is not authorised."
        )
    }

    func testNotificationOrderingAndSynchronousTransitions() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let sleepState = SystemSleepState()
        let notificationCenter = NotificationCenter()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: notificationCenter,
            systemSleepState: sleepState,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        _ = statusItem

        XCTAssertTrue(sleepState.automaticReadsAllowed)

        // Post willSleep: transition is synchronous and immediate
        notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(sleepState.automaticReadsAllowed, "willSleep transition must be synchronous and immediate")

        // Post didWake: transition is synchronous and immediate, preceding recovery
        notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(sleepState.automaticReadsAllowed, "didWake transition must be synchronous and immediate, preceding recovery")
    }

    func testWillSleepObserverLifetimeWithSystemSleepState() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let sleepState = SystemSleepState()
        let notificationCenter = RecordingNotificationCenter()

        var registeredTokens: [NSObjectProtocol] = []
        do {
            let statusItem = CoordinatorStatusItem(
                coordinator: coordinator,
                registry: registry,
                clock: clock,
                notificationCenter: notificationCenter,
                systemSleepState: sleepState,
                createStatusItem: false,
                startTimer: false,
                startObservation: false
            )
            // With systemSleepState != nil: wake + willSleep + appearance = 3 tokens
            XCTAssertEqual(notificationCenter.registeredTokens.count, 3, "Must register wake, willSleep, and appearance observers")
            registeredTokens = notificationCenter.registeredTokens
            _ = statusItem
        }

        // statusItem is deallocated here. All 3 tokens must be removed.
        XCTAssertEqual(notificationCenter.removedTokens.count, 3, "Must call removeObserver for all three tokens on deinit")
        for token in registeredTokens {
            XCTAssertTrue(notificationCenter.removedTokens.contains(where: { ($0 as? NSObjectProtocol) === token }), "Each registered token must be removed on deinit")
        }
    }

    func testOverdueDeadlineWithSleepingStateMaintainsNormalCadenceAndRestoresOnWake() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let sleepState = SystemSleepState()
        let notificationCenter = NotificationCenter()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: notificationCenter,
            systemSleepState: sleepState,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.scheduleTimer(after: 300)

        // Set overdue deadline (10 seconds ago)
        let overdueState = ProviderState(
            lastGood: nil,
            status: .failed("Transient error"),
            nextAttemptAt: clock.now.addingTimeInterval(-10.0),
            consecutiveFailures: 1
        )

        // 1. While awake: clamps overdue deadline to 0.5s and updateUI re-arms at 0.5s
        statusItem.updateUI(states: [.claude: overdueState])
        let awakeDelay = statusItem.nextTimerDelay(at: clock.now)
        XCTAssertEqual(awakeDelay, 0.5, accuracy: 1e-6, "Awake status item must clamp overdue deadline to 0.5s")
        XCTAssertEqual(statusItem.scheduledDelays, [300.0, 0.5], "Awake updateUI must re-arm overdue timer at 0.5s")

        // 2. Put to sleep: must return 300s cadence and not schedule 0.5s repeat
        notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(sleepState.automaticReadsAllowed)

        let sleepingDelay = statusItem.nextTimerDelay(at: clock.now)
        XCTAssertEqual(sleepingDelay, 300.0, accuracy: 1e-6, "Sleeping status item must return 300s cadence despite overdue deadline")

        statusItem.updateUI(states: [.claude: overdueState])
        XCTAssertEqual(statusItem.scheduledDelays, [300.0, 0.5], "updateUI while sleeping must not schedule repeat timer")

        await statusItem.performTimerTick()
        XCTAssertEqual(statusItem.scheduledDelays.last, 300.0, "performTimerTick while sleeping must reschedule at 300s, not spin at 0.5s")

        // 3. Nil-state fixture preserves existing timing (0.5s)
        let nilNotificationCenter = NotificationCenter()
        let nilStateStatusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: nilNotificationCenter,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        nilStateStatusItem.updateUI(states: [.claude: overdueState])
        let nilStateDelay = nilStateStatusItem.nextTimerDelay(at: clock.now)
        XCTAssertEqual(nilStateDelay, 0.5, accuracy: 1e-6, "Nil sleep state fixture must preserve 0.5s overdue clamp")

        // 4. Wake restores existing deadline behavior (0.5s)
        notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(sleepState.automaticReadsAllowed)

        let restoredDelay = statusItem.nextTimerDelay(at: clock.now)
        XCTAssertEqual(restoredDelay, 0.5, accuracy: 1e-6, "Wake must restore 0.5s overdue deadline clamp")
        statusItem.updateUI(states: [.claude: overdueState])
        XCTAssertEqual(statusItem.scheduledDelays.last, 0.5, "Wake updateUI must restore 0.5s re-arming")
    }

    func testScreenSleepAndWakeNotificationsDoNotAffectSystemSleepState() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let sleepState = SystemSleepState()
        let notificationCenter = NotificationCenter()

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: notificationCenter,
            systemSleepState: sleepState,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        _ = statusItem

        XCTAssertTrue(sleepState.automaticReadsAllowed)

        // Awake screen sleep does not pause automatic reads
        notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertTrue(sleepState.automaticReadsAllowed, "Screen sleep notification must not pause automatic reads while system is awake")

        // System will-sleep pauses automatic reads
        notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(sleepState.automaticReadsAllowed, "willSleep notification must pause automatic reads")

        // Sleeping screen wake does not clear sleeping state
        notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertFalse(sleepState.automaticReadsAllowed, "Screen wake notification must not clear sleeping state while system is asleep")

        // Full system wake restores automatic reads
        notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(sleepState.automaticReadsAllowed, "didWake notification must restore automatic reads")
    }

    // MARK: - WP3 Quota Finch Native Field Notes Tests

    @MainActor
    func testAppearancePreferencePersistenceRoundTrip() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let userDefaults = scratch.defaults

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: userDefaults,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        XCTAssertEqual(statusItem.savedAppearance, .system)

        statusItem.selectAppearance(.light)
        XCTAssertEqual(statusItem.savedAppearance, .light)
        XCTAssertEqual(userDefaults.string(forKey: "settings.appearance"), "light")
        XCTAssertEqual(statusItem.resolvedAppearance?.name, NSAppearance.Name.aqua)

        statusItem.selectAppearance(.dark)
        XCTAssertEqual(statusItem.savedAppearance, .dark)
        XCTAssertEqual(userDefaults.string(forKey: "settings.appearance"), "dark")
        XCTAssertEqual(statusItem.resolvedAppearance?.name, NSAppearance.Name.darkAqua)

        statusItem.selectAppearance(.system)
        XCTAssertEqual(statusItem.savedAppearance, .system)
        XCTAssertEqual(userDefaults.string(forKey: "settings.appearance"), "system")
        XCTAssertNil(statusItem.resolvedAppearance)
    }

    @MainActor
    func testAppearancePreferenceUnknownFallback() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let userDefaults = scratch.defaults

        userDefaults.set("corrupted-mode", forKey: "settings.appearance")

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: userDefaults,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        XCTAssertEqual(statusItem.savedAppearance, .system, "Corrupted appearance preference must fall back to .system")
        XCTAssertNil(statusItem.resolvedAppearance)
    }

    @MainActor
    func testAppearancePreferenceNilDefaultsInMemoryOnly() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            userDefaults: nil,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        XCTAssertEqual(statusItem.savedAppearance, .system)
        statusItem.selectAppearance(.dark)
        XCTAssertEqual(statusItem.savedAppearance, .dark)
        XCTAssertEqual(statusItem.resolvedAppearance?.name, NSAppearance.Name.darkAqua)
    }

    @MainActor
    func testAboutQuotaFinchDeduplication() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.aboutWindowController?.close()
        }

        XCTAssertNil(statusItem.aboutWindowController)
        statusItem.showAbout()
        let firstWindowController = statusItem.aboutWindowController
        XCTAssertNotNil(firstWindowController)
        XCTAssertTrue(firstWindowController?.isWindowLoaded == true)

        // Second invocation must reuse the existing window controller
        statusItem.showAbout()
        XCTAssertTrue(statusItem.aboutWindowController === firstWindowController, "Repeated showAbout must reuse the existing window controller")
    }

    /// Plan 2026-12-12-about-window.md, Task 2 (Codex plan review P2). With the Acknowledgements sheet attached, the
    /// Command-W route (`performClose`) leaves About open with its sheet: AppKit refuses the close. After Done it closes,
    /// and About reopens on the same controller with no sheet, where one press attaches one.
    @MainActor
    func testAboutWithSheetOpenStaysOpenUntilDone() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer { statusItem.aboutWindowController?.close() }
        func settle(_ condition: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(2)
            while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
            return condition()
        }

        statusItem.showAbout()
        let controller = try XCTUnwrap(statusItem.aboutWindowController)
        let window = try XCTUnwrap(controller.window)
        controller.acknowledgementsButton.performClick(nil)
        XCTAssertTrue(settle { window.attachedSheet != nil }, "the sheet must attach before the close")

        window.performClose(nil)
        XCTAssertFalse(settle { !window.isVisible }, "About must not close while its sheet is attached")
        XCTAssertNotNil(window.attachedSheet)

        try XCTUnwrap(controller.doneButton).performClick(nil)
        XCTAssertTrue(settle { window.attachedSheet == nil })
        window.performClose(nil)
        XCTAssertTrue(settle { !window.isVisible })

        statusItem.showAbout()
        XCTAssertTrue(statusItem.aboutWindowController === controller)
        XCTAssertTrue(settle { window.isVisible })
        XCTAssertNil(window.attachedSheet)
        controller.acknowledgementsButton.performClick(nil)
        XCTAssertTrue(settle { window.attachedSheet != nil })
        XCTAssertEqual(window.sheets.count, 1)
    }

    @MainActor
    func testAboutWindowClosesWithCommandW() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.aboutWindowController?.close()
        }

        // 1. Build status item and show About window
        statusItem.showAbout()
        let window = try XCTUnwrap(statusItem.aboutWindowController?.window)
        XCTAssertTrue(window.isVisible)

        // 2. Build ⌘W key event
        let cmdWEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "w",
                charactersIgnoringModifiers: "w",
                isARepeat: false,
                keyCode: 13
            )
        )

        // 3. Assert window.performKeyEquivalent(with:) returns true and window closes
        XCTAssertTrue(window.performKeyEquivalent(with: cmdWEvent))
        XCTAssertFalse(window.isVisible)

        // 4. Negative controls on fresh showAbout()
        // Control A: plain 'w' without modifier returns false and leaves window visible
        statusItem.showAbout()
        XCTAssertTrue(window.isVisible)
        let plainWEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "w",
                charactersIgnoringModifiers: "w",
                isARepeat: false,
                keyCode: 13
            )
        )
        XCTAssertFalse(window.performKeyEquivalent(with: plainWEvent))
        XCTAssertTrue(window.isVisible)

        // Control B: ⌘k returns false and leaves window visible
        statusItem.showAbout()
        XCTAssertTrue(window.isVisible)
        let cmdKEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "k",
                charactersIgnoringModifiers: "k",
                isARepeat: false,
                keyCode: 40
            )
        )
        XCTAssertFalse(window.performKeyEquivalent(with: cmdKEvent))
        XCTAssertTrue(window.isVisible)

        // 5. Positive case: ⌘W with caps lock enabled
        statusItem.showAbout()
        XCTAssertTrue(window.isVisible)
        let cmdCapsLockWEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .capsLock],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "W",
                charactersIgnoringModifiers: "W",
                isARepeat: false,
                keyCode: 13
            )
        )
        XCTAssertTrue(window.performKeyEquivalent(with: cmdCapsLockWEvent))
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testAboutWindowMovesToActiveSpace() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.aboutWindowController?.close()
        }

        statusItem.showAbout()
        let window = try XCTUnwrap(statusItem.aboutWindowController?.window)
        XCTAssertEqual(window.collectionBehavior, [.moveToActiveSpace])
    }

    @MainActor
    func testNoActiveSessionWordingEmittedForInactiveSession() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let subPool = try QuotaPool(validating: "claude.subscription")
        let row = CoordinatorStatusItem.DisplayRow.inactiveSession(pool: subPool)
        guard case .inactiveSession = row else {
            return XCTFail("Expected inactiveSession row")
        }
        let weeklyWin = UsageWindow(
            id: try WindowID(validating: "claude.seven-day"),
            pool: subPool,
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 50.0),
            resetsAt: now.addingTimeInterval(86400 * 3)
        )
        let rows = CoordinatorStatusItem.makeDisplayRows(
            windows: [weeklyWin],
            pools: [QuotaPoolInfo(pool: subPool, displayName: "Claude subscription")],
            showsInactiveSessionWhenAbsent: true,
            now: now
        )
        XCTAssertEqual(rows.count, 2)
        guard case .inactiveSession(let pool) = rows[0] else {
            return XCTFail("Expected first row to be inactiveSession")
        }
        XCTAssertEqual(pool, subPool)
        // Constant definition is pinned; visible rendering in popover is verified by construction and RenderProbe PNGs
        XCTAssertEqual(SingleProviderPopoverView.inactiveSessionTitle, "No active session")
    }

    @MainActor
    func testExpansionTogglesAreIdempotentPerCall() throws {
        // Model-level expansion toggle contract; native SwiftUI Button action dispatch is verified via native probe
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let pool = try QuotaPool(validating: "test.pool")
        XCTAssertFalse(statusItem.isPoolExpanded(provider: .claude, pool: pool))
        statusItem.togglePoolExpanded(provider: .claude, pool: pool)
        XCTAssertTrue(statusItem.isPoolExpanded(provider: .claude, pool: pool))
        statusItem.togglePoolExpanded(provider: .claude, pool: pool)
        XCTAssertFalse(statusItem.isPoolExpanded(provider: .claude, pool: pool))

        XCTAssertFalse(statusItem.isResetTimesExpanded(provider: .claude))
        statusItem.toggleResetTimesExpanded(provider: .claude)
        XCTAssertTrue(statusItem.isResetTimesExpanded(provider: .claude))
        statusItem.toggleResetTimesExpanded(provider: .claude)
        XCTAssertFalse(statusItem.isResetTimesExpanded(provider: .claude))
    }

    @MainActor
    func testStatusItemFinchImageIsTemplate() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        guard let image = statusItem.currentBarImage else {
            return XCTFail("Expected non-nil bar image")
        }
        XCTAssertTrue(image.isTemplate, "Status item finch image must have isTemplate = true")
        XCTAssertEqual(image.size.width, 18.0)
        XCTAssertEqual(image.size.height, 18.0)
    }

    @MainActor
    func testStatusItemInjectedQuitAction() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        var quitInvoked = false
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false,
            quit: { quitInvoked = true }
        )

        XCTAssertFalse(quitInvoked)
        statusItem.quitAction()
        XCTAssertTrue(quitInvoked, "Injected quit callback must be invoked by quitAction()")
    }

    func testRemainingParts() throws {
        let p71 = try Percentage(used: 71.0)
        let parts71 = CoordinatorStatusItem.remainingParts(p71)
        XCTAssertEqual(parts71.number, "29%")
        XCTAssertEqual(parts71.suffix, "left")

        let p0 = try Percentage(used: 0.0)
        let parts0 = CoordinatorStatusItem.remainingParts(p0)
        XCTAssertEqual(parts0.number, "100%")
        XCTAssertEqual(parts0.suffix, "left")

        let p99_6 = try Percentage(used: 99.6)
        let expectedFormatted = CoordinatorStatusItem.formatRemainingPercentage(p99_6)
        let expectedParts = expectedFormatted.components(separatedBy: " ")
        let parts99_6 = CoordinatorStatusItem.remainingParts(p99_6)
        XCTAssertEqual(parts99_6.number, expectedParts.dropLast().joined(separator: " "))
        XCTAssertEqual(parts99_6.suffix, expectedParts.last)

        let p0_04 = try Percentage(used: 0.04)
        let parts0_04 = CoordinatorStatusItem.remainingParts(p0_04)
        XCTAssertEqual(parts0_04.number, "99%")
        XCTAssertEqual(parts0_04.suffix, "left")

        let pTiny = try Percentage(used: 0.00000000000001)
        let partsTiny = CoordinatorStatusItem.remainingParts(pTiny)
        XCTAssertEqual(partsTiny.number, "<100%")
        XCTAssertEqual(partsTiny.suffix, "left")

        let p84_99 = try Percentage(used: 84.99)
        let parts84_99 = CoordinatorStatusItem.remainingParts(p84_99)
        XCTAssertEqual(parts84_99.number, ">15%")
        XCTAssertEqual(parts84_99.suffix, "left")
    }

    func testFormatConciseResetDays() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let pool = try QuotaPool(validating: "claude.default")

        func makeWindow(minutesOut: Int) throws -> UsageWindow {
            UsageWindow(
                id: try WindowID(validating: "claude.win.\(minutesOut)"),
                pool: pool,
                period: .weekly,
                displayLabel: "Week",
                used: try Percentage(used: 50.0),
                resetsAt: now.addingTimeInterval(Double(minutesOut) * 60.0),
                semantics: .fixedBoundary
            )
        }

        let win1440 = try makeWindow(minutesOut: 1440)
        XCTAssertEqual(CoordinatorStatusItem.formatConciseReset(window: win1440, now: now), "Resets in 1 day")

        let win1500 = try makeWindow(minutesOut: 1500)
        XCTAssertEqual(CoordinatorStatusItem.formatConciseReset(window: win1500, now: now), "Resets in 1 day")

        let win5760 = try makeWindow(minutesOut: 5760)
        XCTAssertEqual(CoordinatorStatusItem.formatConciseReset(window: win5760, now: now), "Resets in 4 days")

        let win1439 = try makeWindow(minutesOut: 1439)
        XCTAssertEqual(CoordinatorStatusItem.formatConciseReset(window: win1439, now: now), "Resets in 23h 59m")
    }

    func testCoreSlots() throws {
        let pool = try QuotaPool(validating: "claude.default")
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let sessionWin = UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: try Percentage(used: 20.0),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let weekWin = UsageWindow(
            id: try WindowID(validating: "claude.week"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 50.0),
            resetsAt: now.addingTimeInterval(86400 * 3),
            semantics: .fixedBoundary
        )
        let extraWin = UsageWindow(
            id: try WindowID(validating: "claude.extra"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week Extra",
            used: try Percentage(used: 10.0),
            resetsAt: now.addingTimeInterval(86400 * 4),
            semantics: .fixedBoundary
        )

        let rowSession = CoordinatorStatusItem.DisplayRow.active(sessionWin)
        let rowWeek = CoordinatorStatusItem.DisplayRow.active(weekWin)
        let rowExtra = CoordinatorStatusItem.DisplayRow.active(extraWin)
        let rowInactive = CoordinatorStatusItem.DisplayRow.inactiveSession(pool: pool)

        // 1. session + week -> (row s, row w, [])
        let c1 = CoordinatorStatusItem.coreSlots(rows: [rowSession, rowWeek], sessionReported: true)
        XCTAssertEqual(c1.session, .row(rowSession))
        XCTAssertEqual(c1.week, .row(rowWeek))
        XCTAssertEqual(c1.rest, [])

        // 2. inactive + week -> (row inactive, row w, [])
        let c2 = CoordinatorStatusItem.coreSlots(rows: [rowInactive, rowWeek], sessionReported: true)
        XCTAssertEqual(c2.session, .row(rowInactive))
        XCTAssertEqual(c2.week, .row(rowWeek))
        XCTAssertEqual(c2.rest, [])

        // 3. week only, reported -> (blank, row w, [])
        let c3 = CoordinatorStatusItem.coreSlots(rows: [rowWeek], sessionReported: true)
        XCTAssertEqual(c3.session, .blank)
        XCTAssertEqual(c3.week, .row(rowWeek))
        XCTAssertEqual(c3.rest, [])

        // 4. week only, not reported -> (notReported, row w, [])
        let c4 = CoordinatorStatusItem.coreSlots(rows: [rowWeek], sessionReported: false)
        XCTAssertEqual(c4.session, .notReported)
        XCTAssertEqual(c4.week, .row(rowWeek))
        XCTAssertEqual(c4.rest, [])

        // 5. session only -> (row s, blank, [])
        let c5 = CoordinatorStatusItem.coreSlots(rows: [rowSession], sessionReported: true)
        XCTAssertEqual(c5.session, .row(rowSession))
        XCTAssertEqual(c5.week, .blank)
        XCTAssertEqual(c5.rest, [])

        // 6. reversed input order -> session first, week second
        let c6 = CoordinatorStatusItem.coreSlots(rows: [rowWeek, rowSession], sessionReported: true)
        XCTAssertEqual(c6.session, .row(rowSession))
        XCTAssertEqual(c6.week, .row(rowWeek))
        XCTAssertEqual(c6.rest, [])

        // 7. extra row landing in rest
        let c7 = CoordinatorStatusItem.coreSlots(rows: [rowSession, rowWeek, rowExtra], sessionReported: true)
        XCTAssertEqual(c7.session, .row(rowSession))
        XCTAssertEqual(c7.week, .row(rowWeek))
        XCTAssertEqual(c7.rest, [rowExtra])

        // 8. empty rows with sessionReported false or true -> two blanks
        let c8False = CoordinatorStatusItem.coreSlots(rows: [], sessionReported: false)
        XCTAssertEqual(c8False.session, .blank)
        XCTAssertEqual(c8False.week, .blank)
        XCTAssertEqual(c8False.rest, [])

        let c8True = CoordinatorStatusItem.coreSlots(rows: [], sessionReported: true)
        XCTAssertEqual(c8True.session, .blank)
        XCTAssertEqual(c8True.week, .blank)
        XCTAssertEqual(c8True.rest, [])

        // 9. Projection check: provider with coreWindows == [] and eligible secondary windows
        // produces two blanks from coreSlots, showing no core placeholder and no Details note
        let (secStatusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)
        let sec3pPool = try QuotaPool(validating: "3p")
        let sec3pWin = UsageWindow(
            id: try WindowID(validating: "antigravity.3p-session"),
            pool: sec3pPool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 20),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let secSnapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: ProviderReading(windows: [sec3pWin], pools: [QuotaPoolInfo(pool: sec3pPool, displayName: "3P")]),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity",
            readAt: now.addingTimeInterval(-60)
        )
        secStatusItem.updateUI(states: [.antigravity: ProviderState(lastGood: secSnapshot, status: .live)])
        let agyProviders = secStatusItem.popoverProviders()
        let agyVM = try XCTUnwrap(agyProviders.first { $0.provider == .antigravity })
        XCTAssertNil(agyVM.statusBlock, "Eligible secondary window must not yield a status block")
        XCTAssertNil(agyVM.subtitle, "No Gemini rows, so no Gemini label")
        XCTAssertTrue(agyVM.coreWindows.isEmpty, "Provider with only secondary windows must have empty coreWindows")
        XCTAssertFalse(agyVM.secondaryPools.isEmpty, "Provider with only secondary windows must have secondaryPools")
        let projectedSlots = CoordinatorStatusItem.coreSlots(rows: agyVM.coreWindows, sessionReported: agyVM.coreSessionReported)
        XCTAssertEqual(projectedSlots.session, CoordinatorStatusItem.CoreSlot.blank, "Empty coreWindows must yield blank session slot (no placeholder)")
        XCTAssertEqual(projectedSlots.week, CoordinatorStatusItem.CoreSlot.blank, "Empty coreWindows must yield blank week slot")
        XCTAssertNotEqual(projectedSlots.session, CoordinatorStatusItem.CoreSlot.notReported, "Must not manufacture notReported claim")
    }

    // MARK: - Pass 4 Tests (T1 - T3)

    func testStatusRowItems() throws {
        let pool = try QuotaPool(validating: "claude.default")
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let sessionNormal = UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: try Percentage(used: 20.0),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let sessionWarning = UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: try Percentage(used: 65.0),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let sessionDanger = UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: try Percentage(used: 90.0),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let weekNormal = UsageWindow(
            id: try WindowID(validating: "claude.week"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 30.0),
            resetsAt: now.addingTimeInterval(86400 * 3),
            semantics: .fixedBoundary
        )
        let weekWarning = UsageWindow(
            id: try WindowID(validating: "claude.week"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 65.0),
            resetsAt: now.addingTimeInterval(86400 * 3),
            semantics: .fixedBoundary
        )
        let weekExhausted = UsageWindow(
            id: try WindowID(validating: "claude.week"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 100.0),
            resetsAt: now.addingTimeInterval(86400 * 3),
            semantics: .fixedBoundary
        )

        // 1. session normal + week warning -> ["Week getting low"] with .warning
        let r1 = CoordinatorStatusItem.statusRowItems(
            session: .row(.active(sessionNormal)),
            week: .row(.active(weekWarning))
        )
        XCTAssertEqual(r1, [CoordinatorStatusItem.StatusRowItem(band: .warning, text: "Week getting low")])

        // 2. both -> two items session first
        let r2 = CoordinatorStatusItem.statusRowItems(
            session: .row(.active(sessionWarning)),
            week: .row(.active(weekWarning))
        )
        XCTAssertEqual(r2, [
            CoordinatorStatusItem.StatusRowItem(band: .warning, text: "Session getting low"),
            CoordinatorStatusItem.StatusRowItem(band: .warning, text: "Week getting low")
        ])

        // 3. session danger -> "Session low"
        let r3 = CoordinatorStatusItem.statusRowItems(
            session: .row(.active(sessionDanger)),
            week: .row(.active(weekNormal))
        )
        XCTAssertEqual(r3, [CoordinatorStatusItem.StatusRowItem(band: .danger, text: "Session low")])

        // 4. week 100% used -> "Week exhausted"
        let r4 = CoordinatorStatusItem.statusRowItems(
            session: .row(.active(sessionNormal)),
            week: .row(.active(weekExhausted))
        )
        XCTAssertEqual(r4, [CoordinatorStatusItem.StatusRowItem(band: .danger, text: "Week exhausted")])

        // 5. neither -> []
        let r5 = CoordinatorStatusItem.statusRowItems(
            session: .row(.active(sessionNormal)),
            week: .row(.active(weekNormal))
        )
        XCTAssertEqual(r5, [])

        // 6. blank/notReported/inactive slots contribute nothing
        let r6 = CoordinatorStatusItem.statusRowItems(
            session: .notReported,
            week: .blank
        )
        XCTAssertEqual(r6, [])
        let r6b = CoordinatorStatusItem.statusRowItems(
            session: .row(.inactiveSession(pool: pool)),
            week: .blank
        )
        XCTAssertEqual(r6b, [])

        // 7. Secondary entry point: a session-and-week pair with week low -> ["Week low"]
        let weekDanger = UsageWindow(
            id: try WindowID(validating: "claude.week2"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 90.0),
            resetsAt: now.addingTimeInterval(86400 * 3),
            semantics: .fixedBoundary
        )
        let r7 = CoordinatorStatusItem.statusRowItems(rows: [
            .active(sessionNormal),
            .active(weekDanger)
        ])
        XCTAssertEqual(r7, [CoordinatorStatusItem.StatusRowItem(band: .danger, text: "Week low")])
    }

    func testFormatExactResetDateIncludeZone() throws {
        let timeZone = TimeZone(identifier: "Australia/Brisbane")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let date = cal.date(from: DateComponents(year: 2026, month: 9, day: 22, hour: 17, minute: 0))!

        let noZone = CoordinatorStatusItem.formatExactResetDate(resetsAt: date, timeZone: timeZone, includeZone: false)
        XCTAssertEqual(noZone, "22 Sep 2026, 17:00")

        let withZoneDefault = CoordinatorStatusItem.formatExactResetDate(resetsAt: date, timeZone: timeZone)
        XCTAssertEqual(withZoneDefault, "22 Sep 2026, 17:00 GMT+10")
    }

    // Since 14 Dec 2026 the card's reset formatters are built once per pattern and shared
    // (`docs/superpowers/plans/2026-12-14-reset-formatter-reuse.md`). A shared formatter keeps what the
    // last call set. Each of the next three tests calls twice or more with different inputs, so a call
    // that took the previous call's zone, calendar or pattern would print the previous call's text.

    func testResetFormattersTakeEachCallsZone() {
        let date = Date(timeIntervalSince1970: 1_790_000_000) // 21 Sep 2026, 14:13:20 UTC
        let newYork = TimeZone(identifier: "America/New_York")!
        let utc = TimeZone(identifier: "UTC")!

        XCTAssertEqual(CoordinatorStatusItem.formatExactResetDate(resetsAt: date, timeZone: newYork), "21 Sep 2026, 10:13 EDT")
        XCTAssertEqual(CoordinatorStatusItem.formatResetZoneLabel(resetsAt: date, timeZone: newYork), "EDT")
        XCTAssertEqual(CoordinatorStatusItem.formatExactResetDate(resetsAt: date, timeZone: utc), "21 Sep 2026, 14:13 GMT")
        XCTAssertEqual(CoordinatorStatusItem.formatResetZoneLabel(resetsAt: date, timeZone: utc), "GMT")
    }

    func testResetFormattersTakeEachCallsCalendar() {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let utc = TimeZone(identifier: "UTC")!

        let buddhist = CoordinatorStatusItem.formatExactResetDate(
            resetsAt: date, calendar: Calendar(identifier: .buddhist), timeZone: utc, includeZone: false
        )
        XCTAssertEqual(buddhist, "21 Sep 2569, 14:13")
        let gregorian = CoordinatorStatusItem.formatExactResetDate(
            resetsAt: date, calendar: Calendar(identifier: .gregorian), timeZone: utc, includeZone: false
        )
        XCTAssertEqual(gregorian, "21 Sep 2026, 14:13")
    }

    func testResetFormattersKeepEachPatternApart() {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!

        XCTAssertEqual(CoordinatorStatusItem.formatExactResetDate(resetsAt: date, timeZone: brisbane), "22 Sep 2026, 00:13 GMT+10")
        XCTAssertEqual(
            CoordinatorStatusItem.formatExactResetDate(resetsAt: date, timeZone: brisbane, includeZone: false),
            "22 Sep 2026, 00:13"
        )
        XCTAssertEqual(CoordinatorStatusItem.formatResetZoneLabel(resetsAt: date, timeZone: brisbane), "GMT+10")
        XCTAssertEqual(CoordinatorStatusItem.formatExactResetDate(resetsAt: date, timeZone: brisbane), "22 Sep 2026, 00:13 GMT+10")
    }

    func testPopoverProviderViewModelSharedResetZoneLabel() throws {
        let pool = try QuotaPool(validating: "claude.default")

        // (a) Brisbane, session and weekly windows -> assert exactly two dated items first,
        // exactDateTimeString == "22 Sep 2026, 17:00"-style explicit values,
        // zoneLabel == "GMT+10" on both, sharedResetZoneLabel == "GMT+10"
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!
        var calBrisbane = Calendar(identifier: .gregorian)
        calBrisbane.timeZone = brisbane
        let dateSessionB = calBrisbane.date(from: DateComponents(year: 2026, month: 9, day: 22, hour: 17, minute: 0))!
        let dateWeekB = calBrisbane.date(from: DateComponents(year: 2026, month: 9, day: 26, hour: 17, minute: 0))!
        let nowA = dateSessionB.addingTimeInterval(-300)

        let winSessionB = UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: try Percentage(used: 20.0),
            resetsAt: dateSessionB,
            semantics: .fixedBoundary
        )
        let winWeekB = UsageWindow(
            id: try WindowID(validating: "claude.week"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 30.0),
            resetsAt: dateWeekB,
            semantics: .fixedBoundary
        )

        let (coordA, regA, clockA, _, _, _) = try makeCoordinator(now: nowA)
        let itemA = CoordinatorStatusItem(coordinator: coordA, registry: regA, clock: clockA, createStatusItem: false, startTimer: false)
        let snapA = try ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [winSessionB, winWeekB], pools: [QuotaPoolInfo(pool: pool, displayName: "Default")]),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: nowA
        )
        itemA.updateUI(states: [.claude: ProviderState(lastGood: snapA, status: .live)])

        let providersA = itemA.popoverProviders(timeZone: brisbane)
        let claudeA = try XCTUnwrap(providersA.first { $0.provider == .claude })
        XCTAssertEqual(claudeA.resetItems.count, 2)
        XCTAssertEqual(claudeA.resetItems[0].exactDateTimeString, "22 Sep 2026, 17:00")
        XCTAssertEqual(claudeA.resetItems[0].zoneLabel, "GMT+10")
        XCTAssertEqual(claudeA.resetItems[1].exactDateTimeString, "26 Sep 2026, 17:00")
        XCTAssertEqual(claudeA.resetItems[1].zoneLabel, "GMT+10")
        XCTAssertEqual(claudeA.sharedResetZoneLabel, "GMT+10")

        // (b) Australia/Sydney with a session reset on 4 October 2026 01:00 AEST and a weekly reset on
        // 5 October 2026 09:00 AEDT (DST starts 4 Oct 2026 02:00) -> two dated items, zone labels differ,
        // sharedResetZoneLabel == nil
        let sydney = TimeZone(identifier: "Australia/Sydney")!
        var calSydney = Calendar(identifier: .gregorian)
        calSydney.timeZone = sydney
        let dateSessionS = calSydney.date(from: DateComponents(year: 2026, month: 10, day: 4, hour: 1, minute: 0))!
        let dateWeekS = calSydney.date(from: DateComponents(year: 2026, month: 10, day: 5, hour: 9, minute: 0))!
        let nowB = dateSessionS.addingTimeInterval(-300)

        let winSessionS = UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: try Percentage(used: 20.0),
            resetsAt: dateSessionS,
            semantics: .fixedBoundary
        )
        let winWeekS = UsageWindow(
            id: try WindowID(validating: "claude.week"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 30.0),
            resetsAt: dateWeekS,
            semantics: .fixedBoundary
        )

        let (coordB, regB, clockB, _, _, _) = try makeCoordinator(now: nowB)
        let itemB = CoordinatorStatusItem(coordinator: coordB, registry: regB, clock: clockB, createStatusItem: false, startTimer: false)
        let snapB = try ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [winSessionS, winWeekS], pools: [QuotaPoolInfo(pool: pool, displayName: "Default")]),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: nowB
        )
        itemB.updateUI(states: [.claude: ProviderState(lastGood: snapB, status: .live)])

        let providersB = itemB.popoverProviders(timeZone: sydney)
        let claudeB = try XCTUnwrap(providersB.first { $0.provider == .claude })
        XCTAssertEqual(claudeB.resetItems.count, 2)
        XCTAssertEqual(claudeB.resetItems[0].exactDateTimeString, "4 Oct 2026, 01:00")
        XCTAssertEqual(claudeB.resetItems[0].zoneLabel, "GMT+10")
        XCTAssertEqual(claudeB.resetItems[1].exactDateTimeString, "5 Oct 2026, 09:00")
        XCTAssertEqual(claudeB.resetItems[1].zoneLabel, "GMT+11")
        XCTAssertNil(claudeB.sharedResetZoneLabel)

        // (c) no dated items -> sharedResetZoneLabel == nil
        let nowC = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordC, regC, clockC, _, _, _) = try makeCoordinator(now: nowC)
        let itemC = CoordinatorStatusItem(coordinator: coordC, registry: regC, clock: clockC, createStatusItem: false, startTimer: false)
        let snapC = try ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [], pools: [QuotaPoolInfo(pool: pool, displayName: "Default")]),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: nowC
        )
        itemC.updateUI(states: [.claude: ProviderState(lastGood: snapC, status: .live)])
        let providersC = itemC.popoverProviders(timeZone: brisbane)
        let claudeC = try XCTUnwrap(providersC.first { $0.provider == .claude })
        XCTAssertEqual(claudeC.resetItems.count, 0)
        XCTAssertNil(claudeC.sharedResetZoneLabel)
    }

    // MARK: - Capacity Line Tests (23 Sep 2026)

    private func makeCapacityTestProviderViewModel(
        provider: ProviderID = .claude,
        corePercentages: [Double],
        hasInactivePlaceholder: Bool = false,
        secondaryPercentages: [Double] = []
    ) throws -> PopoverProviderViewModel {
        let pool = try QuotaPool(validating: "\(provider.rawValue).default")
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        var rows: [CoordinatorStatusItem.DisplayRow] = []
        for (idx, pct) in corePercentages.enumerated() {
            let win = UsageWindow(
                id: try WindowID(validating: "\(provider.rawValue).core-\(idx)"),
                pool: pool,
                period: .session,
                displayLabel: "Core \(idx)",
                used: try Percentage(used: pct),
                resetsAt: now.addingTimeInterval(3600),
                semantics: .fixedBoundary
            )
            rows.append(.active(win))
        }
        if hasInactivePlaceholder {
            rows.append(.inactiveSession(pool: pool))
        }

        var secondaryPools: [PopoverSecondaryPoolViewModel] = []
        if !secondaryPercentages.isEmpty {
            let secPool = try QuotaPool(validating: "\(provider.rawValue).side")
            var secWindows: [UsageWindow] = []
            for (idx, pct) in secondaryPercentages.enumerated() {
                let win = UsageWindow(
                    id: try WindowID(validating: "\(provider.rawValue).side-\(idx)"),
                    pool: secPool,
                    period: .session,
                    displayLabel: "Side \(idx)",
                    used: try Percentage(used: pct),
                    resetsAt: now.addingTimeInterval(3600),
                    semantics: .fixedBoundary
                )
                secWindows.append(win)
            }
            secondaryPools.append(
                PopoverSecondaryPoolViewModel(
                    pool: secPool,
                    displayName: "Side Pool",
                    windows: secWindows
                )
            )
        }

        return PopoverProviderViewModel(
            provider: provider,
            displayName: provider.rawValue.capitalized,
            subtitle: nil,
            pools: [QuotaPoolInfo(pool: pool, displayName: pool.rawValue)],
            headerAgeText: nil,
            state: ProviderState(lastGood: nil, status: .live),
            eligibleWindows: [],
            now: now,
            showsInactiveSessionWhenAbsent: hasInactivePlaceholder,
            statusBlock: nil,
            coreWindows: rows,
            coreSessionReported: !corePercentages.isEmpty,
            secondaryPools: secondaryPools,
            resetItems: []
        )
    }

    // Test 1: capacityCategory boundaries on active core rows, at the badge thresholds: 59.9% -> available;
    // 60% -> getting low; 84.9% -> getting low; 85% -> low; 99.9% -> low; 100% -> exhausted; the worst row wins.
    func testCapacityCategoryBoundariesOnActiveCoreRows() throws {
        let p59_9 = try makeCapacityTestProviderViewModel(corePercentages: [59.9])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: p59_9), .available)

        let p60_0 = try makeCapacityTestProviderViewModel(corePercentages: [60.0])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: p60_0), .gettingLow)

        let p84_9 = try makeCapacityTestProviderViewModel(corePercentages: [84.9])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: p84_9), .gettingLow)

        let p85_0 = try makeCapacityTestProviderViewModel(corePercentages: [85.0])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: p85_0), .low)

        let p99_9 = try makeCapacityTestProviderViewModel(corePercentages: [99.9])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: p99_9), .low)

        let p100_0 = try makeCapacityTestProviderViewModel(corePercentages: [100.0])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: p100_0), .exhausted)

        // The worst row wins, in either order:
        let pWorstGettingLow = try makeCapacityTestProviderViewModel(corePercentages: [30.0, 60.0])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: pWorstGettingLow), .gettingLow)

        let pWorstLow = try makeCapacityTestProviderViewModel(corePercentages: [60.0, 85.0])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: pWorstLow), .low)

        let pWorstLowFirst = try makeCapacityTestProviderViewModel(corePercentages: [85.0, 60.0])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: pWorstLowFirst), .low)

        let pWorstExhausted = try makeCapacityTestProviderViewModel(corePercentages: [60.0, 100.0])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: pWorstExhausted), .exhausted)

        let pWorstExhaustedFromLow = try makeCapacityTestProviderViewModel(corePercentages: [20.0, 100.0])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: pWorstExhaustedFromLow), .exhausted)

        let pAllAvailable = try makeCapacityTestProviderViewModel(corePercentages: [10.0, 50.0])
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: pAllAvailable), .available)
    }

    // Test 2: Active core rows present: core at 50% with a side pool at 100% -> available (side ignored).
    func testCapacityCategoryActiveCoreRowsPresentIgnoresSidePool() throws {
        let provider = try makeCapacityTestProviderViewModel(
            corePercentages: [50.0],
            secondaryPercentages: [100.0]
        )
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: provider), .available)
    }

    // Test 3: The fallback:
    // - an .inactiveSession placeholder alone, no side pool -> no reading;
    // - a placeholder with a side pool at 40% -> available;
    // - a placeholder with a side pool at 100% -> exhausted;
    // - no core rows and a side pool at 100% -> exhausted;
    // - no core rows and no side windows -> no reading.
    func testCapacityCategoryFallbackSidePoolAndPlaceholders() throws {
        let placeholderAlone = try makeCapacityTestProviderViewModel(
            corePercentages: [],
            hasInactivePlaceholder: true,
            secondaryPercentages: []
        )
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: placeholderAlone), .noReading)

        let placeholderWithSide40 = try makeCapacityTestProviderViewModel(
            corePercentages: [],
            hasInactivePlaceholder: true,
            secondaryPercentages: [40.0]
        )
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: placeholderWithSide40), .available)

        let placeholderWithSide100 = try makeCapacityTestProviderViewModel(
            corePercentages: [],
            hasInactivePlaceholder: true,
            secondaryPercentages: [100.0]
        )
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: placeholderWithSide100), .exhausted)

        let noCoreWithSide100 = try makeCapacityTestProviderViewModel(
            corePercentages: [],
            hasInactivePlaceholder: false,
            secondaryPercentages: [100.0]
        )
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: noCoreWithSide100), .exhausted)

        let noCoreNoSide = try makeCapacityTestProviderViewModel(
            corePercentages: [],
            hasInactivePlaceholder: false,
            secondaryPercentages: []
        )
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: noCoreNoSide), .noReading)
    }

    // Test 4: capacitySummary: order, zero categories omitted, " · " separator, the single-category case,
    // and a case that includes "unknown". The accessibility label uses commas and starts "Capacity:".
    func testCapacitySummaryAndAccessibilityLabelFormatting() throws {
        let pAvail1 = try makeCapacityTestProviderViewModel(corePercentages: [20.0])
        let pAvail2 = try makeCapacityTestProviderViewModel(corePercentages: [40.0])
        let pGettingLow = try makeCapacityTestProviderViewModel(corePercentages: [65.0])
        let pLow = try makeCapacityTestProviderViewModel(corePercentages: [90.0])
        let pExhausted = try makeCapacityTestProviderViewModel(corePercentages: [100.0])
        let pNoReading = try makeCapacityTestProviderViewModel(corePercentages: [])

        // Order: available, getting low, low, exhausted, unknown
        let allFive = [pNoReading, pExhausted, pLow, pGettingLow, pAvail1]
        XCTAssertEqual(
            CoordinatorStatusItem.capacitySummary(for: allFive),
            "1 available · 1 getting low · 1 low · 1 exhausted · 1 unknown"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.capacityAccessibilityLabel(for: allFive),
            "Capacity: 1 available, 1 getting low, 1 low, 1 exhausted, 1 unknown"
        )

        // Zero categories omitted (2 available, 1 exhausted)
        let twoAvailOneExhausted = [pAvail1, pAvail2, pExhausted]
        XCTAssertEqual(
            CoordinatorStatusItem.capacitySummary(for: twoAvailOneExhausted),
            "2 available · 1 exhausted"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.capacityAccessibilityLabel(for: twoAvailOneExhausted),
            "Capacity: 2 available, 1 exhausted"
        )

        // Single-category case
        let threeAvailable = [pAvail1, pAvail2, try makeCapacityTestProviderViewModel(corePercentages: [10.0])]
        XCTAssertEqual(
            CoordinatorStatusItem.capacitySummary(for: threeAvailable),
            "3 available"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.capacityAccessibilityLabel(for: threeAvailable),
            "Capacity: 3 available"
        )

        // Case including "unknown"
        let withNoReading = [pAvail1, pGettingLow, pNoReading]
        XCTAssertEqual(
            CoordinatorStatusItem.capacitySummary(for: withNoReading),
            "1 available · 1 getting low · 1 unknown"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.capacityAccessibilityLabel(for: withNoReading),
            "Capacity: 1 available, 1 getting low, 1 unknown"
        )

        // Empty list gives ""
        XCTAssertEqual(CoordinatorStatusItem.capacitySummary(for: []), "")
        XCTAssertEqual(CoordinatorStatusItem.capacityAccessibilityLabel(for: []), "")
    }

    // Test 5: Projection: the render-probe three-providers fixture (RenderProbe.makeThreeProvidersManyPoolsPopover)
    // produces "2 available · 1 getting low" (Claude's week is at 65% used, Codex and Antigravity are
    // below 60%). The same fixture with Antigravity .unavailable(.providerNotRunning) produces
    // "1 available · 1 getting low · 1 unknown".
    func testCapacitySummaryRenderProbeThreeProvidersProjection() throws {
        let now = RenderProbe.fixtureCapturedAt
        let (_, model) = RenderProbe.makeThreeProvidersManyPoolsPopover(now: now)
        let providers = model.popoverProviders()
        XCTAssertEqual(
            CoordinatorStatusItem.capacitySummary(for: providers),
            "2 available · 1 getting low"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.capacityAccessibilityLabel(for: providers),
            "Capacity: 2 available, 1 getting low"
        )

        var states = model.currentStates
        states[.antigravity] = ProviderState(lastGood: nil, status: .unavailable(.providerNotRunning))
        model.updateUI(states: states)
        let providersWithUnavailable = model.popoverProviders()
        XCTAssertEqual(
            CoordinatorStatusItem.capacitySummary(for: providersWithUnavailable),
            "1 available · 1 getting low · 1 unknown"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.capacityAccessibilityLabel(for: providersWithUnavailable),
            "Capacity: 1 available, 1 getting low, 1 unknown"
        )
    }

    // Test 6: Projection, Codex's P1 state: a real PopoverProviderViewModel from popoverProviders() for
    // Antigravity, with the Gemini weekly window expired, no Gemini session, and an eligible 3p window at
    // 40%. Assert the view model first (a placeholder core row and a non-empty side pool), then its category
    // -> available, decided by the side pool. The existing secondary-only projection with its 3p window
    // gives the side-pool category too.
    func testCapacityCategoryCodexP1StateProjection() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)
        let geminiPool = try QuotaPool(validating: "gemini")
        let threePPool = try QuotaPool(validating: "3p")

        // Gemini weekly window expired in the past:
        let expiredGeminiWeek = UsageWindow(
            id: try WindowID(validating: "antigravity.gemini.week"),
            pool: geminiPool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 80),
            resetsAt: now.addingTimeInterval(-3600),
            semantics: .fixedBoundary
        )

        // Eligible 3p window at 40%:
        let eligible3pWin = UsageWindow(
            id: try WindowID(validating: "antigravity.3p.session"),
            pool: threePPool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 40),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )

        let agSnapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: ProviderReading(
                windows: [expiredGeminiWeek, eligible3pWin],
                pools: [
                    QuotaPoolInfo(pool: geminiPool, displayName: "Gemini"),
                    QuotaPoolInfo(pool: threePPool, displayName: "Claude / GPT models")
                ]
            ),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity",
            readAt: now.addingTimeInterval(-60)
        )
        statusItem.updateUI(states: [.antigravity: ProviderState(lastGood: agSnapshot, status: .live)])
        let agProviders = statusItem.popoverProviders()
        let agVM = try XCTUnwrap(agProviders.first { $0.provider == .antigravity })

        // Assert view model: inactive session and resetting week via coreSlots, plus non-empty side pool
        XCTAssertEqual(agVM.coreWindows.count, 2)
        let slots = CoordinatorStatusItem.coreSlots(rows: agVM.coreWindows, sessionReported: agVM.coreSessionReported)
        XCTAssertEqual(slots.session, .row(.inactiveSession(pool: geminiPool)))
        XCTAssertEqual(slots.week, .row(.resetting(pool: geminiPool, period: .weekly)))
        XCTAssertFalse(agVM.secondaryPools.isEmpty)
        XCTAssertEqual(agVM.secondaryPools.first?.windows.first?.used.used, 40.0)

        // Assert category is available, decided by the side pool:
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: agVM), .available)

        // Existing secondary-only projection check (no Gemini windows at all, only 3p):
        let secSnapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: ProviderReading(
                windows: [eligible3pWin],
                pools: [QuotaPoolInfo(pool: threePPool, displayName: "Claude / GPT models")]
            ),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity",
            readAt: now.addingTimeInterval(-60)
        )
        statusItem.updateUI(states: [.antigravity: ProviderState(lastGood: secSnapshot, status: .live)])
        let secProviders = statusItem.popoverProviders()
        let secVM = try XCTUnwrap(secProviders.first { $0.provider == .antigravity })
        XCTAssertTrue(secVM.coreWindows.isEmpty)
        XCTAssertFalse(secVM.secondaryPools.isEmpty)
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: secVM), .available)
    }

    // Test 7: severityBadgeText still returns "Exhausted" at exactly 100 and "Low" at 99.9, now routed through isExhausted.
    func testSeverityBadgeTextRoutesThroughIsExhausted() {
        XCTAssertEqual(UsageColorBand.severityBadgeText(for: 100.0), "Exhausted")
        XCTAssertEqual(UsageColorBand.severityBadgeText(for: 99.9), "Low")
        XCTAssertTrue(UsageColorBand.isExhausted(100.0))
        XCTAssertFalse(UsageColorBand.isExhausted(99.9))
    }

    // Test 1: makeDisplayRows emits .resetting when accepted session has resetsAt <= now,
    // and preserves .active for future unreset session even when filtered from eligible windows (M4).
    func testResettingMakeDisplayRowsEmitsResettingForSessionPastResetAndNotForFutureSession() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let pool = try QuotaPool(validating: "claude.subscription")
        let poolInfo = QuotaPoolInfo(pool: pool, displayName: "Claude subscription")

        let pastSession = UsageWindow(
            id: try WindowID(validating: "claude.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: try Percentage(used: 94.2),
            resetsAt: now.addingTimeInterval(-1)
        )
        let eligibleWeek = UsageWindow(
            id: try WindowID(validating: "claude.weekly"),
            pool: pool,
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 20.0),
            resetsAt: now.addingTimeInterval(86400 * 3)
        )

        // Main case: accepted session with resetsAt 1 s before now, and an eligible week
        let rows = CoordinatorStatusItem.makeDisplayRows(
            windows: [eligibleWeek],
            pools: [poolInfo],
            acceptedSnapshotWindows: [pastSession, eligibleWeek],
            now: now
        )
        XCTAssertEqual(rows, [.resetting(pool: pool, period: .session), .active(eligibleWeek)])

        // Variant (pinned by M4): an accepted session whose resetsAt is still in the future but
        // which is filtered out from eligible windows by the caller must not become resetting.
        let futureSession = UsageWindow(
            id: try WindowID(validating: "claude.future.session"),
            pool: pool,
            period: .session,
            displayLabel: "Session",
            used: try Percentage(used: 50.0),
            resetsAt: now.addingTimeInterval(3600)
        )
        let rowsFuture = CoordinatorStatusItem.makeDisplayRows(
            windows: [eligibleWeek],
            pools: [poolInfo],
            acceptedSnapshotWindows: [futureSession, eligibleWeek],
            now: now
        )
        XCTAssertEqual(rowsFuture, [.active(eligibleWeek)], "Future unreset session filtered out must not emit resetting")
    }

    // Test 2: Placeholder unchanged: an accepted snapshot with NO session and an eligible week -> .inactiveSession, not .resetting.
    func testResettingMakeDisplayRowsEmitsInactiveSessionWhenSnapshotHadNoSession() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let pool = try QuotaPool(validating: "claude.subscription")
        let poolInfo = QuotaPoolInfo(pool: pool, displayName: "Claude subscription")

        let eligibleWeek = UsageWindow(
            id: try WindowID(validating: "claude.weekly"),
            pool: pool,
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 20.0),
            resetsAt: now.addingTimeInterval(86400 * 3)
        )

        let rows = CoordinatorStatusItem.makeDisplayRows(
            windows: [eligibleWeek],
            pools: [poolInfo],
            acceptedSnapshotWindows: [eligibleWeek],
            now: now
        )
        XCTAssertEqual(rows, [.inactiveSession(pool: pool), .active(eligibleWeek)])
    }

    // Test 3: A weekly window past its reset, with an eligible session -> the week slot is .resetting.
    func testResettingMakeDisplayRowsEmitsResettingForWeeklyWindowPastReset() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let pool = try QuotaPool(validating: "gemini")
        let poolInfo = QuotaPoolInfo(pool: pool, displayName: "Gemini")

        let eligibleSession = UsageWindow(
            id: try WindowID(validating: "gemini.5h"),
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 40.0),
            resetsAt: now.addingTimeInterval(3600)
        )
        let expiredWeek = UsageWindow(
            id: try WindowID(validating: "gemini.week"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 80.0),
            resetsAt: now.addingTimeInterval(-60)
        )

        let rows = CoordinatorStatusItem.makeDisplayRows(
            windows: [eligibleSession],
            pools: [poolInfo],
            acceptedSnapshotWindows: [eligibleSession, expiredWeek],
            now: now
        )
        let slots = CoordinatorStatusItem.coreSlots(rows: rows, sessionReported: true)
        XCTAssertEqual(slots.session, .row(.active(eligibleSession)))
        XCTAssertEqual(slots.week, .row(.resetting(pool: pool, period: .weekly)))
    }

    // Test 4: coreSlots puts .resetting(.session) in the session slot and .resetting(.weekly) in the week slot, never .blank.
    func testResettingCoreSlotsPlacesResettingInSessionAndWeekSlotsNeverBlank() throws {
        let pool = try QuotaPool(validating: "gemini")
        let resettingSession = CoordinatorStatusItem.DisplayRow.resetting(pool: pool, period: .session)
        let resettingWeek = CoordinatorStatusItem.DisplayRow.resetting(pool: pool, period: .weekly)

        let slots = CoordinatorStatusItem.coreSlots(
            rows: [resettingSession, resettingWeek],
            sessionReported: true
        )
        XCTAssertEqual(slots.session, .row(resettingSession))
        XCTAssertEqual(slots.week, .row(resettingWeek))
        XCTAssertTrue(slots.rest.isEmpty)
    }

    // Test 5: Projection, the 23 Sep state: popoverProviders() for Antigravity, with fresh snapshot holding
    // gemini-5h at 94.2% used with resetsAt in the past, and gemini-weekly at 8.4% eligible.
    // The session slot is resetting, week slot is active, and capacityCategory is .available.
    func testResettingPopoverProvidersProjectsAntigravitySeptember23State() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)
        let geminiPool = try QuotaPool(validating: "gemini")
        let threePPool = try QuotaPool(validating: "3p")

        let expiredGemini5h = UsageWindow(
            id: try WindowID(validating: "antigravity.gemini.5h"),
            pool: geminiPool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 94.2),
            resetsAt: now.addingTimeInterval(-60),
            semantics: .fixedBoundary
        )
        let eligibleGeminiWeek = UsageWindow(
            id: try WindowID(validating: "antigravity.gemini.week"),
            pool: geminiPool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 8.4),
            resetsAt: now.addingTimeInterval(86400 * 5),
            semantics: .fixedBoundary
        )

        let agSnapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: ProviderReading(
                windows: [expiredGemini5h, eligibleGeminiWeek],
                pools: [
                    QuotaPoolInfo(pool: geminiPool, displayName: "Gemini"),
                    QuotaPoolInfo(pool: threePPool, displayName: "Claude / GPT models")
                ]
            ),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity",
            readAt: now.addingTimeInterval(-60)
        )
        statusItem.updateUI(states: [.antigravity: ProviderState(lastGood: agSnapshot, status: .live)])

        let providers = statusItem.popoverProviders()
        let agVM = try XCTUnwrap(providers.first { $0.provider == .antigravity })

        let slots = CoordinatorStatusItem.coreSlots(rows: agVM.coreWindows, sessionReported: agVM.coreSessionReported)
        XCTAssertEqual(slots.session, .row(.resetting(pool: geminiPool, period: .session)))
        guard case .row(.active(let weekWin)) = slots.week else {
            return XCTFail("Expected active week window, got \(slots.week)")
        }
        XCTAssertEqual(weekWin.used.used, 8.4)
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: agVM), .available)
    }

    // Test 6: Accessibility: call resettingSlotAccessibilityLabel for a session and for a week, and assert full strings.
    func testResettingSlotAccessibilityLabel() {
        let sessionLabel = SingleProviderPopoverView.resettingSlotAccessibilityLabel(
            providerName: "Antigravity",
            poolName: "Gemini",
            periodName: "5-hour session",
            headerAgeText: "Updated 1m ago"
        )
        XCTAssertEqual(sessionLabel, "Antigravity, Gemini, 5-hour session, resetting, Updated 1m ago")

        let weekLabel = SingleProviderPopoverView.resettingSlotAccessibilityLabel(
            providerName: "Antigravity",
            poolName: "Gemini",
            periodName: "Weekly",
            headerAgeText: nil
        )
        XCTAssertEqual(weekLabel, "Antigravity, Gemini, Weekly, resetting")
    }

    // Test 7: Capacity (Codex P2 1): view model whose core rows are ONLY .resetting, with side pool at 100% -> .exhausted.
    func testResettingCapacityCategoryResettingCoreWithExhaustedSidePoolReturnsExhausted() throws {
        let geminiPool = try QuotaPool(validating: "gemini")
        let threePPool = try QuotaPool(validating: "3p")
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let exhaustedSideWin = UsageWindow(
            id: try WindowID(validating: "antigravity.3p.session"),
            pool: threePPool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 100.0),
            resetsAt: now.addingTimeInterval(3600)
        )

        let vm = PopoverProviderViewModel(
            provider: .antigravity,
            displayName: "Antigravity",
            subtitle: nil,
            pools: [
                QuotaPoolInfo(pool: geminiPool, displayName: "Gemini"),
                QuotaPoolInfo(pool: threePPool, displayName: "Claude / GPT models")
            ],
            headerAgeText: nil,
            state: ProviderState(status: .live),
            eligibleWindows: [exhaustedSideWin],
            now: now,
            showsInactiveSessionWhenAbsent: true,
            statusBlock: nil,
            coreWindows: [
                .resetting(pool: geminiPool, period: .session),
                .resetting(pool: geminiPool, period: .weekly)
            ],
            coreSessionReported: true,
            secondaryPools: [
                PopoverSecondaryPoolViewModel(
                    pool: threePPool,
                    displayName: "Claude / GPT models",
                    windows: [exhaustedSideWin]
                )
            ],
            resetItems: []
        )

        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: vm), .exhausted)
    }

    // Test 8: statusRowItems for a session slot .resetting and a week slot .active below 60% -> no items.
    func testResettingStatusRowItemsForResettingSessionAndNormalWeekEmitsNoItems() throws {
        let pool = try QuotaPool(validating: "gemini")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let weekWin = UsageWindow(
            id: try WindowID(validating: "gemini.week"),
            pool: pool,
            period: .weekly,
            displayLabel: "Week",
            used: try Percentage(used: 30.0),
            resetsAt: now.addingTimeInterval(86400 * 5)
        )

        let rows: [CoordinatorStatusItem.DisplayRow] = [
            .resetting(pool: pool, period: .session),
            .active(weekWin)
        ]

        let items = CoordinatorStatusItem.statusRowItems(rows: rows)
        XCTAssertTrue(items.isEmpty, "Resetting row and normal week row must emit no status badges")

        let slotItems = CoordinatorStatusItem.statusRowItems(
            session: .row(.resetting(pool: pool, period: .session)),
            week: .row(.active(weekWin))
        )
        XCTAssertTrue(slotItems.isEmpty, "Resetting session slot must emit no status badges")
    }

    // Test 10: Projection, Codex weekly only: popoverProviders() with the snapshot from point 9.
    // No status block; headerAgeText is "Updated 1m ago"; through coreSlots, the week slot is .resetting(pool, .weekly).
    // Session slot is .notReported (as Codex snapshot has no session and sessionReported is false).
    func testResettingProjectionCodexWeeklyOnlyPastResetYieldsResettingWeekAndUpdatedAge() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.codex])
        let codexPool = try QuotaPool(validating: "codex.subscription")

        let snapshot = RenderProbe.makeCodexSnapshot(
            now: now,
            weeklyUsed: 92.0,
            readAt: now.addingTimeInterval(-60),
            weeklyResetsAt: now.addingTimeInterval(-60)
        )
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: snapshot, status: .live)])

        let providers = statusItem.popoverProviders()
        let codexVM = try XCTUnwrap(providers.first { $0.provider == .codex })

        XCTAssertNil(codexVM.statusBlock, "A current snapshot whose weekly window passed reset must not show Reading expired")
        XCTAssertEqual(codexVM.headerAgeText, "Updated 1m ago")

        let slots = CoordinatorStatusItem.coreSlots(rows: codexVM.coreWindows, sessionReported: codexVM.coreSessionReported)
        XCTAssertEqual(slots.session, .notReported, "Codex snapshot with no session reported yields notReported session slot")
        XCTAssertEqual(slots.week, .row(.resetting(pool: codexPool, period: .weekly)))
    }

    // Test 11: Projection, Claude with both core windows past reset (session and week each reset 1 s before now,
    // read 60 s before now): no status block; the session slot and the week slot are both .resetting.
    func testResettingProjectionClaudeBothCoreWindowsPastResetYieldsBothResetting() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude])
        let claudePool = try QuotaPool(validating: "claude.subscription")

        let expiredSession = UsageWindow(
            id: try WindowID(validating: "claude.five-hour"),
            pool: claudePool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 85.0),
            resetsAt: now.addingTimeInterval(-1),
            semantics: .fixedBoundary
        )
        let expiredWeek = UsageWindow(
            id: try WindowID(validating: "claude.seven-day"),
            pool: claudePool,
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 90.0),
            resetsAt: now.addingTimeInterval(-1),
            semantics: .fixedBoundary
        )

        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(
                windows: [expiredSession, expiredWeek],
                pools: [QuotaPoolInfo(pool: claudePool, displayName: "Claude subscription")]
            ),
            source: ClaudeUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: now.addingTimeInterval(-60)
        )
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: .live)])

        let providers = statusItem.popoverProviders()
        let claudeVM = try XCTUnwrap(providers.first { $0.provider == .claude })

        XCTAssertNil(claudeVM.statusBlock, "A current snapshot with all core windows past reset must not show Reading expired")
        XCTAssertEqual(claudeVM.headerAgeText, "Updated 1m ago")

        let slots = CoordinatorStatusItem.coreSlots(rows: claudeVM.coreWindows, sessionReported: claudeVM.coreSessionReported)
        XCTAssertEqual(slots.session, .row(.resetting(pool: claudePool, period: .session)))
        XCTAssertEqual(slots.week, .row(.resetting(pool: claudePool, period: .weekly)))
    }

    // Test 13: Codex's input: Antigravity, read 60 s before now, one 3p session window reset 1 s before now,
    // no Gemini window. statusBlock equals the block in point 10 exactly; headerAgeText is "Updated 1m ago";
    // coreWindows and secondaryPools are empty.
    func testResettingProjectionAntigravitySideOnlyPastResetYieldsResettingStatusBlock() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _, _) = try makeMultiProviderCoordinator(now: now)
        let sec3pPool = try QuotaPool(validating: "3p")
        let sec3pWin = UsageWindow(
            id: try WindowID(validating: "antigravity.3p-session"),
            pool: sec3pPool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 20),
            resetsAt: now.addingTimeInterval(-1),
            semantics: .fixedBoundary
        )
        let secSnapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: ProviderReading(windows: [sec3pWin], pools: [QuotaPoolInfo(pool: sec3pPool, displayName: "3P")]),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity",
            readAt: now.addingTimeInterval(-60)
        )
        statusItem.updateUI(states: [.antigravity: ProviderState(lastGood: secSnapshot, status: .live)])
        let agyProviders = statusItem.popoverProviders()
        let agyVM = try XCTUnwrap(agyProviders.first { $0.provider == .antigravity })

        let expectedStatusBlock = ProviderStatusBlockViewModel(
            title: SingleProviderPopoverView.resettingTitle,
            detail: "Waiting for the provider to report its new limits.",
            hint: nil,
            isWarning: false
        )
        XCTAssertEqual(agyVM.statusBlock, expectedStatusBlock)
        XCTAssertEqual(agyVM.headerAgeText, "Updated 1m ago")
        XCTAssertTrue(agyVM.coreWindows.isEmpty)
        XCTAssertTrue(agyVM.secondaryPools.isEmpty)
    }

    // Test 15: A Codex reading read 60 s before now with no windows -> statusBlock?.title is "Reading expired".
    func testResettingProjectionCodexNoWindowsYieldsReadingExpired() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.codex])
        let snapshot = ProviderSnapshot(
            provider: .codex,
            reading: ProviderReading(windows: [], pools: []),
            source: try SourceID(validating: "codex.test"),
            sourceDisplayName: "Codex",
            readAt: now.addingTimeInterval(-60)
        )
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: snapshot, status: .live)])

        let providers = statusItem.popoverProviders()
        let codexVM = try XCTUnwrap(providers.first { $0.provider == .codex })
        XCTAssertEqual(codexVM.statusBlock?.title, "Reading expired")
    }

    // MARK: - Test 17: Guard. Claude snapshot with Fable side pool
    func testClaudeSnapshotWithFableSidePoolProjectsSecondaryPoolAndCoreCapacity() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude])

        let sessionWin = UsageWindow(
            id: try WindowID(validating: "claude.five-hour"),
            pool: try QuotaPool(validating: "claude.subscription"),
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 38.0),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let weeklyWin = UsageWindow(
            id: try WindowID(validating: "claude.seven-day"),
            pool: try QuotaPool(validating: "claude.subscription"),
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 26.0),
            resetsAt: now.addingTimeInterval(86400 * 3),
            semantics: .fixedBoundary
        )
        let fablePoolID = try QuotaPool(validating: "claude.scoped.0123456789abcdef0123456789abcdef01234567")
        let fableWin = UsageWindow(
            id: try WindowID(validating: "claude.scoped.0123456789abcdef0123456789abcdef01234567.weekly"),
            pool: fablePoolID,
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 31.0),
            resetsAt: now.addingTimeInterval(86400 * 5),
            semantics: .fixedBoundary
        )

        let reading = ProviderReading(
            windows: [sessionWin, weeklyWin, fableWin],
            pools: [
                QuotaPoolInfo(pool: try QuotaPool(validating: "claude.subscription"), displayName: "Claude subscription"),
                QuotaPoolInfo(pool: fablePoolID, displayName: "Fable")
            ]
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: try SourceID(validating: "claude.desktop.usage"),
            sourceDisplayName: "Claude Desktop",
            readAt: now.addingTimeInterval(-60)
        )

        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: .live)])
        let providers = statusItem.popoverProviders()
        let claudeVM = try XCTUnwrap(providers.first { $0.provider == .claude })

        // Check secondaryPools holds Fable
        XCTAssertEqual(claudeVM.secondaryPools.count, 1)
        let fablePoolVM = try XCTUnwrap(claudeVM.secondaryPools.first)
        XCTAssertEqual(fablePoolVM.displayName, "Fable")
        XCTAssertEqual(fablePoolVM.windows.count, 1)
        XCTAssertEqual(fablePoolVM.windows[0].used.used, 31.0)
        XCTAssertEqual(fablePoolVM.windows[0].period, .weekly)

        // capacityCategory is decided by core windows:
        // 38% session and 26% weekly are under 60% -> .available
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: claudeVM), .available)
    }

    // MARK: - Settings Window Tests (Plan 2026-09-24)

    // Test 1: Red first. showSettings() closes popover and reuses controller
    @MainActor
    func testSettingsWindowDeduplicationAndPopoverDismissal() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.settingsWindowController?.close()
        }

        XCTAssertNil(statusItem.settingsWindowController)
        let popover = RecordingPopover()
        popover.show(relativeTo: .zero, of: NSView(), preferredEdge: .minY)
        statusItem.popover = popover
        XCTAssertTrue(statusItem.popover?.isShown == true)

        statusItem.showSettings()
        XCTAssertFalse(statusItem.popover?.isShown == true)

        let firstController = statusItem.settingsWindowController
        XCTAssertNotNil(firstController)
        XCTAssertTrue(firstController?.isWindowLoaded == true)

        // Second invocation must reuse controller
        statusItem.showSettings()
        XCTAssertTrue(statusItem.settingsWindowController === firstController, "Repeated showSettings must reuse the existing window controller")
    }

    // Test 2: Red first. Settings window closes with ⌘W and ignores plain w / ⌘k
    @MainActor
    func testSettingsWindowClosesWithCommandW() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.settingsWindowController?.close()
        }

        statusItem.showSettings()
        let window = try XCTUnwrap(statusItem.settingsWindowController?.window)
        XCTAssertTrue(window.isVisible)

        let cmdWEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "w",
                charactersIgnoringModifiers: "w",
                isARepeat: false,
                keyCode: 13
            )
        )
        XCTAssertTrue(window.performKeyEquivalent(with: cmdWEvent))
        XCTAssertFalse(window.isVisible)

        // Negative control A: plain 'w'
        statusItem.showSettings()
        XCTAssertTrue(window.isVisible)
        let plainWEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "w",
                charactersIgnoringModifiers: "w",
                isARepeat: false,
                keyCode: 13
            )
        )
        XCTAssertFalse(window.performKeyEquivalent(with: plainWEvent))
        XCTAssertTrue(window.isVisible)

        // Negative control B: ⌘k
        statusItem.showSettings()
        XCTAssertTrue(window.isVisible)
        let cmdKEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "k",
                charactersIgnoringModifiers: "k",
                isARepeat: false,
                keyCode: 40
            )
        )
        XCTAssertFalse(window.performKeyEquivalent(with: cmdKEvent))
        XCTAssertTrue(window.isVisible)

        // Positive control: ⌘W with caps lock
        statusItem.showSettings()
        XCTAssertTrue(window.isVisible)
        let cmdCapsLockWEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .capsLock],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "W",
                charactersIgnoringModifiers: "W",
                isARepeat: false,
                keyCode: 13
            )
        )
        XCTAssertTrue(window.performKeyEquivalent(with: cmdCapsLockWEvent))
        XCTAssertFalse(window.isVisible)
    }

    // Test 3: Red first. Settings window appearance follows model
    @MainActor
    func testSettingsWindowAppearanceFollowsModel() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.settingsWindowController?.close()
        }

        statusItem.showSettings()
        statusItem.selectAppearance(.dark)
        let window = try XCTUnwrap(statusItem.settingsWindowController?.window)
        XCTAssertEqual(window.appearance?.bestMatch(from: [.darkAqua, .aqua]), .darkAqua)
    }

    // Test 4: Red first. Settings window tab controller structure and title binding
    @MainActor
    func testSettingsWindowTabViewControllerHierarchyAndTitle() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.settingsWindowController?.close()
        }

        statusItem.showSettings()
        let window = try XCTUnwrap(statusItem.settingsWindowController?.window)
        let tabVC = try XCTUnwrap(window.contentViewController as? NSTabViewController)
        XCTAssertEqual(tabVC.tabStyle, .toolbar)
        XCTAssertEqual(tabVC.tabViewItems.count, 2)
        let labels = tabVC.tabViewItems.map { $0.label }
        XCTAssertEqual(labels, ["General", "Providers"])
        XCTAssertEqual(window.title, "General")

        tabVC.selectedTabViewItemIndex = 1
        XCTAssertEqual(window.title, "Providers")

        // Closing and reopening Settings window preserves the selected tab title "Providers"
        statusItem.settingsWindowController?.close()
        statusItem.showSettings()
        XCTAssertEqual(statusItem.settingsWindowController?.window?.title, "Providers")
    }

    // Task 1 Step 4: Windows go through the presenter
    @MainActor
    func testWindowsGoThroughThePresenter() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        defer {
            statusItem.aboutWindowController?.close()
            statusItem.settingsWindowController?.close()
            statusItem.historyWindowController?.close()
        }

        var presented: [NSWindowController] = []
        statusItem.presentWindow = { controller in
            presented.append(controller)
            presentInvisibly(controller)
        }

        statusItem.showAbout()
        statusItem.showSettings()
        statusItem.showHistoryWindow(provider: .claude, span: .day)

        let expectedAbout = try XCTUnwrap(statusItem.aboutWindowController)
        let expectedSettings = try XCTUnwrap(statusItem.settingsWindowController)
        let expectedHistory = try XCTUnwrap(statusItem.historyWindowController)
        let expected = [expectedAbout, expectedSettings, expectedHistory].map(ObjectIdentifier.init)
        XCTAssertEqual(presented.map(ObjectIdentifier.init), expected)
    }

    // Change 1: Settings window opens centred
    @MainActor
    func testSettingsWindowOpensCentred() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.settingsWindowController?.close()
        }

        statusItem.showSettings()
        let window = try XCTUnwrap(statusItem.settingsWindowController?.window)
        let visible = try XCTUnwrap(NSScreen.main?.visibleFrame)
        let frame = window.frame
        XCTAssertLessThanOrEqual(abs(frame.midX - visible.midX), 2)
        XCTAssertLessThanOrEqual(visible.midY, frame.midY)
        XCTAssertLessThanOrEqual(frame.maxY, visible.maxY)
    }

    // Change 4: One window size across tabs
    @MainActor
    func testSettingsWindowUniformSizeAcrossTabs() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.settingsWindowController?.close()
        }

        statusItem.showSettings()
        let window = try XCTUnwrap(statusItem.settingsWindowController?.window)
        let tabVC = try XCTUnwrap(window.contentViewController as? NSTabViewController)
        let initialSize = window.frame.size

        for idx in [1, 0] {
            tabVC.selectedTabViewItemIndex = idx
            XCTAssertEqual(window.frame.size, initialSize)
        }

        // 720 wide because the Providers list takes 200 points (v1.3 mock, 4 Nov 2026).
        let expectedSize = NSSize(width: 720, height: 500)
        for item in tabVC.tabViewItems {
            let vc = try XCTUnwrap(item.viewController)
            XCTAssertEqual(vc.preferredContentSize, expectedSize)
        }
    }

    @MainActor
    func testSettingsWindowMovesToActiveSpace() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.settingsWindowController?.close()
        }

        statusItem.showSettings()
        let window = try XCTUnwrap(statusItem.settingsWindowController?.window)
        XCTAssertEqual(window.collectionBehavior, [.moveToActiveSpace])
    }

    // MARK: - History Window Tests (Plan 2026-09-28 Task 3)

    // 1. testHistoryWindowReuseAndPopoverDismissal
    @MainActor
    func testHistoryWindowReuseAndPopoverDismissal() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        XCTAssertNil(statusItem.historyWindowController)
        let popover = RecordingPopover()
        popover.show(relativeTo: .zero, of: NSView(), preferredEdge: .minY)
        statusItem.popover = popover
        XCTAssertTrue(statusItem.popover?.isShown == true)

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        XCTAssertFalse(statusItem.popover?.isShown == true, "Showing history window must close popover")

        let firstController = try XCTUnwrap(statusItem.historyWindowController)
        XCTAssertTrue(firstController.isWindowLoaded)

        // Second invocation must reuse controller
        statusItem.showHistoryWindow(provider: .claude, span: .day)
        XCTAssertTrue(statusItem.historyWindowController === firstController, "Repeated showHistoryWindow must reuse the existing window controller")
    }

    // 2. testHistoryWindowShape
    @MainActor
    func testHistoryWindowShape() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        let window = try XCTUnwrap(statusItem.historyWindowController?.window)
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertTrue(window.styleMask.contains(.miniaturizable))
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertEqual(window.collectionBehavior, [.moveToActiveSpace])
        XCTAssertFalse(window.isReleasedWhenClosed)

        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(window.title, "History — Claude")
    }

    // testHistoryWindowTitleFollowsTheSelectedProvider
    @MainActor
    func testHistoryWindowTitleFollowsTheSelectedProvider() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude, .codex])
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let window = try XCTUnwrap(statusItem.historyWindowController?.window)
        XCTAssertEqual(window.title, "History — Claude")

        statusItem.selectHistoryWindowProvider(.codex)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(window.title, "History — Codex")
    }

    // testHistoryWindowOpensAtItsDefaultSize
    @MainActor
    func testHistoryWindowOpensAtItsDefaultSize() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let window = try XCTUnwrap(statusItem.historyWindowController?.window)
        let contentView = try XCTUnwrap(window.contentView)
        XCTAssertEqual(window.contentLayoutRect.size, NSSize(width: 760, height: 500))
        XCTAssertEqual(contentView.frame.height, window.frame.height)
    }

    // testHistoryWindowDetailKeepsItsMinimumWidth
    @MainActor
    func testHistoryWindowDetailKeepsItsMinimumWidth() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let window = try XCTUnwrap(statusItem.historyWindowController?.window)
        let contentView = try XCTUnwrap(window.contentView)

        func dumpHierarchy(_ view: NSView, indent: String = "") -> String {
            var s = "\(indent)\(type(of: view)): frame=\(view.frame)\n"
            if let split = view as? NSSplitView {
                s += "\(indent)  NSSplitView arrangedSubviews count=\(split.arrangedSubviews.count), frames=\(split.arrangedSubviews.map { $0.frame })\n"
            }
            for sub in view.subviews {
                s += dumpHierarchy(sub, indent: indent + "  ")
            }
            return s
        }

        func twoPaneSplitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView, split.arrangedSubviews.count == 2 {
                return split
            }
            for sub in view.subviews {
                if let found = twoPaneSplitView(in: sub) {
                    return found
                }
            }
            return nil
        }

        guard let split = twoPaneSplitView(in: contentView) else {
            XCTFail("No split view has exactly two arranged subviews. Hierarchy:\n\(dumpHierarchy(contentView))")
            return
        }

        print("Arranged subview widths before divider move: \(split.arrangedSubviews.map { $0.frame.width })")
        split.setPosition(400, ofDividerAt: 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        print("Arranged subview widths after divider move: \(split.arrangedSubviews.map { $0.frame.width })")

        // In this hierarchy, arrangedSubviews[1] spans the full split width,
        // so the visible detail width is measured as split width minus sidebar width.
        let detailWidth = split.frame.width - split.arrangedSubviews[0].frame.width
        XCTAssertGreaterThanOrEqual(detailWidth, 460.0 - 0.5)
    }

    // testHistoryWindowKeepsItsMinimumSize
    @MainActor
    func testHistoryWindowKeepsItsMinimumSize() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude, .codex])
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let window = try XCTUnwrap(statusItem.historyWindowController?.window)
        let contentView = try XCTUnwrap(window.contentView)

        window.setContentSize(NSSize(width: 600, height: 250))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let toolbarHeight1 = contentView.frame.height - window.contentLayoutRect.height
        XCTAssertEqual(window.contentLayoutRect.size, NSSize(width: 640, height: 420))
        XCTAssertEqual(window.contentMinSize.width, 640)
        XCTAssertEqual(window.contentMinSize.height, 420 + toolbarHeight1)

        statusItem.windowHistory.selectSpan(.month)
        statusItem.selectHistoryWindowProvider(.codex)
        window.setContentSize(NSSize(width: 600, height: 250))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(window.title, "History — Codex")

        let toolbarHeight2 = contentView.frame.height - window.contentLayoutRect.height
        XCTAssertEqual(window.contentLayoutRect.size, NSSize(width: 640, height: 420))
        XCTAssertEqual(window.contentMinSize.width, 640)
        XCTAssertEqual(window.contentMinSize.height, 420 + toolbarHeight2)
    }

    // 3. testHistoryWindowClosesWithCommandWAndDeactivatesItsLoader
    @MainActor
    func testHistoryWindowClosesWithCommandWAndDeactivatesItsLoader() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        let window = try XCTUnwrap(statusItem.historyWindowController?.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(statusItem.windowHistory.isActive)

        let cmdWEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "w",
                charactersIgnoringModifiers: "w",
                isARepeat: false,
                keyCode: 13
            )
        )
        XCTAssertTrue(window.performKeyEquivalent(with: cmdWEvent))
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(statusItem.windowHistory.isActive, "Command-W close must deactivate windowHistory")
    }

    // 4. testShowHistoryWindowSelectsProviderAndSpan
    @MainActor
    func testShowHistoryWindowSelectsProviderAndSpan() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (_, coordinator, registry, clock) = try makeMultiProviderCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        statusItem.showHistoryWindow(provider: .codex, span: .week)
        XCTAssertEqual(statusItem.historyWindowProvider, .codex)
        XCTAssertEqual(statusItem.windowHistory.span, .week)
        XCTAssertTrue(statusItem.windowHistory.isActive)

        statusItem.showHistoryWindow(provider: nil, span: .day)
        XCTAssertEqual(statusItem.historyWindowProvider, statusItem.orderedProviderIDs().first)
        XCTAssertEqual(statusItem.windowHistory.span, .day)
        XCTAssertTrue(statusItem.windowHistory.isActive)

        // Since v1.3 Settings, no provider means the first provider that is on, not the first registered.
        let first = try XCTUnwrap(statusItem.orderedProviderIDs().first)
        statusItem.setProvider(first, on: false)
        statusItem.showHistoryWindow(provider: nil, span: .day)
        XCTAssertNotEqual(statusItem.historyWindowProvider, first)
        XCTAssertEqual(statusItem.historyWindowProvider, statusItem.activeProviderIDs().first)
    }

    // The Days choice (usage heatmap plan, Task 4). Days draws from the 30-day History, so choosing it loads `.month`
    // in the window's loader and leaves the popover's loader alone.
    @MainActor
    private func makeDaysStatusItem() throws -> CoordinatorStatusItem {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (_, coordinator, registry, clock) = try makeMultiProviderCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        return statusItem
    }

    @MainActor
    func testChoosingDaysLoadsTheThirtyDaySpan() throws {
        let statusItem = try makeDaysStatusItem()
        defer { statusItem.historyWindowController?.close() }
        statusItem.popoverHistory.selectSpan(.week)
        statusItem.showHistoryWindow(provider: .claude, span: .day)

        statusItem.selectHistoryWindowChoice(.days)

        XCTAssertEqual(statusItem.historyWindowChoice, .days)
        XCTAssertEqual(statusItem.windowHistory.span, .month)
        XCTAssertEqual(statusItem.popoverHistory.span, .week, "Days must not move the popover's History")
    }

    @MainActor
    func testChoosingASpanAfterDaysLeavesDays() throws {
        let statusItem = try makeDaysStatusItem()
        defer { statusItem.historyWindowController?.close() }
        statusItem.showHistoryWindow(provider: .claude, span: .day)
        statusItem.selectHistoryWindowChoice(.days)

        statusItem.selectHistoryWindowChoice(.span(.week))

        XCTAssertEqual(statusItem.historyWindowChoice, .span(.week))
        XCTAssertFalse(statusItem.historyWindowShowsDays)
        XCTAssertEqual(statusItem.windowHistory.span, .week)
    }

    // The popover always passes its own span. With Days on, reopening must still load 30 days, or the grid would be
    // built from a 24-hour History.
    @MainActor
    func testReopeningInDaysLoadsThirtyDays() throws {
        let statusItem = try makeDaysStatusItem()
        defer { statusItem.historyWindowController?.close() }
        statusItem.showHistoryWindow(provider: .claude, span: .day)
        statusItem.selectHistoryWindowChoice(.days)
        statusItem.historyWindowController?.close()
        XCTAssertFalse(statusItem.windowHistory.isActive)

        statusItem.showHistoryWindow(provider: nil, span: .day)

        XCTAssertEqual(statusItem.windowHistory.span, .month)
        XCTAssertEqual(statusItem.historyWindowChoice, .days)
        XCTAssertTrue(statusItem.windowHistory.isActive)
    }

    // 5. testCompletedReadReloadsTheOpenWindowOnly
    @MainActor
    func testCompletedReadReloadsTheOpenWindowOnly() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let exp1 = expectation(description: "first read")
        let exp2 = expectation(description: "second read")
        let count = OSAllocatedUnfairLock(initialState: 0)
        let reader = CountingHistoryReader {
            let readCount = count.withLock { value -> Int in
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
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        // Initially closed, updateUI does not trigger read
        statusItem.updateUI(states: statusItem.currentStates)
        XCTAssertEqual(reader.readCount, 0)

        // Show window -> triggers read 1
        statusItem.showHistoryWindow(provider: .claude, span: .day)
        await fulfillment(of: [exp1], timeout: 2.0)
        XCTAssertEqual(reader.readCount, 1)

        // updateUI with window open -> triggers read 2
        statusItem.updateUI(states: statusItem.currentStates)
        await fulfillment(of: [exp2], timeout: 2.0)
        XCTAssertEqual(reader.readCount, 2)

        // Close window -> deactivates windowHistory
        statusItem.historyWindowController?.close()
        statusItem.historyWindowDidClose()

        // updateUI after close -> no additional read
        statusItem.updateUI(states: statusItem.currentStates)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reader.readCount, 2)
    }

    // 6. testAppearanceReachesTheHistoryWindow
    @MainActor
    func testAppearanceReachesTheHistoryWindow() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        statusItem.selectAppearance(.dark)
        let window = try XCTUnwrap(statusItem.historyWindowController?.window)
        XCTAssertEqual(window.appearance?.bestMatch(from: [.darkAqua, .aqua]), .darkAqua)
    }

    // 7. testHistoryWindowNeverReadsAProvider
    @MainActor
    func testHistoryWindowNeverReadsAProvider() async throws {
        let pClaude = ProviderID.claude
        let pCodex = try ProviderID(validating: "codex")
        let pAG = ProviderID.antigravity

        var readers: [FakeReader] = []
        for p in [pClaude, pCodex, pAG] {
            let desc = try ReaderDescriptor(
                provider: p,
                presentation: ProviderPresentation(displayName: p.rawValue, compactLabel: String(p.rawValue.prefix(2)), accessibilityName: p.rawValue, corePool: nil),
                source: try SourceID(validating: "\(p.rawValue).test"),
                sourceDisplayName: "\(p.rawValue) Test",
                cost: .free,
                pollInterval: 300,
                minimumInterval: 30
            )
            let fake = FakeReader(descriptor: desc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
            readers.append(fake)
        }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)
        let sleeper = TestSleeper()
        let registry = try ProviderRegistry(readers: readers, pinned: [pClaude, pCodex, pAG])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: RecordingDiagnostics()
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        XCTAssertTrue(statusItem.windowHistory.isActive, "Window history must be active")
        statusItem.windowHistory.selectSpan(.week)
        statusItem.windowHistory.selectSpan(.month)
        statusItem.updateUI(states: statusItem.currentStates)
        statusItem.updateUI(states: statusItem.currentStates)

        try? await Task.sleep(nanoseconds: 500_000_000)

        for fake in readers {
            XCTAssertEqual(fake.readCount, 0, "\(fake.descriptor.provider) must never be polled by the history window")
        }
    }

    // 7b. testTwoLoadersStayIndependent
    @MainActor
    func testTwoLoadersStayIndependent() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let reader = BlockingHistoryReader()
        let emptyRead = UsageHistoryRead(
            folder: .present,
            hasRecording: true,
            samples: [],
            recordingStartedAt: nil,
            skippedLines: 0,
            unreadableFiles: 0
        )
        reader.queueResult(emptyRead)
        reader.queueResult(emptyRead)

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            historyReader: reader,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        var windowStates: [HistoryState] = []
        var popoverStates: [HistoryState] = []
        var cancellables: Set<AnyCancellable> = []

        statusItem.windowHistory.$state
            .sink { windowStates.append($0) }
            .store(in: &cancellables)

        statusItem.popoverHistory.$state
            .sink { popoverStates.append($0) }
            .store(in: &cancellables)

        statusItem.showHistoryWindow(provider: .claude, span: .week)
        statusItem.selectPopoverView(.history)

        // Close popover
        statusItem.selectPopoverView(.quota)
        let popoverCountAtClose = popoverStates.count

        // Release blocked initial reads
        reader.releaseAll()
        try await Task.sleep(nanoseconds: 100_000_000)

        // Queue unblocked reload and call updateUI
        reader.queueResult(emptyRead, block: false)
        statusItem.updateUI(states: statusItem.currentStates)
        try await Task.sleep(nanoseconds: 100_000_000)

        guard case .loaded(let winHistory) = statusItem.windowHistory.state else {
            XCTFail("Expected windowHistory to be .loaded, got \(statusItem.windowHistory.state)")
            return
        }
        XCTAssertEqual(winHistory.span, .week)
        XCTAssertEqual(popoverStates.count, popoverCountAtClose)
        XCTAssertTrue(statusItem.windowHistory.isActive)
    }

    // 7c. testHistoryInputsCarrySessionPolicy
    @MainActor
    func testHistoryInputsCarrySessionPolicy() throws {
        let pool = try QuotaPool(validating: "claude.sub")
        let claudeDesc = try ReaderDescriptor(
            provider: .claude,
            presentation: ProviderPresentation(
                displayName: "Claude",
                compactLabel: "Cl",
                accessibilityName: "Claude",
                corePool: pool,
                showsInactiveSessionWhenAbsent: true
            ),
            source: try SourceID(validating: "claude.test"),
            sourceDisplayName: "Claude Test",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )
        let codexDesc = try ReaderDescriptor(
            provider: .codex,
            presentation: ProviderPresentation(
                displayName: "Codex",
                compactLabel: "CX",
                accessibilityName: "Codex",
                corePool: pool,
                showsInactiveSessionWhenAbsent: false
            ),
            source: try SourceID(validating: "codex.test"),
            sourceDisplayName: "Codex Test",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )
        let fakeClaude = FakeReader(descriptor: claudeDesc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let fakeCodex = FakeReader(descriptor: codexDesc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let registry = try ProviderRegistry(readers: [fakeClaude, fakeCodex], pinned: [.claude, .codex])

        let inputs = CoordinatorStatusItem.historyInputs(for: registry)
        let claudeInput = try XCTUnwrap(inputs.registered.first { $0.provider == .claude })
        XCTAssertTrue(claudeInput.sessionAbsentMeansInactive)

        let codexInput = try XCTUnwrap(inputs.registered.first { $0.provider == .codex })
        XCTAssertFalse(codexInput.sessionAbsentMeansInactive)

        for descriptor in KnownProviders.descriptors {
            let knownInput = try XCTUnwrap(inputs.known.first { $0.provider == descriptor.provider })
            XCTAssertEqual(
                knownInput.sessionAbsentMeansInactive,
                descriptor.presentation.showsInactiveSessionWhenAbsent,
                "Known provider \(descriptor.provider) session policy must match descriptor"
            )
        }
    }

    // 8. testRealSamplesReachTheWindowWithExplanations
    @MainActor
    func testRealSamplesReachTheWindowWithExplanations() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryWindowTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let writer = FileUsageSampleLog(directory: tempDir)
        let reader = FileUsageHistoryReader(directory: tempDir)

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
        let sFail1 = UsageSample(v: 1, t: now.addingTimeInterval(-200), provider: .claude, outcome: "transport")
        let sFail2 = UsageSample(v: 1, t: now.addingTimeInterval(-100), provider: .claude, outcome: "transport")

        try writer.append(s1)
        try writer.append(s2)
        try writer.append(s3)
        try writer.append(sFail1)
        try writer.append(sFail2)

        let desc = try ReaderDescriptor(
            provider: .claude,
            presentation: ProviderPresentation(displayName: "Claude", compactLabel: "Cl", accessibilityName: "Claude", corePool: pool),
            source: try SourceID(validating: "claude.test"),
            sourceDisplayName: "Claude Test",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )
        let fake = FakeReader(descriptor: desc, behaviour: .succeed(ProviderReading(windows: [], pools: [])))
        let reg = try ProviderRegistry(readers: [fake], pinned: [.claude])
        let coord = try UsageCoordinator(
            registry: reg,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            sampleLog: writer,
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coord,
            registry: reg,
            clock: clock,
            historyReader: reader,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        let exp = expectation(description: "history loaded")
        var cancellables: Set<AnyCancellable> = []
        statusItem.windowHistory.$state
            .sink { state in
                if case .loaded = state { exp.fulfill() }
            }
            .store(in: &cancellables)

        statusItem.showHistoryWindow(provider: .claude, span: .day)
        wait(for: [exp], timeout: 2.0)

        guard case .loaded(let history) = statusItem.windowHistory.state else {
            XCTFail("Expected .loaded")
            return
        }

        let claudeHistory = try XCTUnwrap(history.providers.first { $0.provider == .claude })
        let hasTransportFailure = claudeHistory.explanations.contains { exp in
            if case let .failures(outcome, count, _, _) = exp {
                return outcome == "transport" && count == 2
            }
            return false
        }
        XCTAssertTrue(hasTransportFailure, "Claude's explanations should contain transport failures with count 2: \(claudeHistory.explanations)")
    }

    // A withdrawn reading followed by a cancelled refresh, or a provider turned off and on, leaves `lastGood` nil
    // with `lastSuccess` set and the status idle. "No reading yet" then sat beside "Last successful read 15s ago"
    // (Fable P3-1, 7 Oct 2026). Neither path knows why the numbers went, so the words name no cause.
    @MainActor
    func testWithdrawnReadingAfterAnEarlierReadIsNotNoReadingYet() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_006)
        let (_, coordinator, registry, clock) = try makeMultiProviderCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        let state = RenderProbe.antigravityWithdrawnIdleState(now: now)
        XCTAssertNil(state.lastGood)
        XCTAssertNotNil(state.lastSuccess)
        statusItem.updateUI(states: [.antigravity: state])

        let settings = statusItem.settingsConnection(for: .antigravity, now: now)
        XCTAssertEqual(settings.statusTitle, "No current reading")
        XCTAssertEqual(settings.statusDetail, "Waiting for the next read.")
        let card = statusItem.popoverProviders().first { $0.provider == .antigravity }
        XCTAssertEqual(card?.statusBlock?.title, "No current reading")
        XCTAssertEqual(card?.statusBlock?.detail, "Waiting for the next read.")
    }

    // Test 5: Red first. settingsConnection(for:now:) states, actions and next check floors
    @MainActor
    func testSettingsConnectionViewModelStatesAndNextCheck() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_006)
        let (_, coordinator, registry, clock) = try makeMultiProviderCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        // 1. Never read -> "None yet" / "Not yet", "No reading yet" block, no earlier problem
        statusItem.updateUI(states: [.claude: ProviderState(status: .idle)])
        let vm1 = statusItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(vm1.lastSuccessfulSource, "None yet")
        XCTAssertEqual(vm1.lastSuccessfulRead, "Not yet")
        XCTAssertEqual(vm1.statusTitle, "No reading yet")
        XCTAssertEqual(vm1.statusDetail, "Waiting for usage data.")
        XCTAssertNil(vm1.statusHint)
        XCTAssertNil(vm1.earlierProblem)
        XCTAssertNil(vm1.details)

        // 2. Idle with a current restored reading -> "Waiting for the next check" and "Last answered by" naming restored source
        let makeSnapshot = { (readAt: Date) throws -> ProviderSnapshot in
            let reading = try ProviderReading(
                windows: [
                    UsageWindow(
                        id: try WindowID(validating: "claude.five-hour"),
                        pool: try QuotaPool(validating: "main"),
                        period: .session,
                        displayLabel: "5h",
                        used: try Percentage(used: 20),
                        resetsAt: now.addingTimeInterval(3600)
                    )
                ],
                pools: []
            )
            return ProviderSnapshot(
                provider: .claude,
                reading: reading,
                source: try SourceID(validating: "desktop"),
                sourceDisplayName: "Claude Desktop",
                readAt: readAt
            )
        }
        let restoredSnapshot = try makeSnapshot(now.addingTimeInterval(-300))
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: restoredSnapshot, status: .idle)])
        let vm2 = statusItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(vm2.statusTitle, "Waiting for the next check")
        XCTAssertEqual(vm2.lastSuccessfulSource, "Claude Desktop")
        XCTAssertEqual(vm2.lastSuccessfulRead, "5m ago")
        XCTAssertNil(vm2.earlierProblem)

        // 3. Idle with a 31-minute-old reading -> "Reading expired" block
        let expiredSnapshot = try makeSnapshot(now.addingTimeInterval(-1860))
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: expiredSnapshot, status: .idle)])
        let vm3 = statusItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(vm3.statusTitle, "Reading expired")
        XCTAssertEqual(vm3.statusDetail, "The cached usage reading has expired.")
        XCTAssertEqual(vm3.statusHint, "Refresh to fetch current usage.")

        // 4. Refreshing -> refreshing block
        statusItem.updateUI(states: [.claude: ProviderState(status: .refreshing)])
        let vm4 = statusItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(vm4.statusTitle, "Refreshing usage…")
        XCTAssertEqual(vm4.statusDetail, "Updating quota from provider.")

        // 5. Live -> "Working"
        let liveSnapshot = try makeSnapshot(now.addingTimeInterval(-60))
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: liveSnapshot, status: .live)])
        let vm5 = statusItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(vm5.statusTitle, "Working")
        XCTAssertNil(vm5.statusDetail)
        XCTAssertNil(vm5.statusHint)

        // 6. Live after an earlier transport failure -> earlier problem with that time, title and transport action
        let failureTime = now.addingTimeInterval(-600)
        let earlierFailure = ProviderFailureRecord(at: failureTime, cause: .transport, detail: "connect: network unreachable")
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: liveSnapshot, status: .live, lastCompleted: now.addingTimeInterval(-60), lastFailure: earlierFailure)])
        let vm6 = statusItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(vm6.statusTitle, "Working")
        let earlier = try XCTUnwrap(vm6.earlierProblem)
        XCTAssertEqual(earlier.title, "Read failed")
        XCTAssertEqual(earlier.action, CoordinatorStatusItem.failureAction(cause: .transport, provider: .claude, displayName: "Claude"))
        XCTAssertEqual(earlier.footnote, "Since Quota Finch started")
        XCTAssertEqual(vm6.details, "connect: network unreachable")

        // 7. Failing now with a transport cause: title matches the popover; detail matches except for its shortened
        // Claude transport sentence; Settings hint is the transport action; no earlier problem
        let failNow = now
        let currentFailure = ProviderFailureRecord(at: failNow, cause: .transport, detail: "connection refused")
        statusItem.updateUI(states: [.claude: ProviderState(status: .failed("connection refused"), lastCompleted: failNow, lastFailure: currentFailure)])
        let vm7 = statusItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(vm7.statusTitle, "Read failed")
        XCTAssertEqual(vm7.statusDetail, "connection refused")
        XCTAssertEqual(vm7.statusHint, CoordinatorStatusItem.failureAction(cause: .transport, provider: .claude, displayName: "Claude"))
        XCTAssertNil(vm7.earlierProblem)
        XCTAssertEqual(vm7.details, "connection refused")

        // 8. Antigravity failing with lastGood nil and lastCompleted set -> "None yet" / "Not yet"
        let agyFailure = ProviderFailureRecord(at: failNow, cause: .transport, detail: "not running")
        statusItem.updateUI(states: [.antigravity: ProviderState(lastGood: nil, status: .failed("not running"), lastCompleted: failNow, lastFailure: agyFailure)])
        let vm8 = statusItem.settingsConnection(for: .antigravity, now: now)
        XCTAssertEqual(vm8.lastSuccessfulSource, "None yet")
        XCTAssertEqual(vm8.lastSuccessfulRead, "Not yet")

        // 8b. Held reading that has since failed -> retains lastGood source and relative age, status title "Read failed"
        let currentFailure8b = ProviderFailureRecord(at: now, cause: .transport, detail: "temporary outage")
        statusItem.updateUI(states: [.claude: ProviderState(
            lastGood: liveSnapshot,
            status: .failed("temporary outage"),
            lastCompleted: now,
            lastFailure: currentFailure8b
        )])
        let vm8b = statusItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(vm8b.lastSuccessfulSource, "Claude Desktop")
        XCTAssertEqual(vm8b.lastSuccessfulRead, "1m ago")
        XCTAssertEqual(vm8b.statusTitle, "Read failed")

        // Next check test cases:
        let cal = Calendar(identifier: .gregorian)
        var comp = cal.dateComponents([.year, .month, .day], from: now)
        comp.hour = 10
        comp.minute = 0
        comp.second = 6
        let t10_00_06 = try XCTUnwrap(cal.date(from: comp))

        // 429 with notBefore 15:00 and nextAttemptAt nil -> "No earlier than 15:00"
        comp.hour = 15
        comp.minute = 0
        comp.second = 0
        let t15_00 = try XCTUnwrap(cal.date(from: comp))
        statusItem.updateUI(states: [.claude: ProviderState(status: .rateLimited(until: t15_00), nextAttemptAt: nil, notBefore: t15_00)])
        let vmNext1 = statusItem.settingsConnection(for: .claude, now: t10_00_06)
        XCTAssertEqual(vmNext1.nextCheck, "No earlier than 15:00")
        XCTAssertEqual(vmNext1.checkInterval, "Every 5 minutes")

        // The same floor and deadline rendered in two pinned zones. The zone is applied per call, not
        // cached in the formatter, so a Mac that changes zone while Quota Finch runs shows the new
        // clock time at the next render. Brisbane has no DST, so the two renders always differ.
        let brisbane = try XCTUnwrap(TimeZone(identifier: "Australia/Brisbane"))
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let hhmm = { (date: Date, zone: TimeZone) -> String in
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = zone
            f.dateFormat = "HH:mm"
            return f.string(from: date)
        }
        let vmNext1Brisbane = statusItem.settingsConnection(for: .claude, now: t10_00_06, timeZone: brisbane)
        let vmNext1UTC = statusItem.settingsConnection(for: .claude, now: t10_00_06, timeZone: utc)
        XCTAssertEqual(vmNext1Brisbane.nextCheck, "No earlier than \(hhmm(t15_00, brisbane))")
        XCTAssertEqual(vmNext1UTC.nextCheck, "No earlier than \(hhmm(t15_00, utc))")
        XCTAssertNotEqual(vmNext1Brisbane.nextCheck, vmNext1UTC.nextCheck)
        let waitBrisbane = CoordinatorStatusItem.failureAction(cause: .rateLimited(until: t15_00), provider: .claude, displayName: "Claude", timeZone: brisbane)
        let waitUTC = CoordinatorStatusItem.failureAction(cause: .rateLimited(until: t15_00), provider: .claude, displayName: "Claude", timeZone: utc)
        XCTAssertEqual(waitBrisbane, "Quota Finch waits until \(hhmm(t15_00, brisbane)), as Claude asked. It checks again after that.")
        XCTAssertNotEqual(waitBrisbane, waitUTC)

        // Startup transport failure with lastAttempt 10:00:00 and nextAttemptAt 10:00:06 under a 30s minInterval -> 24-second floor -> nil
        comp.hour = 10
        comp.minute = 0
        comp.second = 0
        let t10_00_00 = try XCTUnwrap(cal.date(from: comp))
        statusItem.updateUI(states: [.claude: ProviderState(status: .failed("transport"), nextAttemptAt: t10_00_06, lastAttempt: t10_00_00)])
        let vmNext2 = statusItem.settingsConnection(for: .claude, now: t10_00_06)
        XCTAssertNil(vmNext2.nextCheck)

        // Backoff at 10:07:00 and no other gate -> "No earlier than 10:07"
        comp.hour = 10
        comp.minute = 7
        comp.second = 0
        let t10_07_00 = try XCTUnwrap(cal.date(from: comp))
        statusItem.updateUI(states: [.claude: ProviderState(status: .failed("transport"), nextAttemptAt: t10_07_00)])
        let vmNext3 = statusItem.settingsConnection(for: .claude, now: t10_00_06)
        XCTAssertEqual(vmNext3.nextCheck, "No earlier than 10:07")

        // lastAttempt 10:00:00, lastCompleted 10:00:10, nextAttemptAt 10:00:15, now 10:00:16 -> nil
        comp.hour = 10
        comp.minute = 0
        comp.second = 10
        let t10_00_10 = try XCTUnwrap(cal.date(from: comp))
        comp.second = 15
        let t10_00_15 = try XCTUnwrap(cal.date(from: comp))
        comp.second = 16
        let t10_00_16 = try XCTUnwrap(cal.date(from: comp))
        statusItem.updateUI(states: [.claude: ProviderState(status: .failed("transport"), nextAttemptAt: t10_00_15, lastAttempt: t10_00_00, lastCompleted: t10_00_10)])
        let vmNext4 = statusItem.settingsConnection(for: .claude, now: t10_00_16)
        XCTAssertNil(vmNext4.nextCheck)

        // No gates -> nextCheck == nil and checkInterval == "Every 5 minutes"
        statusItem.updateUI(states: [.claude: ProviderState(status: .idle)])
        let vmNext5 = statusItem.settingsConnection(for: .claude, now: t10_00_06)
        XCTAssertNil(vmNext5.nextCheck)
        XCTAssertEqual(vmNext5.checkInterval, "Every 5 minutes")

        // Sleep with automatic reads paused -> "Paused while the Mac sleeps"
        let sleepItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            systemSleepState: SystemSleepState(initiallySleeping: true),
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        let vmNext6 = sleepItem.settingsConnection(for: .claude, now: t10_00_06)
        XCTAssertEqual(vmNext6.nextCheck, "Paused while the Mac sleeps")

        // Unregistered provider -> explicit "Not configured" state (CODEX-IMPL-REVIEW P3)
        let unregisteredID = try ProviderID(validating: "unregistered")
        let vmUnregistered = statusItem.settingsConnection(for: unregisteredID, now: now)
        XCTAssertEqual(vmUnregistered.statusTitle, "Not configured")
        XCTAssertEqual(vmUnregistered.checkInterval, "—")
        XCTAssertNil(vmUnregistered.nextCheck)
        XCTAssertEqual(vmUnregistered.lastSuccessfulSource, "None yet")
        XCTAssertEqual(vmUnregistered.lastSuccessfulRead, "Not yet")
        XCTAssertNil(vmUnregistered.statusDetail)
        XCTAssertNil(vmUnregistered.statusHint)
        XCTAssertFalse(vmUnregistered.isWarning)
        XCTAssertNil(vmUnregistered.earlierProblem)
        XCTAssertNil(vmUnregistered.details)
    }

    // Popover Claude failure sentence (plan 2026-10-03-popover-claude-failure-sentence.md): the popover drops the
    // helper's step name from a Claude transport failure; Settings keeps it.
    private func failedState(_ message: String, cause: ProviderFailureCause = .transport, at now: Date) -> ProviderState {
        ProviderState(
            status: .failed(message),
            lastCompleted: now,
            lastFailure: ProviderFailureRecord(at: now, cause: cause, detail: message)
        )
    }

    private func popoverDetail(_ statusItem: CoordinatorStatusItem, _ provider: ProviderID) -> String? {
        statusItem.popoverProviders().first { $0.provider == provider }?.statusBlock?.detail
    }

    func testPopoverShowsClaudeTransportSentenceOnly() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude, .codex])

        statusItem.updateUI(states: [.claude: failedState(
            "claude_desktop_organizations_transport: Network request failed: offline (-1009)", at: now)])
        let block = try XCTUnwrap(statusItem.popoverProviders().first { $0.provider == .claude }?.statusBlock)
        XCTAssertEqual(block.detail, "Network request failed: offline (-1009)")
        XCTAssertEqual(block.title, "Read failed")
        XCTAssertEqual(block.hint, "Could not retrieve usage.")
        XCTAssertTrue(block.isWarning)

        statusItem.updateUI(states: [.claude: failedState(
            "claude_desktop_usage_transport: Network request failed: host not found (-1003)", at: now)])
        XCTAssertEqual(popoverDetail(statusItem, .claude), "Network request failed: host not found (-1003)")
    }

    func testSettingsKeepsClaudeTransportStepName() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude, .codex])
        let message = "claude_desktop_organizations_transport: Network request failed: offline (-1009)"

        statusItem.updateUI(states: [.claude: failedState(message, at: now)])
        let settings = statusItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(settings.statusDetail, message)
        XCTAssertEqual(settings.details, message)
    }

    func testPopoverKeepsBareClaudeStepName() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude, .codex])

        statusItem.updateUI(states: [.claude: failedState("claude_desktop_usage_route", at: now)])
        XCTAssertEqual(popoverDetail(statusItem, .claude), "claude_desktop_usage_route")
    }

    /// A Cloudflare challenge reads as a sentence on the card. Settings keeps the step name (Mark, 12 Nov 2026).
    func testPopoverSaysCloudflareChallengeInWords() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude, .codex])
        for token in ["claude_desktop_organizations_cloudflare_challenge", "claude_desktop_usage_cloudflare_challenge"] {
            statusItem.updateUI(states: [.claude: failedState(token, at: now)])
            XCTAssertEqual(popoverDetail(statusItem, .claude), "Cloudflare blocked the request. A VPN can cause this.", token)
            let settings = statusItem.settingsConnection(for: .claude, now: now)
            XCTAssertEqual(settings.statusDetail, token)
            XCTAssertEqual(settings.details, token)
        }
    }

    func testPopoverKeepsClaudeMessageWhenSentenceIsNotFormatterText() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude, .codex])

        statusItem.updateUI(states: [.claude: failedState("claude_desktop_usage_transport: something else", at: now)])
        XCTAssertEqual(popoverDetail(statusItem, .claude), "claude_desktop_usage_transport: something else")
    }

    func testPopoverKeepsCodexSentence() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude, .codex])

        statusItem.updateUI(states: [.codex: failedState("Network request failed: offline (-1009)", at: now)])
        XCTAssertEqual(popoverDetail(statusItem, .codex), "Network request failed: offline (-1009)")
    }

    // Test 7: Guard. Popover status-block rendering remains identical
    func testPopoverStatusBlockRenderingGuard() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (coordinator, registry, clock, _, _, _) = try makeCoordinator(now: now)
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        // Unavailable block
        statusItem.updateUI(states: [.claude: ProviderState(status: .unavailable(.endpointNotFound))])
        let p1 = statusItem.popoverProviders().first
        XCTAssertEqual(p1?.statusBlock?.title, "Endpoint not found")
        XCTAssertEqual(p1?.statusBlock?.detail, "Endpoint not found")
        XCTAssertEqual(p1?.statusBlock?.hint, "Refresh. The endpoint was not found.")

        // Rate limited block
        let until = now.addingTimeInterval(45)
        statusItem.updateUI(states: [.claude: ProviderState(status: .rateLimited(until: until))])
        let p2 = statusItem.popoverProviders().first
        XCTAssertEqual(p2?.statusBlock?.title, "Rate limited")
        XCTAssertEqual(p2?.statusBlock?.detail, "Retrying in 45s")

        // Failed block
        statusItem.updateUI(states: [.claude: ProviderState(status: .failed("Server error"))])
        let p3 = statusItem.popoverProviders().first
        XCTAssertEqual(p3?.statusBlock?.title, "Read failed")
        XCTAssertEqual(p3?.statusBlock?.detail, "Server error")
        XCTAssertEqual(p3?.statusBlock?.hint, "Could not retrieve usage.")

        // No reading yet block
        statusItem.updateUI(states: [.claude: ProviderState(status: .idle)])
        let p4 = statusItem.popoverProviders().first
        XCTAssertEqual(p4?.statusBlock?.title, "No reading yet")
        XCTAssertEqual(p4?.statusBlock?.detail, "Waiting for usage data.")

        // Refreshing block
        statusItem.updateUI(states: [.claude: ProviderState(status: .refreshing)])
        let p5 = statusItem.popoverProviders().first
        XCTAssertEqual(p5?.statusBlock?.title, "Refreshing usage…")
        XCTAssertEqual(p5?.statusBlock?.detail, "Updating quota from provider.")
    }

    func testFourthProviderWithDeclaredCorePoolGetsCoreGrid() throws {
        let clock = TestWallClock(Date(timeIntervalSince1970: 1_700_000_000))
        let acmeProvider = try ProviderID(validating: "acme")
        let planPool = try QuotaPool(validating: "acme.plan")
        let extraPool = try QuotaPool(validating: "acme.extra")

        let desc = try ReaderDescriptor(
            provider: acmeProvider,
            presentation: ProviderPresentation(
                displayName: "Acme",
                compactLabel: "AC",
                accessibilityName: "Acme",
                corePool: planPool
            ),
            source: try SourceID(validating: "acme.usage"),
            sourceDisplayName: "Acme Source",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )

        let sessionWin = try UsageWindow(
            id: try WindowID(validating: "acme.session"),
            pool: planPool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 20),
            resetsAt: clock.now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let weeklyWin = try UsageWindow(
            id: try WindowID(validating: "acme.weekly"),
            pool: planPool,
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 40),
            resetsAt: clock.now.addingTimeInterval(86400 * 5),
            semantics: .fixedBoundary
        )
        let extraWin = try UsageWindow(
            id: try WindowID(validating: "acme.extra.weekly"),
            pool: extraPool,
            period: .weekly,
            displayLabel: "extra",
            used: try Percentage(used: 10),
            resetsAt: clock.now.addingTimeInterval(86400 * 5),
            semantics: .fixedBoundary
        )

        let reading = try ProviderReading(
            windows: [sessionWin, weeklyWin, extraWin],
            pools: [
                QuotaPoolInfo(pool: planPool, displayName: "Acme Plan"),
                QuotaPoolInfo(pool: extraPool, displayName: "Acme Extra")
            ]
        )

        let reader = StatusCountingFakeReader(descriptor: desc, reading: reading)
        let registry = try ProviderRegistry(readers: [reader], pinned: [acmeProvider])

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let snap = ProviderSnapshot(
            provider: acmeProvider,
            reading: reading,
            source: desc.source,
            sourceDisplayName: desc.sourceDisplayName,
            readAt: clock.now
        )
        statusItem.updateUI(states: [acmeProvider: ProviderState(lastGood: snap, status: .live)])

        let popover = statusItem.popoverProviders()
        XCTAssertEqual(popover.count, 1)
        let acmeVM = try XCTUnwrap(popover.first)
        XCTAssertEqual(acmeVM.coreWindows.count, 2)
        XCTAssertEqual(acmeVM.secondaryPools.count, 1)
        XCTAssertEqual(acmeVM.secondaryPools.first?.pool, extraPool)
    }

    func testProviderWithoutCorePoolKeepsUnmappedLayout() throws {
        let clock = TestWallClock(Date(timeIntervalSince1970: 1_700_000_000))
        let acmeProvider = try ProviderID(validating: "acme")
        let planPool = try QuotaPool(validating: "acme.plan")
        let extraPool = try QuotaPool(validating: "acme.extra")

        let desc = try ReaderDescriptor(
            provider: acmeProvider,
            presentation: ProviderPresentation(
                displayName: "Acme",
                compactLabel: "AC",
                accessibilityName: "Acme",
                corePool: nil
            ),
            source: try SourceID(validating: "acme.usage"),
            sourceDisplayName: "Acme Source",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 30
        )

        let sessionWin = try UsageWindow(
            id: try WindowID(validating: "acme.session"),
            pool: planPool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 20),
            resetsAt: clock.now.addingTimeInterval(3600),
            semantics: .fixedBoundary
        )
        let weeklyWin = try UsageWindow(
            id: try WindowID(validating: "acme.weekly"),
            pool: planPool,
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 40),
            resetsAt: clock.now.addingTimeInterval(86400 * 5),
            semantics: .fixedBoundary
        )
        let extraWin = try UsageWindow(
            id: try WindowID(validating: "acme.extra.weekly"),
            pool: extraPool,
            period: .weekly,
            displayLabel: "extra",
            used: try Percentage(used: 10),
            resetsAt: clock.now.addingTimeInterval(86400 * 5),
            semantics: .fixedBoundary
        )

        let reading = try ProviderReading(
            windows: [sessionWin, weeklyWin, extraWin],
            pools: [
                QuotaPoolInfo(pool: planPool, displayName: "Acme Plan"),
                QuotaPoolInfo(pool: extraPool, displayName: "Acme Extra")
            ]
        )

        let reader = StatusCountingFakeReader(descriptor: desc, reading: reading)
        let registry = try ProviderRegistry(readers: [reader], pinned: [acmeProvider])

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        let snap = ProviderSnapshot(
            provider: acmeProvider,
            reading: reading,
            source: desc.source,
            sourceDisplayName: desc.sourceDisplayName,
            readAt: clock.now
        )
        statusItem.updateUI(states: [acmeProvider: ProviderState(lastGood: snap, status: .live)])

        let popover = statusItem.popoverProviders()
        XCTAssertEqual(popover.count, 1)
        let acmeVM = try XCTUnwrap(popover.first)
        XCTAssertEqual(acmeVM.coreWindows.count, 0)
        XCTAssertTrue(statusItem.isPoolExpanded(provider: acmeProvider, pool: planPool))
        XCTAssertTrue(statusItem.isPoolExpanded(provider: acmeProvider, pool: extraPool))
    }

    func testCreditBalanceTextFormatting() {
        let locale = Locale(identifier: "en_US")
        XCTAssertEqual(CoordinatorStatusItem.creditBalanceText("514.4048152500", locale: locale), "515")
        XCTAssertEqual(CoordinatorStatusItem.creditBalanceText("0.0000000001", locale: locale), "1")
        XCTAssertEqual(CoordinatorStatusItem.creditBalanceText("0", locale: locale), "0")
        XCTAssertEqual(CoordinatorStatusItem.creditBalanceText("12345.5", locale: locale), "12,346")
        XCTAssertNil(CoordinatorStatusItem.creditBalanceText("invalid", locale: locale))
    }

    func testCodexCardKeepsCreditsThroughAFailedReadWithItsAge() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.codex])

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/codex-oauth-usage.json")
        let rawFixture = try Data(contentsOf: fixtureURL)
        var jsonStr = String(data: rawFixture, encoding: .utf8)!
        jsonStr = jsonStr.replacingOccurrences(of: "437.2857137500", with: "514.4048152500")
        let fixtureData = jsonStr.data(using: .utf8)!
        let scope = CredentialFingerprint(of: SecretString("acc_synthetic_test_account_0001"))
        let reading = try CodexUsageDecoder.decode(fixtureData, expectedAccountScope: scope)

        let sourceID = try SourceID(validating: "codex.oauth")
        let snapshot = ProviderSnapshot(
            provider: .codex,
            reading: reading,
            source: sourceID,
            sourceDisplayName: "Codex",
            readAt: now
        )

        // Live state: card shows creditsText
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: snapshot, status: .live)])
        let providers = statusItem.popoverProviders()
        let codexVM = try XCTUnwrap(providers.first { $0.provider == .codex })
        XCTAssertEqual(codexVM.creditsText, "515")

        // Failure state: the balance stays, with the age of the read it came from on the card (Mark, 7 Oct 2026).
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: snapshot, status: .failed("Transport error"))])
        let failProviders = statusItem.popoverProviders()
        let failCodexVM = try XCTUnwrap(failProviders.first { $0.provider == .codex })
        XCTAssertEqual(failCodexVM.creditsText, "515")
        XCTAssertEqual(failCodexVM.headerAgeText, "Last successful read less than 1m ago")
    }

    func testCodexCardKeepsCreditsOnExpiredSnapshotWithItsAge() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.codex])

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/codex-oauth-usage.json")
        let rawFixture = try Data(contentsOf: fixtureURL)
        var jsonStr = String(data: rawFixture, encoding: .utf8)!
        jsonStr = jsonStr.replacingOccurrences(of: "437.2857137500", with: "514.4048152500")
        let fixtureData = jsonStr.data(using: .utf8)!
        let scope = CredentialFingerprint(of: SecretString("acc_synthetic_test_account_0001"))
        let reading = try CodexUsageDecoder.decode(fixtureData, expectedAccountScope: scope)

        let sourceID = try SourceID(validating: "codex.oauth")
        let expiredSnapshot = ProviderSnapshot(
            provider: .codex,
            reading: reading,
            source: sourceID,
            sourceDisplayName: "Codex",
            readAt: now.addingTimeInterval(-1801)
        )

        // Expired snapshot with status .live: the balance stays, with its age (Mark, 7 Oct 2026).
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: expiredSnapshot, status: .live)])
        let providers = statusItem.popoverProviders()
        let codexVM = try XCTUnwrap(providers.first { $0.provider == .codex })
        XCTAssertEqual(codexVM.creditsText, "515")
        XCTAssertEqual(codexVM.headerAgeText, "Last successful read 30m ago")
    }

    func testCodexSettingsKeepsCreditsThroughFailureAndStaleness() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.codex])

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/codex-oauth-usage.json")
        let rawFixture = try Data(contentsOf: fixtureURL)
        var jsonStr = String(data: rawFixture, encoding: .utf8)!
        jsonStr = jsonStr.replacingOccurrences(of: "437.2857137500", with: "514.4048152500")
        let fixtureData = jsonStr.data(using: .utf8)!
        let scope = CredentialFingerprint(of: SecretString("acc_synthetic_test_account_0001"))
        let reading = try CodexUsageDecoder.decode(fixtureData, expectedAccountScope: scope)

        let sourceID = try SourceID(validating: "codex.oauth")
        let snapshot = ProviderSnapshot(
            provider: .codex,
            reading: reading,
            source: sourceID,
            sourceDisplayName: "Codex",
            readAt: now
        )

        // Current live snapshot: settings shows "515"
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: snapshot, status: .live)])
        let liveConn = statusItem.settingsConnection(for: .codex, now: now)
        XCTAssertEqual(liveConn.creditsText, "515")

        // Failure state: the balance stays; "Last successful read" sits two rows above it (Mark, 7 Oct 2026).
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: snapshot, status: .failed("Transport error"))])
        let failConn = statusItem.settingsConnection(for: .codex, now: now)
        XCTAssertEqual(failConn.creditsText, "515")

        // Stale snapshot (1801 s old with status .idle): the balance stays.
        let staleSnapshot = ProviderSnapshot(
            provider: .codex,
            reading: reading,
            source: sourceID,
            sourceDisplayName: "Codex",
            readAt: now.addingTimeInterval(-1801)
        )
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: staleSnapshot, status: .idle)])
        let staleConn = statusItem.settingsConnection(for: .codex, now: now)
        XCTAssertEqual(staleConn.creditsText, "515")
        XCTAssertEqual(staleConn.lastSuccessfulRead, "30m ago")
    }

    /// Never read, then a failure: no reading, so no balance on the card or in Settings.
    func testCodexNeverReadFailureShowsNoCredits() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.codex])
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: nil, status: .failed("Transport error"))])
        let codexVM = try XCTUnwrap(statusItem.popoverProviders().first { $0.provider == .codex })
        XCTAssertNil(codexVM.creditsText)
        XCTAssertNil(statusItem.settingsConnection(for: .codex, now: now).creditsText)
    }

    // MARK: - Free rate-limit resets display

    func testFreeResetsFormattingDesign5RowsAtBrisbaneAndUTC() throws {
        let now = Date(timeIntervalSince1970: 1_786_000_000) // Well before Nov 2026
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!
        let utc = TimeZone(identifier: "UTC")!

        let d1 = Date(timeIntervalSince1970: 1794004382.770) // 2026-11-06T22:33:02.770Z
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = brisbane
        let d2 = cal.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 9, minute: 0))!

        // Row 1: nil (not attempted)
        XCTAssertNil(CoordinatorStatusItem.freeResetsCardText(nil, now: now, timeZone: brisbane))
        XCTAssertNil(CoordinatorStatusItem.freeResetsSettingsText(nil, now: now, timeZone: brisbane))

        // Row 2: one live reset
        let singleLive = FreeResets.available(expiries: [d1])

        XCTAssertEqual(
            CoordinatorStatusItem.freeResetsCardText(singleLive, now: now, timeZone: brisbane),
            "1, expires 7 Nov"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.freeResetsCardText(singleLive, now: now, timeZone: utc),
            "1, expires 6 Nov"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.freeResetsSettingsText(singleLive, now: now, timeZone: brisbane),
            "1, expires 7 Nov 2026, 08:33 GMT+10"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.freeResetsSettingsText(singleLive, now: now, timeZone: utc),
            "1, expires 6 Nov 2026, 22:33 GMT"
        )

        // Row 3: several live resets
        let multipleLive = FreeResets.available(expiries: [d1, d2])
        XCTAssertEqual(
            CoordinatorStatusItem.freeResetsCardText(multipleLive, now: now, timeZone: brisbane),
            "2, next expires 7 Nov"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.freeResetsCardText(multipleLive, now: now, timeZone: utc),
            "2, next expires 6 Nov"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.freeResetsSettingsText(multipleLive, now: now, timeZone: brisbane),
            "2, expiring:\n7 Nov 2026, 08:33 GMT+10\n20 Nov 2026, 09:00 GMT+10"
        )
        XCTAssertEqual(
            CoordinatorStatusItem.freeResetsSettingsText(multipleLive, now: now, timeZone: utc),
            "2, expiring:\n6 Nov 2026, 22:33 GMT\n19 Nov 2026, 23:00 GMT"
        )

        // Row 4: none live (empty or all past)
        let empty = FreeResets.available(expiries: [])
        XCTAssertNil(CoordinatorStatusItem.freeResetsCardText(empty, now: now, timeZone: brisbane))
        XCTAssertEqual(CoordinatorStatusItem.freeResetsSettingsText(empty, now: now, timeZone: brisbane), "None")

        let past = FreeResets.available(expiries: [now.addingTimeInterval(-3600)])
        XCTAssertNil(CoordinatorStatusItem.freeResetsCardText(past, now: now, timeZone: brisbane))
        XCTAssertEqual(CoordinatorStatusItem.freeResetsSettingsText(past, now: now, timeZone: brisbane), "None")

        // Row 5: unreadable
        let unreadable = FreeResets.unreadable("HTTP 500")
        XCTAssertNil(CoordinatorStatusItem.freeResetsCardText(unreadable, now: now, timeZone: brisbane))
        XCTAssertEqual(CoordinatorStatusItem.freeResetsSettingsText(unreadable, now: now, timeZone: brisbane), "Couldn't read: HTTP 500")
    }

    func testFreeResetsExpiriesFilterPastAndEqualToNow() {
        let now = Date(timeIntervalSince1970: 1_786_000_000)
        let past = now.addingTimeInterval(-1)
        let exactlyNow = now
        let future = now.addingTimeInterval(3600)
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!

        let nonLive = FreeResets.available(expiries: [past, exactlyNow])
        XCTAssertEqual(CoordinatorStatusItem.liveFreeResetExpiries(nonLive, now: now), [])
        XCTAssertNil(CoordinatorStatusItem.freeResetsCardText(nonLive, now: now, timeZone: brisbane))
        XCTAssertEqual(CoordinatorStatusItem.freeResetsSettingsText(nonLive, now: now, timeZone: brisbane), "None")

        let onePastOneFuture = FreeResets.available(expiries: [past, future])
        XCTAssertEqual(CoordinatorStatusItem.liveFreeResetExpiries(onePastOneFuture, now: now), [future])
        XCTAssertTrue(CoordinatorStatusItem.freeResetsCardText(onePastOneFuture, now: now, timeZone: brisbane)?.hasPrefix("1, expires ") == true)
    }

    func testSettingsWithTwoLiveExpiriesOnDifferentDaysShowsBothSoonestFirst() {
        let now = Date(timeIntervalSince1970: 1_786_000_000)
        let dSoon = now.addingTimeInterval(3600)
        let dLater = now.addingTimeInterval(86400 * 5)
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!

        // Pass out of order
        let resets = FreeResets.available(expiries: [dLater, dSoon])
        let settingsText = CoordinatorStatusItem.freeResetsSettingsText(resets, now: now, timeZone: brisbane)
        XCTAssertEqual(settingsText, "2, expiring:\n6 Aug 2026, 18:06 GMT+10\n11 Aug 2026, 17:06 GMT+10")
    }

    func testTwoEqualLiveExpiriesCardSaysTwoAndSettingsListsTwice() {
        let now = Date(timeIntervalSince1970: 1_786_000_000)
        let d = now.addingTimeInterval(3600)
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!

        let resets = FreeResets.available(expiries: [d, d])
        let cardText = CoordinatorStatusItem.freeResetsCardText(resets, now: now, timeZone: brisbane)
        XCTAssertTrue(cardText?.hasPrefix("2, next expires ") == true)

        let settingsText = CoordinatorStatusItem.freeResetsSettingsText(resets, now: now, timeZone: brisbane)
        XCTAssertEqual(settingsText, "2, expiring:\n6 Aug 2026, 18:06 GMT+10\n6 Aug 2026, 18:06 GMT+10")
    }

    func testOutOfOrderCachedArrayCardNamesSoonestAndSettingsListsSoonestFirst() throws {
        let now = Date(timeIntervalSince1970: 1_786_000_000)
        let dSoon = Date(timeIntervalSince1970: 1794004382.770)
        let dLater = Date(timeIntervalSince1970: 1794004382.770 + 86400 * 2)
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!

        let snapshot = ProviderSnapshot(
            provider: .codex,
            reading: ProviderReading(windows: [], pools: [], freeResets: .available(expiries: [dLater, dSoon])),
            source: try SourceID(validating: "codex.oauth"),
            sourceDisplayName: "Codex OAuth",
            readAt: now
        )

        let encoded = try CacheCoding.encoder().encode(snapshot)
        let decoded = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: encoded)

        let cardText = CoordinatorStatusItem.freeResetsCardText(decoded.freeResets, now: now, timeZone: brisbane)
        XCTAssertEqual(cardText, "2, next expires 7 Nov")

        let settingsText = CoordinatorStatusItem.freeResetsSettingsText(decoded.freeResets, now: now, timeZone: brisbane)
        XCTAssertEqual(settingsText, "2, expiring:\n7 Nov 2026, 08:33 GMT+10\n9 Nov 2026, 08:33 GMT+10")
    }

    func testClaudeCardShowsCloudCredit() throws {
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!
        let expiresAt = ISO8601DateFormatter().date(from: "2026-11-05T07:59:00Z")!
        let credit = CloudCredit.granted(
            limitDollars: 300,
            remainingDollars: 233.33147400000001,
            expiresAt: expiresAt,
            locked: false
        )

        let cardText = CoordinatorStatusItem.cloudCreditCardText(credit, now: now, timeZone: brisbane)
        XCTAssertEqual(cardText, "$233, expires 5 Nov")
    }

    // Item 5 (Mark, 10 Oct 2026): a folded pool row shows the least left among its windows.
    func testFoldedPoolRowShowsTheLeastLeftAmongItsWindows() throws {
        let pool = try QuotaPool(validating: "claude.fable")
        let resetsAt = Date(timeIntervalSince1970: 1_800_000_000)
        func window(_ id: String, _ used: Double) throws -> UsageWindow {
            UsageWindow(
                id: try WindowID(validating: id),
                pool: pool,
                period: .weekly,
                displayLabel: "7d",
                used: try Percentage(used: used),
                resetsAt: resetsAt,
                semantics: .fixedBoundary
            )
        }
        func row(_ windows: [UsageWindow]) -> PopoverSecondaryPoolViewModel {
            PopoverSecondaryPoolViewModel(pool: pool, displayName: "Fable", windows: windows)
        }

        let lowSecond = row([try window("fable.session", 30), try window("fable.weekly", 70)])
        XCTAssertEqual(lowSecond.collapsedValueText, "30% left")
        XCTAssertEqual(lowSecond.collapsedTitle, "Fable · 30% left")
        let lowFirst = row([try window("fable.weekly", 70), try window("fable.session", 30)])
        XCTAssertEqual(lowFirst.collapsedTitle, "Fable · 30% left")
        XCTAssertEqual(row([try window("fable.weekly", 0)]).collapsedTitle, "Fable · 100% left")
        XCTAssertEqual(row([try window("fable.weekly", 100)]).collapsedTitle, "Fable · 0% left")
        XCTAssertEqual(row([try window("fable.weekly", 12.6)]).collapsedTitle, "Fable · 87% left")
        // Through formatRemainingPercentage and its guards, not plain arithmetic (Fable, review P3-1).
        XCTAssertEqual(row([try window("fable.weekly", 99.5)]).collapsedTitle, "Fable · <1% left")
        XCTAssertEqual(row([try window("fable.weekly", 59.5)]).collapsedTitle, "Fable · >40% left")
        XCTAssertNil(row([]).collapsedValueText)
        XCTAssertEqual(row([]).collapsedTitle, "Fable")
    }

    func testAccountRowsListFreeResetsCloudCreditUsageCreditsAndCreditsInOrder() {
        func rows(_ credits: String?, _ freeResets: String?, _ cloudCredit: String?, _ purchasedCredit: String? = nil) -> [String] {
            PopoverProviderViewModel(
                provider: .codex,
                displayName: "Codex",
                state: ProviderState(lastGood: nil, status: .live),
                eligibleWindows: [],
                now: Date(timeIntervalSince1970: 1_700_000_000),
                creditsText: credits,
                freeResetsText: freeResets,
                cloudCreditText: cloudCredit,
                purchasedCreditText: purchasedCredit
            ).accountRows.map { "\($0.label): \($0.value)" }
        }

        XCTAssertEqual(rows(nil, nil, nil), [])
        XCTAssertEqual(rows("515", nil, nil), ["Credits: 515"])
        XCTAssertEqual(rows(nil, "1, expires 7 Nov", nil), ["Free resets: 1, expires 7 Nov"])
        XCTAssertEqual(rows(nil, nil, "$233, expires 5 Nov"), ["Cloud credit: $233, expires 5 Nov"])
        XCTAssertEqual(rows(nil, nil, nil, "A$54.92"), ["Usage credits: A$54.92"])
        // A free reset refills a limit, so on the Codex card it comes above the credit balance.
        XCTAssertEqual(rows("515", "1, expires 7 Nov", nil), ["Free resets: 1, expires 7 Nov", "Credits: 515"])
        XCTAssertEqual(
            rows("515", "1, expires 7 Nov", "$233, expires 5 Nov", "A$54.92"),
            ["Free resets: 1, expires 7 Nov", "Cloud credit: $233, expires 5 Nov", "Usage credits: A$54.92", "Credits: 515"]
        )
    }

    func testCodexSnapshotWithFixtureFreeResetsShowsTextOnCardAndSettingsAndSurvivesFailure() throws {
        let now = Date(timeIntervalSince1970: 1_786_000_000)
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.codex])

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/codex-rate-limit-reset-credits.json")
        let fixtureData = try Data(contentsOf: fixtureURL)
        let freeResets = try CodexResetCreditsDecoder.decode(fixtureData)

        let snapshot = ProviderSnapshot(
            provider: .codex,
            reading: ProviderReading(windows: [], pools: [], freeResets: freeResets),
            source: try SourceID(validating: "codex.oauth"),
            sourceDisplayName: "Codex OAuth",
            readAt: now
        )

        guard case .available(let expiries) = freeResets, expiries.first != nil else {
            XCTFail("Expected available fixture free resets")
            return
        }
        let expectedSettings = "1, expires 7 Nov 2026, 08:33 GMT+10"

        // Live state
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: snapshot, status: .live)])
        let liveVM = try XCTUnwrap(statusItem.popoverProviders().first { $0.provider == .codex })
        XCTAssertEqual(liveVM.freeResetsText, "1, expires 7 Nov")
        let liveConn = statusItem.settingsConnection(for: .codex, now: now, timeZone: brisbane)
        XCTAssertEqual(liveConn.freeResetsText, expectedSettings)

        // Failure state: lastGood retains free resets
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: snapshot, status: .failed("Transport failure"))])
        let failVM = try XCTUnwrap(statusItem.popoverProviders().first { $0.provider == .codex })
        XCTAssertEqual(failVM.freeResetsText, "1, expires 7 Nov")
        let failConn = statusItem.settingsConnection(for: .codex, now: now, timeZone: brisbane)
        XCTAssertEqual(failConn.freeResetsText, expectedSettings)
    }

    func testCodexStateWithNoLastGoodShowsNilOnCardAndSettings() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.codex])
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: nil, status: .failed("Transport error"))])

        let codexVM = try XCTUnwrap(statusItem.popoverProviders().first { $0.provider == .codex })
        XCTAssertNil(codexVM.freeResetsText)
        XCTAssertNil(statusItem.settingsConnection(for: .codex, now: now, timeZone: brisbane).freeResetsText)
    }

    func testCloudCreditDesign3RowsAndExpiriesAtBrisbaneAndUTC() throws {
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!
        let utc = TimeZone(identifier: "UTC")!

        // 1. nil credit
        XCTAssertNil(CoordinatorStatusItem.cloudCreditCardText(nil, now: now, timeZone: brisbane))
        XCTAssertNil(CoordinatorStatusItem.cloudCreditSettingsText(nil, now: now, timeZone: brisbane))
        XCTAssertNil(CoordinatorStatusItem.cloudCreditCardText(nil, now: now, timeZone: utc))
        XCTAssertNil(CoordinatorStatusItem.cloudCreditSettingsText(nil, now: now, timeZone: utc))

        // 2. .notGranted
        XCTAssertNil(CoordinatorStatusItem.cloudCreditCardText(.notGranted, now: now, timeZone: brisbane))
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(.notGranted, now: now, timeZone: brisbane), "None")
        XCTAssertNil(CoordinatorStatusItem.cloudCreditCardText(.notGranted, now: now, timeZone: utc))
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(.notGranted, now: now, timeZone: utc), "None")

        // 3. .granted, not live: past expiry
        let pastExpiry = now.addingTimeInterval(-100)
        let expiredCredit = CloudCredit.granted(limitDollars: 300, remainingDollars: 100, expiresAt: pastExpiry, locked: false)
        XCTAssertNil(CoordinatorStatusItem.cloudCreditCardText(expiredCredit, now: now, timeZone: brisbane))
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(expiredCredit, now: now, timeZone: brisbane), "None")
        XCTAssertNil(CoordinatorStatusItem.cloudCreditCardText(expiredCredit, now: now, timeZone: utc))
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(expiredCredit, now: now, timeZone: utc), "None")

        // 3b. .granted, not live: expiry exactly at now
        let expiryAtNowCredit = CloudCredit.granted(limitDollars: 300, remainingDollars: 100, expiresAt: now, locked: false)
        XCTAssertNil(CoordinatorStatusItem.cloudCreditCardText(expiryAtNowCredit, now: now, timeZone: brisbane))
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(expiryAtNowCredit, now: now, timeZone: brisbane), "None")
        XCTAssertNil(CoordinatorStatusItem.cloudCreditCardText(expiryAtNowCredit, now: now, timeZone: utc))
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(expiryAtNowCredit, now: now, timeZone: utc), "None")

        // 4. .granted, live, locked
        let liveExpiry = ISO8601DateFormatter().date(from: "2026-11-05T07:59:00Z")!
        let lockedCredit = CloudCredit.granted(limitDollars: 300, remainingDollars: 233.33147400000001, expiresAt: liveExpiry, locked: true)
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditCardText(lockedCredit, now: now, timeZone: brisbane), "Locked")
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(lockedCredit, now: now, timeZone: brisbane), "Locked")
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditCardText(lockedCredit, now: now, timeZone: utc), "Locked")
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(lockedCredit, now: now, timeZone: utc), "Locked")

        // 5. .granted, live, not locked (10 Oct capture: 5 Nov in both Brisbane and UTC)
        let liveCredit = CloudCredit.granted(limitDollars: 300, remainingDollars: 233.33147400000001, expiresAt: liveExpiry, locked: false)
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditCardText(liveCredit, now: now, timeZone: brisbane), "$233, expires 5 Nov")
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(liveCredit, now: now, timeZone: brisbane), "$233.33 of $300.00, expires 5 Nov 2026, 17:59 GMT+10")
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditCardText(liveCredit, now: now, timeZone: utc), "$233, expires 5 Nov")
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(liveCredit, now: now, timeZone: utc), "$233.33 of $300.00, expires 5 Nov 2026, 07:59 GMT")

        // 6. Expiry at 2026-11-05T15:00:00Z: 6 Nov in Brisbane, 5 Nov in UTC
        let diffExpiry = ISO8601DateFormatter().date(from: "2026-11-05T15:00:00Z")!
        let diffCredit = CloudCredit.granted(limitDollars: 300, remainingDollars: 233.33147400000001, expiresAt: diffExpiry, locked: false)
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditCardText(diffCredit, now: now, timeZone: brisbane), "$233, expires 6 Nov")
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(diffCredit, now: now, timeZone: brisbane), "$233.33 of $300.00, expires 6 Nov 2026, 01:00 GMT+10")
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditCardText(diffCredit, now: now, timeZone: utc), "$233, expires 5 Nov")
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditSettingsText(diffCredit, now: now, timeZone: utc), "$233.33 of $300.00, expires 5 Nov 2026, 15:00 GMT")
    }

    func testCloudCreditAmountRoundingAndScales() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let futureExpiry = now.addingTimeInterval(86400 * 30)
        let utc = TimeZone(identifier: "UTC")!

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "d MMM"
        let expDateCard = formatter.string(from: futureExpiry)

        // A nil expectedCardRem means spent: the card shows no row (Mark, 22 Oct 2026).
        func check(remaining: Double, limit: Double = 1000000, expectedCardRem: String?, expectedSettingsRem: String, expectedSettingsLim: String = "$1,000,000.00") {
            let credit = CloudCredit.granted(limitDollars: limit, remainingDollars: remaining, expiresAt: futureExpiry, locked: false)
            let card = CoordinatorStatusItem.cloudCreditCardText(credit, now: now, timeZone: utc)
            let settings = CoordinatorStatusItem.cloudCreditSettingsText(credit, now: now, timeZone: utc)
            if let expectedCardRem {
                XCTAssertEqual(card, "\(expectedCardRem), expires \(expDateCard)")
            } else {
                XCTAssertNil(card, "card, remaining \(remaining)")
            }
            XCTAssertTrue(settings?.hasPrefix("\(expectedSettingsRem) of \(expectedSettingsLim)") == true, "Settings expected prefix '\(expectedSettingsRem) of \(expectedSettingsLim)', got \(String(describing: settings))")
        }

        // 233.33147400000001 -> "$233" and "$233.33"
        check(remaining: 233.33147400000001, limit: 300, expectedCardRem: "$233", expectedSettingsRem: "$233.33", expectedSettingsLim: "$300.00")
        // 0.9 -> "$0" and "$0.90"
        check(remaining: 0.9, expectedCardRem: "$0", expectedSettingsRem: "$0.90")
        // 0.009 -> spent: no card row, and "$0.00"
        check(remaining: 0.009, expectedCardRem: nil, expectedSettingsRem: "$0.00")
        // 0.29 -> "$0" and "$0.29"
        check(remaining: 0.29, expectedCardRem: "$0", expectedSettingsRem: "$0.29")
        // 1250 -> "$1,250" and "$1,250.00"
        check(remaining: 1250, limit: 2000, expectedCardRem: "$1,250", expectedSettingsRem: "$1,250.00", expectedSettingsLim: "$2,000.00")
        // 1000000 -> "$1,000,000" and "$1,000,000.00"
        check(remaining: 1000000, limit: 1000000, expectedCardRem: "$1,000,000", expectedSettingsRem: "$1,000,000.00")
        // 0.01 -> "$0" and "$0.01"
        check(remaining: 0.01, expectedCardRem: "$0", expectedSettingsRem: "$0.01")
        // 0.01.nextDown -> spent: no card row, and "$0.00"
        check(remaining: 0.01.nextDown, expectedCardRem: nil, expectedSettingsRem: "$0.00")
        // 5e-324 -> spent: no card row, and "$0.00"
        check(remaining: 5e-324, expectedCardRem: nil, expectedSettingsRem: "$0.00")
    }

    // A spent cloud credit leaves the card and stays in Settings (Mark, 22 Oct 2026). Spent means under a cent, the
    // amount Settings prints as "$0.00", so the two surfaces cannot disagree about it.
    func testSpentCloudCreditLeavesTheCardAndStaysInSettings() throws {
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!
        let expiresAt = ISO8601DateFormatter().date(from: "2026-11-05T07:59:00Z")!
        let spentSettingsText = "$0.00 of $300.00, expires 5 Nov 2026, 17:59 GMT+10"
        func credit(_ remaining: Double, locked: Bool = false) -> CloudCredit {
            .granted(limitDollars: 300, remainingDollars: remaining, expiresAt: expiresAt, locked: locked)
        }

        // (a) Spent: no card row, and Settings keeps "$0.00".
        for remaining in [0, -0.0, 5e-324, 0.009, 0.01.nextDown] {
            XCTAssertNil(
                CoordinatorStatusItem.cloudCreditCardText(credit(remaining), now: now, timeZone: brisbane),
                "card, remaining \(remaining)"
            )
            XCTAssertEqual(
                CoordinatorStatusItem.cloudCreditSettingsText(credit(remaining), now: now, timeZone: brisbane),
                spentSettingsText,
                "Settings, remaining \(remaining)"
            )
        }
        // (b) One cent is not spent. The card rounds it down to whole dollars, as before.
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditCardText(credit(0.01), now: now, timeZone: brisbane), "$0, expires 5 Nov")
        // (c) A locked credit says so, whatever its balance.
        XCTAssertEqual(CoordinatorStatusItem.cloudCreditCardText(credit(0, locked: true), now: now, timeZone: brisbane), "Locked")

        // (d) Through the real decoders and the status item. The spent body is a synthetic edit of the 10 Oct capture,
        // not a capture: the raw spent body was never kept, and Quota Finch's history holds only decoded snapshots,
        // which read remainingDollars 0 from 18 to 22 Oct 2026.
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        let capture = try Data(contentsOf: fixtures.appendingPathComponent("claude-desktop-usage-free-reset.json"))
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: capture) as? [String: Any])
        var cloud = try XCTUnwrap(body["iguana_necktie"] as? [String: Any])
        cloud["remaining_dollars"] = 0
        cloud["used_dollars"] = 300
        body["iguana_necktie"] = cloud
        let spentBody = try JSONSerialization.data(withJSONObject: body)

        let baseReading = try ClaudeUsageDecoder.decode(spentBody)
        XCTAssertEqual(baseReading.cloudCredit, credit(0))
        // The JSON round trip is the one step that could change the capture unseen, so the free reset must survive it.
        let freeResets = ClaudeFreeResetsDecoder.decode(spentBody, now: now)
        XCTAssertEqual(CoordinatorStatusItem.liveFreeResetExpiries(freeResets, now: now).count, 1)
        let purchasedCredit = ClaudePurchasedCreditDecoder.decode(
            try Data(contentsOf: fixtures.appendingPathComponent("claude-prepaid-credits.json"))
        )

        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(
                windows: baseReading.windows,
                pools: baseReading.pools,
                freeResets: freeResets,
                cloudCredit: baseReading.cloudCredit,
                purchasedCredit: purchasedCredit
            ),
            source: ClaudeDesktopUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeDesktopUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: now
        )
        let (statusItem, _, _) = RenderProbe.makeHarness(now: now, pinned: [.claude])
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: .live)])

        let card = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertEqual(
            card.accountRows.map { "\($0.label): \($0.value)" },
            ["Free resets: 1, expires 23 Oct", "Usage credits: A$54.92"]
        )
        XCTAssertEqual(statusItem.settingsConnection(for: .claude, now: now, timeZone: brisbane).cloudCreditText, spentSettingsText)
    }

    func testClaudeCardAndSettingsLifecycleWithCloudCredit() throws {
        let fixtureUrl = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude-desktop-usage-cloud-credit.json")
        let fixtureData = try Data(contentsOf: fixtureUrl)
        let reading = try ClaudeUsageDecoder.decode(fixtureData)

        let readAt = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!
        let expiresAt = ISO8601DateFormatter().date(from: "2026-11-05T07:59:00Z")!

        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: ClaudeDesktopUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeDesktopUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: readAt
        )

        let (statusItem, _, clock) = RenderProbe.makeHarness(now: readAt, pinned: [.claude])

        // 1. Current Claude snapshot: live
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: .live)])
        let liveVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertEqual(liveVM.cloudCreditText, "$233, expires 5 Nov")
        let liveConn = statusItem.settingsConnection(for: .claude, now: readAt, timeZone: brisbane)
        XCTAssertEqual(liveConn.cloudCreditText, "$233.33 of $300.00, expires 5 Nov 2026, 17:59 GMT+10")

        // 2. Failed reading: retains credit on card and settings
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: .failed("Transport error"))])
        let failVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertEqual(failVM.cloudCreditText, "$233, expires 5 Nov")
        let failConn = statusItem.settingsConnection(for: .claude, now: readAt, timeZone: brisbane)
        XCTAssertEqual(failConn.cloudCreditText, "$233.33 of $300.00, expires 5 Nov 2026, 17:59 GMT+10")

        // 3. Expired reading (readAt older than staleness limit): retains credit
        let olderReadAt = readAt.addingTimeInterval(-2000)
        let staleSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: snapshot.source,
            sourceDisplayName: snapshot.sourceDisplayName,
            readAt: olderReadAt
        )
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: staleSnapshot, status: .live)])
        let staleVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertEqual(staleVM.cloudCreditText, "$233, expires 5 Nov")
        let staleConn = statusItem.settingsConnection(for: .claude, now: readAt, timeZone: brisbane)
        XCTAssertEqual(staleConn.cloudCreditText, "$233.33 of $300.00, expires 5 Nov 2026, 17:59 GMT+10")

        // 4. Past expiry: dropped on card and becomes "None" in Settings
        let pastExpiryDate = expiresAt.addingTimeInterval(10)
        clock.now = pastExpiryDate
        let pastVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertNil(pastVM.cloudCreditText)
        let pastConn = statusItem.settingsConnection(for: .claude, now: pastExpiryDate, timeZone: brisbane)
        XCTAssertEqual(pastConn.cloudCreditText, "None")

        // 5. Locked credit
        let lockedCredit = CloudCredit.granted(
            limitDollars: 300,
            remainingDollars: 233.33147400000001,
            expiresAt: expiresAt,
            locked: true
        )
        let lockedSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: snapshot.windows, pools: snapshot.pools, cloudCredit: lockedCredit),
            source: snapshot.source,
            sourceDisplayName: snapshot.sourceDisplayName,
            readAt: readAt
        )
        clock.now = readAt
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: lockedSnapshot, status: .live)])
        let lockedVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertEqual(lockedVM.cloudCreditText, "Locked")
        let lockedConn = statusItem.settingsConnection(for: .claude, now: readAt, timeZone: brisbane)
        XCTAssertEqual(lockedConn.cloudCreditText, "Locked")
    }

    func testClaudeFreeResetsPresentationInCardAndSettings() throws {
        let fixtureUrl = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude-desktop-usage-free-reset.json")
        let fixtureData = try Data(contentsOf: fixtureUrl)
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")! // 2026-10-10T01:34:37Z
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!

        let baseReading = try ClaudeUsageDecoder.decode(fixtureData)
        let freeResets = ClaudeFreeResetsDecoder.decode(fixtureData, now: now)
        let readingWithResets = ProviderReading(
            windows: baseReading.windows,
            pools: baseReading.pools,
            freeResets: freeResets,
            cloudCredit: baseReading.cloudCredit
        )

        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: readingWithResets,
            source: ClaudeDesktopUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeDesktopUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: now
        )

        let (statusItem, _, clock) = RenderProbe.makeHarness(now: now, pinned: [.claude])

        // 1. Live snapshot from fixture:
        // The card's rows are "Free resets: 1, expires 23 Oct" and "Cloud credit: $233, expires 5 Nov".
        // Settings says "1, expires 23 Oct 2026, 02:00 GMT+10".
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: .live)])
        let liveVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertEqual(liveVM.accountRows.map { "\($0.label): \($0.value)" }, ["Free resets: 1, expires 23 Oct", "Cloud credit: $233, expires 5 Nov"])
        let liveConn = statusItem.settingsConnection(for: .claude, now: now, timeZone: brisbane)
        XCTAssertEqual(liveConn.freeResetsText, "1, expires 23 Oct 2026, 02:00 GMT+10")

        // 2. Not eligible: no card line, and Settings says "Couldn't read: Not eligible"
        let notEligibleReading = ProviderReading(
            windows: baseReading.windows,
            pools: baseReading.pools,
            freeResets: .unreadable(ClaudeFreeResetsDecoder.notEligibleDetail),
            cloudCredit: nil
        )
        let notEligibleSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: notEligibleReading,
            source: snapshot.source,
            sourceDisplayName: snapshot.sourceDisplayName,
            readAt: now
        )
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: notEligibleSnapshot, status: .live)])
        let notEligibleVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertNil(notEligibleVM.freeResetsText)
        XCTAssertTrue(notEligibleVM.accountRows.isEmpty)
        let notEligibleConn = statusItem.settingsConnection(for: .claude, now: now, timeZone: brisbane)
        XCTAssertEqual(notEligibleConn.freeResetsText, "Couldn't read: Not eligible")

        // 3. Through the real ProviderState and both view models (Sol F5):
        // A state whose lastGood holds the live reset and whose status is a failed read keeps the card line and the Settings text.
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: .failed("Transport error"))])
        let failVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertEqual(failVM.accountRows.map { "\($0.label): \($0.value)" }, ["Free resets: 1, expires 23 Oct", "Cloud credit: $233, expires 5 Nov"])
        let failConn = statusItem.settingsConnection(for: .claude, now: now, timeZone: brisbane)
        XCTAssertEqual(failConn.freeResetsText, "1, expires 23 Oct 2026, 02:00 GMT+10")

        // A newer good read with .unreadable(skippedNoWindowDetail) replaces it:
        // no card line, and Settings says the skip.
        let skippedReading = ProviderReading(
            windows: baseReading.windows,
            pools: baseReading.pools,
            freeResets: .unreadable(ClaudeFreeResetsDecoder.skippedNoWindowDetail),
            cloudCredit: nil
        )
        let skippedSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: skippedReading,
            source: snapshot.source,
            sourceDisplayName: snapshot.sourceDisplayName,
            readAt: now.addingTimeInterval(60)
        )
        clock.now = now.addingTimeInterval(60)
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: skippedSnapshot, status: .live)])
        let skippedVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertNil(skippedVM.freeResetsText)
        XCTAssertTrue(skippedVM.accountRows.isEmpty)
        let skippedConn = statusItem.settingsConnection(for: .claude, now: now.addingTimeInterval(60), timeZone: brisbane)
        XCTAssertEqual(skippedConn.freeResetsText, "Couldn't read: Skipped: no five-hour window open")
    }

    func testClaudePurchasedCreditPresentationInCardAndSettings() throws {
        let freeResetFixtureUrl = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude-desktop-usage-free-reset.json")
        let freeResetData = try Data(contentsOf: freeResetFixtureUrl)

        let extraUsageFixtureUrl = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude-desktop-usage-extra-usage-on.json")
        let extraUsageData = try Data(contentsOf: extraUsageFixtureUrl)

        let prepaidCreditsFixtureUrl = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude-prepaid-credits.json")
        let prepaidCreditsData = try Data(contentsOf: prepaidCreditsFixtureUrl)

        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let brisbane = TimeZone(identifier: "Australia/Brisbane")!

        let baseReading = try ClaudeUsageDecoder.decode(extraUsageData)
        let freeResets = ClaudeFreeResetsDecoder.decode(freeResetData, now: now)
        let purchasedCredit = ClaudePurchasedCreditDecoder.decode(prepaidCreditsData)

        let fullReading = ProviderReading(
            windows: baseReading.windows,
            pools: baseReading.pools,
            freeResets: freeResets,
            cloudCredit: baseReading.cloudCredit,
            monthlySpend: baseReading.monthlySpend,
            purchasedCredit: purchasedCredit
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: fullReading,
            source: ClaudeDesktopUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeDesktopUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: now
        )

        let (statusItem, _, clock) = RenderProbe.makeHarness(now: now, pinned: [.claude])
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: snapshot, status: .live)])

        let liveVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertEqual(
            liveVM.accountRows.map { "\($0.label): \($0.value)" },
            ["Free resets: 1, expires 23 Oct", "Cloud credit: $233, expires 5 Nov", "Usage credits: A$54.92"]
        )

        let liveConn = statusItem.settingsConnection(for: .claude, now: now, timeZone: brisbane)
        XCTAssertEqual(liveConn.purchasedCreditText, "A$54.92")
        XCTAssertEqual(liveConn.monthlySpendText, "A$8.47 of A$35.00 this month")

        // USD prints "$", JPY with exponent 0 prints no decimals
        XCTAssertEqual(CoordinatorStatusItem.formatMoney(minorUnits: 1250, exponent: 2, currency: "USD"), "$12.50")
        XCTAssertEqual(CoordinatorStatusItem.formatMoney(minorUnits: 1500, exponent: 0, currency: "JPY"), "¥1,500")

        // Raw used_credits 847.00000000000001 reaches Settings as "A$8.48" through decoder, helper line, IPC, and cached snapshot
        let rawUsageJSON = """
        {
          "five_hour": { "utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z" },
          "seven_day": { "utilization": 42.0, "resets_at": "2026-10-12T21:00:00Z" },
          "extra_usage": {
            "is_enabled": true,
            "monthly_limit": 3500,
            "used_credits": 847.00000000000001,
            "currency": "AUD",
            "decimal_places": 2
          }
        }
        """.data(using: .utf8)!
        let readingWithRawSpend = try ClaudeUsageDecoder.decode(rawUsageJSON)
        guard case .some(.on(let used, let limit, let decimalPlaces, let currency)) = readingWithRawSpend.monthlySpend else {
            return XCTFail("Expected monthlySpend to be .on")
        }
        XCTAssertEqual(used, 848)
        XCTAssertEqual(limit, 3500)
        XCTAssertEqual(decimalPlaces, 2)
        XCTAssertEqual(currency, "AUD")

        let helperPayload: [String: Any] = [
            "v": 2,
            "kind": "success",
            "windows": [["id": "claude.five-hour", "reset_unix_seconds": 1780000000, "used": 25]],
            "monthly_spend": [
                "used_minor_units": 848,
                "limit_minor_units": 3500,
                "decimal_places": 2,
                "currency": "AUD"
            ]
        ]
        var helperLineData = try JSONSerialization.data(withJSONObject: helperPayload, options: [.sortedKeys])
        helperLineData.append(0x0A)
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(
            SecurityExecutionOutput(termination: .exit(0), stdoutData: helperLineData, stderr: "")
        )
        guard case .success(_, _, _, let parsedSpend, _) = outcome else {
            return XCTFail("Expected .success outcome")
        }
        XCTAssertEqual(parsedSpend, MonthlySpend.on(usedMinorUnits: 848, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD"))

        let cachedReading = ProviderReading(windows: [], pools: [], monthlySpend: parsedSpend)
        let originalSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: cachedReading,
            source: snapshot.source,
            sourceDisplayName: snapshot.sourceDisplayName,
            readAt: now
        )
        let encodedSnapshot = try JSONEncoder().encode(originalSnapshot)
        let roundtripSnapshot = try JSONDecoder().decode(ProviderSnapshot.self, from: encodedSnapshot)

        statusItem.updateUI(states: [.claude: ProviderState(lastGood: roundtripSnapshot, status: .live)])
        let roundedConn = statusItem.settingsConnection(for: .claude, now: now, timeZone: brisbane)
        XCTAssertEqual(roundedConn.monthlySpendText, "A$8.48 of A$35.00 this month")

        // A skip in a newer good read removes the card text and Settings says the skip
        let skippedReading = ProviderReading(
            windows: baseReading.windows,
            pools: baseReading.pools,
            freeResets: freeResets,
            cloudCredit: baseReading.cloudCredit,
            monthlySpend: baseReading.monthlySpend,
            purchasedCredit: .unreadable(ClaudeFreeResetsDecoder.skippedNoWindowDetail)
        )
        let skippedSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: skippedReading,
            source: snapshot.source,
            sourceDisplayName: snapshot.sourceDisplayName,
            readAt: now.addingTimeInterval(60)
        )
        clock.now = now.addingTimeInterval(60)
        statusItem.updateUI(states: [.claude: ProviderState(lastGood: skippedSnapshot, status: .live)])

        let skippedVM = try XCTUnwrap(statusItem.popoverProviders(timeZone: brisbane).first { $0.provider == .claude })
        XCTAssertNil(skippedVM.purchasedCreditText)
        XCTAssertEqual(skippedVM.accountRows.map { "\($0.label): \($0.value)" }, ["Free resets: 1, expires 23 Oct", "Cloud credit: $233, expires 5 Nov"])

        let skippedConn = statusItem.settingsConnection(for: .claude, now: now.addingTimeInterval(60), timeZone: brisbane)
        XCTAssertEqual(skippedConn.purchasedCreditText, "Couldn't read: Skipped: no five-hour window open")
    }
}


private final class RecordingNotificationCenter: NotificationCenter, @unchecked Sendable {
    private let lock = NSLock()
    private var _registeredTokens: [NSObjectProtocol] = []
    private var _removedTokens: [Any] = []

    var registeredTokens: [NSObjectProtocol] {
        lock.lock()
        defer { lock.unlock() }
        return _registeredTokens
    }

    var removedTokens: [Any] {
        lock.lock()
        defer { lock.unlock() }
        return _removedTokens
    }

    override func addObserver(
        forName name: NSNotification.Name?,
        object obj: Any?,
        queue: OperationQueue?,
        using block: @escaping (Notification) -> Void
    ) -> NSObjectProtocol {
        let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
        lock.lock()
        _registeredTokens.append(token)
        lock.unlock()
        return token
    }

    override func removeObserver(_ notificationObserver: Any) {
        super.removeObserver(notificationObserver)
        lock.lock()
        _removedTokens.append(notificationObserver)
        lock.unlock()
    }
}

/// `show` and `performClose` are recorded, not performed, so `isShown` has to be tracked by hand.
/// The backing field is not called `shown`: `NSPopover` already owns that name (it is `isShown` in
/// Swift) and a private `shown` fails to compile as a less-accessible override.
private final class RecordingPopover: NSPopover, @unchecked Sendable {
    var recordedContentSizeAtShow: CGSize?
    var showCallCount = 0
    var closeCallCount = 0
    private var recordedShown = false

    override var isShown: Bool { recordedShown }

    override func show(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge) {
        recordedContentSizeAtShow = self.contentSize
        showCallCount += 1
        recordedShown = true
    }

    override func performClose(_ sender: Any?) {
        closeCallCount += 1
        recordedShown = false
    }
}

/// Records `start`/`stop` and lets a test fire the handler as a real outside mouse-down would.
/// `fire()` after `stop` still calls the last handler on purpose: production must be safe against
/// a monitor callback that was already in flight when the popover closed.
private final class RecordingMouseDownMonitor: GlobalMouseDownMonitoring, @unchecked Sendable {
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0
    private var handler: (@Sendable @MainActor () -> Void)?

    func start(_ handler: @escaping @Sendable @MainActor () -> Void) -> Any? {
        startCallCount += 1
        self.handler = handler
        return NSObject()
    }

    func stop(_ token: Any) {
        stopCallCount += 1
    }

    @MainActor
    func fire() {
        handler?()
    }
}

private actor SuspendingFakeDesktopSetup: ClaudeDesktopSetupRunning {
    private var continuation: CheckedContinuation<ClaudeDesktopSetupOutcome, any Error>?
    private(set) var callCount = 0
    private var onStarted: (@Sendable () -> Void)?

    func setOnStarted(_ block: @escaping @Sendable () -> Void) {
        onStarted = block
    }

    func authorize() async throws -> ClaudeDesktopSetupOutcome {
        callCount += 1
        let started = onStarted
        onStarted = nil
        started?()
        if continuation != nil {
            return .accessible
        }
        return try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
        }
    }

    func resume(with outcome: ClaudeDesktopSetupOutcome) {
        let cont = continuation
        continuation = nil
        cont?.resume(returning: outcome)
    }
}
