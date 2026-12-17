import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

/// The pace tick's position, and the single clock reading a popover build shares. Plan:
/// `docs/superpowers/plans/2026-12-14-pace-tick-and-codex-untouched.md`, task T3 (D4, D5).
@MainActor
final class PaceTickTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let pool = try! QuotaPool(validating: "codex.subscription")
    private let primary = try! WindowID(validating: "codex.primary")

    private func window(
        used: Double = 40,
        timeLeft: TimeInterval = 9_000,
        semantics: WindowSemantics = .fixedBoundary,
        length: TimeInterval? = 18_000
    ) throws -> UsageWindow {
        UsageWindow(id: primary, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: used),
                    resetsAt: now.addingTimeInterval(timeLeft), semantics: semantics, length: length)
    }

    private func fraction(_ window: UsageWindow) -> Double? {
        CoordinatorStatusItem.paceTimeLeftFraction(window: window, now: now)
    }

    // MARK: - D4, one test per guard

    func testOnlyAFixedBoundaryCountsDown() throws {
        XCTAssertNil(fraction(try window(semantics: .idleRolling)))
        XCTAssertNil(fraction(try window(semantics: .unknown)))
    }

    func testOnlyAKnownFiniteLengthAboveZeroPlacesTheTick() throws {
        XCTAssertNil(fraction(try window(length: nil)))
        XCTAssertNil(fraction(try window(length: 0)))
        XCTAssertNil(fraction(try window(length: -1)))
        XCTAssertNil(fraction(try window(length: .infinity)), "an infinite length would put the tick at the far left")
    }

    func testAResetAtOrBeforeNowDrawsNoTick() throws {
        XCTAssertNil(fraction(try window(timeLeft: 0)))
        XCTAssertNil(fraction(try window(timeLeft: -60)))
    }

    func testMoreTimeLeftThanTheWindowDrawsNoTickRatherThanClamping() throws {
        XCTAssertNil(fraction(try window(timeLeft: 18_001)), "the Mac's clock behind the source's")
    }

    func testTheFractionIsTheShareOfTheWindowLeft() throws {
        XCTAssertEqual(fraction(try window(timeLeft: 18_000)), 1)
        XCTAssertEqual(fraction(try window(timeLeft: 9_000)), 0.5)
        XCTAssertEqual(fraction(try window(used: 100, timeLeft: 4_500)), 0.25, "an exhausted window still has a time")
    }

    // MARK: - D5, one clock reading per build

    func testEachProviderCarriesTheClockReadingItsBuildUsed() throws {
        let clock = TestWallClock(now)
        let reader = FakeReader(
            descriptor: ClaudeDesktopUsageReader.defaultDescriptor,
            behaviour: .succeed(ProviderReading(windows: [], pools: []))
        )
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator, registry: registry, clock: clock, userDefaults: nil,
            createStatusItem: false, startTimer: false, startObservation: false
        )
        statusItem.updateUI(states: [.claude: ProviderState(status: .unavailable(.authorizationNeededNotAsked))])

        XCTAssertEqual(statusItem.popoverProviders().first?.now, now)
        clock.advance(by: 90)
        XCTAssertEqual(statusItem.popoverProviders().first?.now, now.addingTimeInterval(90))
    }

    // MARK: - D8, the spoken text and tooltip (T6)

    func testPaceTextRoundsDownWithoutTheQuotaBandsOrAFalseZero() {
        XCTAssertEqual(CoordinatorStatusItem.formatPaceTimeLeft(0.005), "less than 1% of the window's time left")
        XCTAssertEqual(CoordinatorStatusItem.formatPaceTimeLeft(0.155), "15% of the window's time left")
        XCTAssertEqual(CoordinatorStatusItem.formatPaceTimeLeft(0.405), "40% of the window's time left")
        XCTAssertEqual(CoordinatorStatusItem.formatPaceTimeLeft(0.29), "29% of the window's time left")
        XCTAssertEqual(CoordinatorStatusItem.formatPaceTimeLeft(0.9999), "99% of the window's time left")
        XCTAssertEqual(CoordinatorStatusItem.formatPaceTimeLeft(1.0), "100% of the window's time left")
        XCTAssertEqual(CoordinatorStatusItem.formatPaceTimeLeft(0.01), "1% of the window's time left", "1% is a number")
        XCTAssertEqual(CoordinatorStatusItem.formatPaceTimeLeft(1.0.nextDown), "99% of the window's time left",
                       "100% means exactly the full window (D8)")
    }

    // MARK: - D7, the tick's place on the bar (Neon, stage review S3)

    func testTheTickCentreLandsOnAWindowPixelAtLeastOnePointInsideTheBar() throws {
        for scale: CGFloat in [1, 2, 3] {
            // 275.5 is where the right-hand column starts: a whole pixel at 2x, half of one at 1x.
            for barMinX: CGFloat in [0, 18, 275.5] {
                for barWidth: CGFloat in [8, 126.5, 300] {
                    for fraction in [0, 0.0033, 0.25, 0.5, 0.999, 1] {
                        let x = try XCTUnwrap(SingleProviderPopoverView.paceTickX(
                            fraction: fraction, barWidth: barWidth, barMinX: barMinX, scale: scale))
                        let at = "scale \(scale), bar at \(barMinX) wide \(barWidth), fraction \(fraction): x \(x)"
                        XCTAssertGreaterThanOrEqual(x, 1, at)
                        XCTAssertLessThanOrEqual(x, barWidth - 1, at)
                        let pixel = (barMinX + x) * scale
                        XCTAssertEqual(pixel, pixel.rounded(), accuracy: 1e-9, at)
                    }
                }
            }
        }
        // The case Neon found: clamped first, then rounded, put the mark's centre at 126 on a 126.5 pt bar at 1x.
        XCTAssertEqual(SingleProviderPopoverView.paceTickX(fraction: 1, barWidth: 126.5, barMinX: 275.5, scale: 1), 125.5)
        XCTAssertEqual(SingleProviderPopoverView.paceTickX(fraction: 0.5, barWidth: 126.5, barMinX: 18, scale: 2), 63.5)
    }

    func testABarUnderEightPointsGetsNoTick() {
        XCTAssertNil(SingleProviderPopoverView.paceTickX(fraction: 0.5, barWidth: 7.9, barMinX: 0, scale: 2))
        XCTAssertNil(SingleProviderPopoverView.paceTickX(fraction: 0.5, barWidth: 3, barMinX: 0, scale: 2),
                     "the 4 pt cut would take the whole bar")
    }

    func testTheCellLabelGainsThePaceClauseBeforeTheAge() {
        func label(pace: String?) -> String {
            SingleProviderPopoverView.quotaCellAccessibilityLabel(
                providerName: "Claude", poolName: "Default", periodName: "5-hour session", valueText: "83% left",
                badgeText: nil, resetText: "Resets in 59m", resetHelp: "Resets 21:00",
                headerAgeText: "Updated less than 1m ago", paceTimeLeft: pace
            )
        }
        let today = SingleProviderPopoverView.quotaCellAccessibilityLabel(
            providerName: "Claude", poolName: "Default", periodName: "5-hour session", valueText: "83% left",
            badgeText: nil, resetText: "Resets in 59m", resetHelp: "Resets 21:00", headerAgeText: "Updated less than 1m ago"
        )
        XCTAssertEqual(label(pace: nil), today, "no tick, no change")
        XCTAssertEqual(label(pace: "19% of the window's time left"),
                       today.replacingOccurrences(of: "Resets 21:00, ", with: "Resets 21:00, 19% of the window's time left, "))
        XCTAssertFalse(label(pace: "19% of the window's time left").contains("."), "a comma-joined label, no full stop")
    }
}
