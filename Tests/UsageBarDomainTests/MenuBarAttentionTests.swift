import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

/// Plan `docs/superpowers/plans/2026-12-12-icon-attention.md`, Task 2. Each test names the design's row.
final class MenuBarAttentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000)
    private var core: QuotaPool!
    private var fable: QuotaPool!
    private var corePools: [ProviderID: QuotaPool]!

    override func setUpWithError() throws {
        core = try QuotaPool(validating: "core")
        fable = try QuotaPool(validating: "fable")
        corePools = [.claude: core, .codex: core, .antigravity: core]
    }

    // MARK: - Fixtures

    private func window(
        _ id: String,
        _ used: Double,
        period: QuotaPeriod = .session,
        pool: QuotaPool? = nil,
        resetsIn: TimeInterval = 3_600
    ) throws -> UsageWindow {
        UsageWindow(
            id: try WindowID(validating: id),
            pool: pool ?? core,
            period: period,
            displayLabel: id,
            used: try Percentage(used: used),
            resetsAt: now.addingTimeInterval(resetsIn)
        )
    }

    private func snapshot(
        _ provider: ProviderID,
        _ windows: [UsageWindow],
        pools: [QuotaPoolInfo] = [],
        readAgo: TimeInterval = 60
    ) throws -> ProviderSnapshot {
        ProviderSnapshot(
            provider: provider,
            reading: ProviderReading(windows: windows, pools: pools),
            source: try SourceID(validating: "\(provider.rawValue).source"),
            sourceDisplayName: "Source",
            readAt: now.addingTimeInterval(-readAgo)
        )
    }

    /// A provider that has read before: `lastSuccess` is set by the snapshot.
    private func state(_ snapshot: ProviderSnapshot?, status: ProviderStatus = .live) throws -> ProviderState {
        guard let snapshot else {
            var withdrawn = ProviderState(lastGood: try self.snapshot(.claude, []), status: status)
            withdrawn.lastGood = nil
            return withdrawn
        }
        return ProviderState(lastGood: snapshot, status: status)
    }

    private func evaluate(
        _ states: [ProviderID: ProviderState],
        active: [ProviderID] = [.claude, .codex, .antigravity],
        at time: Date? = nil
    ) -> MenuBarAttention {
        let at = time ?? now
        let shown = MenuBarAttention.evaluate(states: states, active: active, corePools: corePools, now: at)
        assertFlaggedAgrees(with: shown, states: states, active: active, at: at)
        return shown
    }

    /// Every test that evaluates also checks the reset notification's list against the badge (plan
    /// `2026-12-12-reset-notification.md`, "Tests, red first"): the badge's limits are the limits of the highest band
    /// that `counted` flags, in the same order, and plain or dimmed means nothing is flagged.
    private func assertFlaggedAgrees(
        with shown: MenuBarAttention,
        states: [ProviderID: ProviderState],
        active: [ProviderID],
        at time: Date,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let flagged = MenuBarAttention.counted(states: states, active: active, corePools: corePools, now: time)
            .filter { $0.band != nil }
        func limits(_ band: MenuBarAttentionBand) -> [MenuBarAttentionLimit] {
            var seen = Set<MenuBarAttentionLimit>()
            return flagged.filter { $0.band == band }.map(\.limit).filter { seen.insert($0).inserted }
        }
        switch shown {
        case .exhausted(let expected):
            XCTAssertEqual(limits(.exhausted), expected, "flagged Exhausted differs from the badge", file: file, line: line)
        case .low(let expected):
            XCTAssertEqual(limits(.exhausted), [], "flagged Exhausted under a Low badge", file: file, line: line)
            XCTAssertEqual(limits(.low), expected, "flagged Low differs from the badge", file: file, line: line)
        case .plain, .dimmed:
            XCTAssertEqual(flagged, [], "flagged a window under a plain or dimmed badge", file: file, line: line)
        }
    }

    private func nextChange(
        _ states: [ProviderID: ProviderState],
        active: [ProviderID] = [.claude, .codex, .antigravity]
    ) -> Date? {
        MenuBarAttention.nextChange(states: states, active: active, corePools: corePools, now: now)
    }

    private func limit(_ provider: ProviderID, _ period: QuotaPeriod, pool: String? = nil) -> MenuBarAttentionLimit {
        MenuBarAttentionLimit(provider: provider, poolName: pool, period: period)
    }

    // MARK: - 1. Off

    func testSwitchedOffProviderContributesNothing() throws {
        let exhausted = try state(snapshot(.codex, [window("s", 100)]))
        let stale = try state(snapshot(.codex, [window("s", 40)], readAgo: 1_800))
        let failed = try state(snapshot(.codex, [window("s", 40)]), status: .failed("boom"))
        for codex in [exhausted, stale, failed] {
            XCTAssertEqual(evaluate([.codex: codex], active: [.claude]), .plain)
        }
    }

    // MARK: - 2. Row 0

    func testNeverReadProviderDoesNotDim() throws {
        XCTAssertEqual(evaluate([:], active: [.claude]), .plain)
        XCTAssertEqual(evaluate([.claude: ProviderState(lastGood: nil, status: .idle)], active: [.claude]), .plain)
        XCTAssertEqual(evaluate([.claude: ProviderState(lastGood: nil, status: .failed("boom"))], active: [.claude]), .plain)
    }

    func testWithdrawnAfterSuccessDims() throws {
        XCTAssertEqual(evaluate([.claude: try state(nil, status: .refreshing)], active: [.claude]), .dimmed(missing: [.claude]))
    }

    // MARK: - 3. Row 1

    func testFailureStatusDimsEvenWithAFreshExhaustedSnapshot() throws {
        let statuses: [ProviderStatus] = [
            .authenticationRequired(remedy: "Sign in"),
            .unavailable(.providerNotRunning),
            .rateLimited(until: now.addingTimeInterval(600)),
            .failed("boom"),
        ]
        for status in statuses {
            let claude = try state(snapshot(.claude, [window("s", 100)]), status: status)
            XCTAssertEqual(evaluate([.claude: claude], active: [.claude]), .dimmed(missing: [.claude]), "\(status)")
        }
    }

    // MARK: - 4. Row 3

    func testFutureReadAtDimsUntilItArrives() throws {
        let future = try snapshot(.claude, [window("s", 100, resetsIn: 3_600)], readAgo: -1)
        XCTAssertEqual(evaluate([.claude: try state(future)], active: [.claude]), .dimmed(missing: [.claude]))
        XCTAssertEqual(
            evaluate([.claude: try state(future)], active: [.claude], at: now.addingTimeInterval(1)),
            .exhausted([limit(.claude, .session)])
        )
    }

    // MARK: - 5. Row 4

    func testReadingCountsUntil1800Seconds() throws {
        let young = try snapshot(.claude, [window("s", 100, resetsIn: 3_600)], readAgo: 1_799)
        let old = try snapshot(.claude, [window("s", 100, resetsIn: 3_600)], readAgo: 1_800)
        XCTAssertEqual(evaluate([.claude: try state(young)], active: [.claude]), .exhausted([limit(.claude, .session)]))
        XCTAssertEqual(evaluate([.claude: try state(old)], active: [.claude]), .dimmed(missing: [.claude]))
    }

    // MARK: - 6. Row 5

    func testNoCountedWindowDims() throws {
        let empty = try snapshot(.claude, [])
        let allReset = try snapshot(.claude, [window("s", 40, resetsIn: 0), window("w", 40, period: .weekly, resetsIn: -5)])
        XCTAssertEqual(evaluate([.claude: try state(empty)], active: [.claude]), .dimmed(missing: [.claude]))
        XCTAssertEqual(evaluate([.claude: try state(allReset)], active: [.claude]), .dimmed(missing: [.claude]))
    }

    func testWindowsAreScreenedOneByOne() throws {
        let mixed = try snapshot(.claude, [window("s", 100, resetsIn: -1), window("w", 35, period: .weekly)])
        XCTAssertEqual(evaluate([.claude: try state(mixed)], active: [.claude]), .plain)
    }

    // MARK: - 7. Row 6

    func testExhaustedOnAnyPeriod() throws {
        let weekly = try snapshot(.claude, [window("w", 100, period: .weekly)])
        XCTAssertEqual(evaluate([.claude: try state(weekly)], active: [.claude]), .exhausted([limit(.claude, .weekly)]))

        let sessionLow = try window("s", 90)
        let weeklyOut = try window("w", 100, period: .weekly)
        for windows in [[sessionLow, weeklyOut], [weeklyOut, sessionLow]] {
            XCTAssertEqual(
                evaluate([.claude: try state(snapshot(.claude, windows))], active: [.claude]),
                .exhausted([limit(.claude, .weekly)])
            )
        }
    }

    // MARK: - 8. Row 7

    func testLowOnA5HourWindowAt85() throws {
        let low = try snapshot(.claude, [window("s", 85)])
        let under = try snapshot(.claude, [window("s", 84.99)])
        XCTAssertEqual(evaluate([.claude: try state(low)], active: [.claude]), .low([limit(.claude, .session)]))
        XCTAssertEqual(evaluate([.claude: try state(under)], active: [.claude]), .plain)
    }

    // MARK: - 9. Row 8

    /// Mark chose on 12 Dec 2026 that a weekly window that is Low draws no badge.
    func testWeeklyLowDrawsNoBadge() throws {
        let weekly = try snapshot(.claude, [window("w", 99.99, period: .weekly)])
        XCTAssertEqual(evaluate([.claude: try state(weekly)], active: [.claude]), .plain)
    }

    // MARK: - 10. Combining

    func testCombiningOrder() throws {
        let codexOut = try state(snapshot(.codex, [window("s", 100)]))
        let claudeLow = try state(snapshot(.claude, [window("s", 90)]))
        let antigravityMissing = try state(nil)

        XCTAssertEqual(evaluate([.codex: codexOut, .claude: claudeLow]), .exhausted([limit(.codex, .session)]))
        XCTAssertEqual(evaluate([.claude: claudeLow, .antigravity: antigravityMissing]), .low([limit(.claude, .session)]))
        XCTAssertEqual(evaluate([.antigravity: antigravityMissing]), .dimmed(missing: [.antigravity]))

        let claudeOut = try state(snapshot(.claude, [window("s", 100)]))
        let both: [ProviderID: ProviderState] = [.claude: claudeOut, .codex: codexOut]
        XCTAssertEqual(
            evaluate(both, active: [.claude, .codex]),
            .exhausted([limit(.claude, .session), limit(.codex, .session)])
        )
        XCTAssertEqual(
            evaluate(both, active: [.codex, .claude]),
            .exhausted([limit(.codex, .session), limit(.claude, .session)])
        )
    }

    // MARK: - 11. Limits and the visible-rows gate

    func testLimitNamesAndTheVisibleRowsGate() throws {
        let corePool = QuotaPoolInfo(pool: core, displayName: "Claude subscription")
        let fablePool = QuotaPoolInfo(pool: fable, displayName: "Fable")
        let fableOut = try window("fw", 100, period: .weekly, pool: fable)
        let coreFine = try window("s", 35)

        let listed = try snapshot(.claude, [coreFine, fableOut], pools: [corePool, fablePool])
        XCTAssertEqual(
            evaluate([.claude: try state(listed)], active: [.claude]),
            .exhausted([limit(.claude, .weekly, pool: "Fable")])
        )

        let coreOut = try snapshot(.claude, [window("w", 100, period: .weekly)], pools: [corePool, fablePool])
        XCTAssertEqual(evaluate([.claude: try state(coreOut)], active: [.claude]), .exhausted([limit(.claude, .weekly)]))

        // Codex re-check N2: the card draws no row for a pool its metadata leaves out, so the icon ignores it too.
        let unlisted = try snapshot(.claude, [coreFine, fableOut], pools: [corePool])
        XCTAssertEqual(evaluate([.claude: try state(unlisted)], active: [.claude]), .plain)

        // With no pool list the card names every side pool by its raw id (`popoverProviders`), and the label does too.
        let noMetadata = try snapshot(.claude, [coreFine, fableOut], pools: [])
        XCTAssertEqual(
            evaluate([.claude: try state(noMetadata)], active: [.claude]),
            .exhausted([limit(.claude, .weekly, pool: "fable")])
        )

        let thirdParty = try QuotaPool(validating: "3p")
        let agOut = try snapshot(
            .antigravity,
            [window("3w", 100, period: .weekly, pool: thirdParty)],
            pools: [QuotaPoolInfo(pool: core, displayName: "Gemini"), QuotaPoolInfo(pool: thirdParty, displayName: "3P")]
        )
        XCTAssertEqual(
            evaluate([.antigravity: try state(agOut)], active: [.antigravity]),
            .exhausted([limit(.antigravity, .weekly, pool: "Claude / GPT models")])
        )
        let agNoMetadata = try snapshot(.antigravity, [window("3w", 100, period: .weekly, pool: thirdParty)], pools: [])
        XCTAssertEqual(
            evaluate([.antigravity: try state(agNoMetadata)], active: [.antigravity]),
            .exhausted([limit(.antigravity, .weekly, pool: "Claude / GPT models")])
        )
    }

    /// Codex stage review C3. A provider without a core pool gets the card's unmapped branch: with a pool list, only
    /// the listed pools have rows, and with none, every pool has a row under its raw id.
    func testProviderWithoutACorePoolCountsWhatTheCardShows() throws {
        let alpha = try QuotaPool(validating: "alpha")
        let beta = try QuotaPool(validating: "beta")
        let windows = [try window("a", 35, pool: alpha), try window("b", 100, period: .weekly, pool: beta, resetsIn: 600)]
        let listed = ProviderState(
            lastGood: try snapshot(.claude, windows, pools: [QuotaPoolInfo(pool: alpha, displayName: "Alpha")]),
            status: .live
        )
        XCTAssertEqual(MenuBarAttention.evaluate(states: [.claude: listed], active: [.claude], corePools: [:], now: now), .plain)
        XCTAssertEqual(
            MenuBarAttention.nextChange(states: [.claude: listed], active: [.claude], corePools: [:], now: now),
            now.addingTimeInterval(1_740),
            "the unlisted pool's reset is no candidate"
        )

        let unlisted = ProviderState(lastGood: try snapshot(.claude, windows, pools: []), status: .live)
        XCTAssertEqual(
            MenuBarAttention.evaluate(states: [.claude: unlisted], active: [.claude], corePools: [:], now: now),
            .exhausted([limit(.claude, .weekly, pool: "beta")])
        )
    }

    // MARK: - 12. The deadline

    func testDeadlineCandidates() throws {
        let future = try snapshot(.claude, [window("s", 100, resetsIn: 3_600)], readAgo: -300)
        XCTAssertEqual(nextChange([.claude: try state(future)], active: [.claude]), now.addingTimeInterval(300))

        let ageOnly = try snapshot(.claude, [window("s", 40, resetsIn: 7_200)], readAgo: 60)
        XCTAssertEqual(nextChange([.claude: try state(ageOnly)], active: [.claude]), now.addingTimeInterval(1_740))

        let resetFirst = try snapshot(.claude, [window("s", 40, resetsIn: 600)], readAgo: 60)
        XCTAssertEqual(nextChange([.claude: try state(resetFirst)], active: [.claude]), now.addingTimeInterval(600))

        let stale = try snapshot(.claude, [window("s", 40, resetsIn: 7_200)], readAgo: 1_900)
        XCTAssertNil(nextChange([.claude: try state(stale)], active: [.claude]))

        let untouched = try snapshot(.antigravity, [
            UsageWindow.untouched(id: try WindowID(validating: "u"), pool: core, period: .weekly, displayLabel: "u")
        ], readAgo: 60)
        XCTAssertEqual(nextChange([.antigravity: try state(untouched)], active: [.antigravity]), now.addingTimeInterval(1_740))
    }

    func testDeadlineHasNoCandidateWhereNothingCanChange() throws {
        let fresh = try snapshot(.claude, [window("s", 40, resetsIn: 600)])
        XCTAssertNil(nextChange([.claude: try state(fresh, status: .failed("boom"))], active: [.claude]))
        XCTAssertNil(nextChange([.claude: try state(fresh)], active: [.codex]))
        XCTAssertNil(nextChange([.claude: ProviderState(lastGood: nil, status: .idle)], active: [.claude]))

        let allReset = try snapshot(.claude, [window("s", 40, resetsIn: -1)])
        XCTAssertNil(nextChange([.claude: try state(allReset)], active: [.claude]))

        // A future snapshot that could never count: empty, or every reset at or before its readAt.
        let futureEmpty = try snapshot(.claude, [], readAgo: -300)
        let futureSpent = try snapshot(.claude, [window("s", 40, resetsIn: 300)], readAgo: -300)
        XCTAssertNil(nextChange([.claude: try state(futureEmpty)], active: [.claude]))
        XCTAssertNil(nextChange([.claude: try state(futureSpent)], active: [.claude]))
    }

    /// Codex re-check N3: the earliest candidate across providers, not the first provider's.
    func testDeadlineIsTheEarliestAcrossProviders() throws {
        let claude = try state(snapshot(.claude, [window("s", 40, resetsIn: 7_200)], readAgo: 0))
        let codex = try state(snapshot(.codex, [window("s", 100, resetsIn: 30)], readAgo: 0))
        let states: [ProviderID: ProviderState] = [.claude: claude, .codex: codex]
        XCTAssertEqual(nextChange(states, active: [.claude, .codex]), now.addingTimeInterval(30))
        XCTAssertEqual(nextChange(states, active: [.codex, .claude]), now.addingTimeInterval(30))
    }
}
