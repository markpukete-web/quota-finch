import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

/// Plan `docs/superpowers/plans/2026-12-12-reset-notification.md`, "Tests, red first", tests 1 to 14. Each is a trace
/// from `scratch/reset-notification-2026-12-12/rule_d.py`, with its true cycles named.
final class LimitNotificationRuleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 2_000_000)
    private let second: TimeInterval = 1
    private let minute: TimeInterval = 60

    // MARK: - Fixtures

    private struct Reading {
        let at: TimeInterval
        let used: Double
        let reset: TimeInterval
    }

    private func reading(_ atMinutes: Double, _ used: Double, _ resetMinutes: Double) -> Reading {
        Reading(at: atMinutes * minute, used: used, reset: resetMinutes * minute)
    }

    private func counted(
        _ used: Double,
        reset: Date,
        id: String = "claude.five-hour",
        provider: ProviderID = .claude,
        period: QuotaPeriod = .session
    ) throws -> MenuBarAttentionWindow {
        let window = UsageWindow(
            id: try WindowID(validating: id),
            pool: try QuotaPool(validating: "core"),
            period: period,
            displayLabel: id,
            used: try Percentage(used: used),
            resetsAt: reset
        )
        let band: MenuBarAttentionBand? = used >= 100 ? .exhausted : (period == .session && used >= 85 ? .low : nil)
        return MenuBarAttentionWindow(
            limit: MenuBarAttentionLimit(provider: provider, poolName: nil, period: period),
            window: window,
            band: band
        )
    }

    /// Runs one window's readings through the rule in order. Returns each band told, with its minute.
    private func run(_ trace: [Reading], period: QuotaPeriod = .session) throws -> [String] {
        var records: [LimitNotificationKey: LimitNotificationRecord] = [:]
        var told: [String] = []
        for step in trace {
            let now = start.addingTimeInterval(step.at)
            let window = try counted(step.used, reset: start.addingTimeInterval(step.reset), period: period)
            let decision = LimitNotificationRule.decide(counted: [window], records: records, now: now)
            told += decision.tell.map { "\(Int(step.at / minute)) \($0.band!.rawValue)" }
            records = decision.records
        }
        return told
    }

    // MARK: - Tests 1 to 14

    func test01_oneCycleStillLowEachRead_toldOnce() throws {
        XCTAssertEqual(try run([reading(0, 86, 120), reading(5, 88, 120), reading(10, 90, 120)]), ["0 low"])
    }

    func test02_resetJitterOfOneSecond_toldOnce() throws {
        let s = 1.0 / 60
        XCTAssertEqual(try run([reading(0, 86, 120), reading(5, 87, 120 + s), reading(10, 88, 120 - s)]), ["0 low"])
    }

    /// Codex A1: a read 0.2 s after the stored reset reports the same cycle, its reset 0.7 s later.
    func test03_stillLowJustAfterTheStoredReset_toldOnce() throws {
        let s = 1.0 / 60
        XCTAssertEqual(try run([reading(0, 86, 120), reading(120 + 0.2 * s, 90, 120 + 0.7 * s)]), ["0 low"])
    }

    func test04_wobbleAcross85InOneCycle_toldOnce() throws {
        XCTAssertEqual(try run([reading(0, 86, 120), reading(5, 84.5, 120), reading(10, 86, 120)]), ["0 low"])
    }

    func test05_resetPassesAndTheNextCycleReachesLow_toldTwice() throws {
        XCTAssertEqual(
            try run([reading(0, 86, 120), reading(125, 5, 420), reading(300, 86, 420)]),
            ["0 low", "300 low"]
        )
    }

    /// Codex A8: the window reset early, at 60, while the Mac slept. The stored reset is still 120. The read at 75 is
    /// already Low in the next cycle, whose reset is 360.
    func test06_resetSleptThroughNextReadAlreadyLow_toldTwice() throws {
        XCTAssertEqual(try run([reading(0, 86, 120), reading(75, 86, 360)]), ["0 low", "75 low"])
    }

    /// Claude's weekly budgets were refilled with the reset time unchanged on 13, 18 and 20 Nov 2026
    /// (`scratch/reset-notification-2026-12-12/FINDINGS.md`, section 3).
    func test07_weeklyRefilledWithTheResetUnchanged_toldTwice_andTwoSecondMoveToldOnce() throws {
        XCTAssertEqual(
            try run([reading(0, 100, 6000), reading(100, 0, 6000), reading(2000, 100, 6000)], period: .weekly),
            ["0 exhausted", "2000 exhausted"]
        )
        XCTAssertEqual(
            try run([reading(0, 100, 6000), reading(10, 100, 6000 + 2.0 / 60)], period: .weekly),
            ["0 exhausted"]
        )
    }

    func test08_jumpFrom82To100_exhaustedOnly_lowRecorded() throws {
        XCTAssertEqual(try run([reading(0, 82, 120), reading(5, 100, 120), reading(10, 99, 120)]), ["5 exhausted"])
        let decision = LimitNotificationRule.decide(
            counted: [try counted(100, reset: start.addingTimeInterval(120 * minute))], records: [:], now: start
        )
        let low = LimitNotificationKey(provider: .claude, window: try WindowID(validating: "claude.five-hour"), band: .low)
        XCTAssertEqual(decision.records[low]?.reset, start.addingTimeInterval(120 * minute))
    }

    func test09_lowThenExhaustedInOneCycle_both_lowFirst() throws {
        XCTAssertEqual(try run([reading(0, 86, 120), reading(30, 100, 120)]), ["0 low", "30 exhausted"])
    }

    func test10_100Then99InOneSessionCycle_exhaustedOnly() throws {
        XCTAssertEqual(try run([reading(0, 100, 120), reading(5, 99, 120)]), ["0 exhausted"])
    }

    /// Production never counts this: `Eligibility` withdraws a window whose reset has passed. The rule refuses it on its
    /// own. A flagged window with no reset cannot be built: only `UsageWindow.untouched` lacks one, and it is at 0%.
    func test11_resetPassed_nothing() throws {
        XCTAssertEqual(try run([reading(0, 86, 0), reading(5, 90, 3)]), [])
    }

    func test12_recordDroppedOnlyAfter24HoursPastItsReset() throws {
        let key = LimitNotificationKey(provider: .claude, window: try WindowID(validating: "claude.five-hour"), band: .low)
        let reset = start.addingTimeInterval(120 * minute)
        let records = [key: LimitNotificationRecord(reset: reset, used: 86)]
        let ended = LimitNotificationRule.decide(counted: [], records: records, now: reset.addingTimeInterval(3_600))
        XCTAssertEqual(ended.records, records, "a record ended by time alone is kept until 24 hours past its reset")
        let expired = LimitNotificationRule.decide(counted: [], records: records, now: reset.addingTimeInterval(86_400))
        XCTAssertEqual(expired.records, [:])
    }

    /// Codex A10: the clock moves forward past the reset, where the window is withdrawn, then back.
    func test13_clockForwardPastTheResetAndBack_noSecondTell() throws {
        let reset = start.addingTimeInterval(120 * minute)
        let first = LimitNotificationRule.decide(counted: [try counted(86, reset: reset)], records: [:], now: start)
        XCTAssertEqual(first.tell.count, 1)
        let ahead = LimitNotificationRule.decide(counted: [], records: first.records, now: reset.addingTimeInterval(7_200))
        let back = LimitNotificationRule.decide(
            counted: [try counted(87, reset: reset)], records: ahead.records, now: start.addingTimeInterval(10 * minute)
        )
        XCTAssertEqual(back.tell, [])
    }

    /// Codex B2: one reading flags a Low 5-hour window and an Exhausted weekly one. Both are told, in `counted`'s order.
    func test14_twoWindowsFlaggedInOneReading_both_inOrder() throws {
        let session = try counted(90, reset: start.addingTimeInterval(120 * minute))
        let weekly = try counted(
            100, reset: start.addingTimeInterval(6_000 * minute), id: "claude.seven-day", period: .weekly
        )
        let decision = LimitNotificationRule.decide(counted: [session, weekly], records: [:], now: start)
        XCTAssertEqual(decision.tell, [session, weekly])
    }

    /// Known limits from `rule_d.py` (Codex re-check R1 and R2, stage review S9). A refill and a second use-up both
    /// between two reads look like one cycle and tell once. A reset corrected 6 minutes later tells twice, the accepted
    /// cost. At exactly 5 minutes it tells once.
    func test_knownLimitsArePinned() throws {
        XCTAssertEqual(try run([reading(0, 100, 6000), reading(180, 100, 6000)], period: .weekly), ["0 exhausted"])
        XCTAssertEqual(
            try run([reading(0, 100, 6000), reading(60, 0, 6000), reading(180, 100, 6000)], period: .weekly),
            ["0 exhausted", "180 exhausted"]
        )
        XCTAssertEqual(try run([reading(0, 86, 240), reading(60, 84, 246), reading(95, 90, 246)]), ["0 low", "95 low"])
        XCTAssertEqual(try run([reading(0, 86, 240), reading(60, 84, 245), reading(95, 90, 245)]), ["0 low"])
    }

    /// Mark, 12 Dec 2026: weekly limits notify at Low too, once per cycle. The badge still marks Low on 5-hour windows
    /// only, so the fixture's band (the badge's) is nil here, and the rule must band the window itself.
    func test_weeklyLowIsToldOncePerCycle_thenExhausted() throws {
        XCTAssertEqual(
            try run([reading(0, 86, 6000), reading(60, 90, 6000), reading(120, 100, 6000)], period: .weekly),
            ["0 low", "120 exhausted"]
        )
    }

    /// A weekly window that jumps to 100% tells Exhausted only, as a 5-hour one does: Low is recorded with it. The
    /// record check holds the Low record on its own. The told list alone stays right without it, because the guard on
    /// a live Exhausted record (Codex PR #36 review) also stops the Low (gate mutation row 30, 12 Dec 2026).
    func test_weeklyJumpToExhaustedDoesNotTellLowLater() throws {
        XCTAssertEqual(
            try run([reading(0, 50, 6000), reading(60, 100, 6000), reading(120, 97, 6000)], period: .weekly),
            ["60 exhausted"]
        )
        let reset = start.addingTimeInterval(6_000 * minute)
        let decision = LimitNotificationRule.decide(
            counted: [try counted(100, reset: reset, id: "claude.seven-day", period: .weekly)], records: [:], now: start
        )
        let low = LimitNotificationKey(provider: .claude, window: try WindowID(validating: "claude.seven-day"), band: .low)
        XCTAssertEqual(decision.records[low]?.reset, reset)
    }

    /// Codex PR #36 review: PR #35 wrote a weekly Exhausted record without its Low record. A record set from then, read
    /// in the same cycle at 99%, must not tell Low after Exhausted.
    func test_weeklyExhaustedRecordWithoutLow_doesNotTellLowLater() throws {
        let reset = start.addingTimeInterval(6_000 * minute)
        let weekly = try counted(99, reset: reset, id: "claude.seven-day", period: .weekly)
        let exhausted = LimitNotificationKey(provider: .claude, window: weekly.window.id, band: .exhausted)
        let decision = LimitNotificationRule.decide(
            counted: [weekly], records: [exhausted: LimitNotificationRecord(reset: reset, used: 100)], now: start
        )
        XCTAssertEqual(decision.tell, [])
    }

    func test_eachProviderAndWindowKeepsItsOwnRecord() throws {
        let reset = start.addingTimeInterval(120 * minute)
        let claude = try counted(90, reset: reset)
        let codex = try counted(90, reset: reset, id: "codex.primary", provider: .codex)
        let first = LimitNotificationRule.decide(counted: [claude], records: [:], now: start)
        let second = LimitNotificationRule.decide(counted: [claude, codex], records: first.records, now: start)
        XCTAssertEqual(second.tell, [codex])
    }
}
