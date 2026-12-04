import XCTest
@testable import UsageBarDomain

final class DailyUsageTests: XCTestCase {
    private static let brisbane: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Australia/Brisbane")!
        return cal
    }()

    private let cal = DailyUsageTests.brisbane
    private let weeklyID = try! WindowID(validating: "claude.seven-day")

    private func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 0,
        _ minute: Int = 0,
        _ second: Int = 0,
        in calendar: Calendar? = nil
    ) -> Date {
        let c = calendar ?? cal
        return c.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    /// `resetsAt` nil is an untouched window (Antigravity since 24 Nov 2026).
    private func point(_ t: Date, _ used: Double, resetsAt: Date?) throws -> HistoryPoint {
        HistoryPoint(t: t, used: try Percentage(used: used), resetsAt: resetsAt)
    }

    private func anchoredLine(
        segments: [[HistoryPoint]],
        label: String = "7d"
    ) -> HistoryLine {
        guard let firstSeg = segments.first, let firstPt = firstSeg.first else {
            return HistoryLine(window: weeklyID, period: .weekly, displayLabel: label, segments: segments)
        }
        let firstMidnight = cal.startOfDay(for: firstPt.t)
        let anchorTime = firstMidnight.addingTimeInterval(-5 * 60)
        let anchor = HistoryPoint(t: anchorTime, used: firstPt.used, resetsAt: firstPt.resetsAt)
        var anchoredSegments = segments
        anchoredSegments[0] = [anchor] + firstSeg
        return HistoryLine(window: weeklyID, period: .weekly, displayLabel: label, segments: anchoredSegments)
    }

    private func assertAmountEqual(
        _ actual: DayAmount,
        percent: Double,
        unplaced: Double = 0,
        doubtful: Double = 0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.percent, percent, accuracy: 0.001, "percent mismatch", file: file, line: line)
        XCTAssertEqual(actual.unplaced, unplaced, accuracy: 0.001, "unplaced mismatch", file: file, line: line)
        XCTAssertEqual(actual.doubtful, doubtful, accuracy: 0.001, "doubtful mismatch", file: file, line: line)
    }

    private func assertDayUsed(
        _ day: DayUse,
        percent: Double,
        unplaced: Double = 0,
        doubtful: Double = 0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .used(amount) = day.kind else {
            XCTFail("Expected .used, got \(day.kind)", file: file, line: line)
            return
        }
        assertAmountEqual(amount, percent: percent, unplaced: unplaced, doubtful: doubtful, file: file, line: line)
    }

    private func runSingleDayAnchored(
        segments: [[HistoryPoint]],
        offStretches: [ProviderOffStretch] = [],
        dayYear: Int = 2026,
        dayMonth: Int = 10,
        dayDay: Int = 20
    ) throws -> DayUse {
        let line = anchoredLine(segments: segments)
        let rangeStart = date(dayYear, dayMonth, dayDay, 0, 0)
        let now = date(dayYear, dayMonth, dayDay, 23, 59)
        let result = try XCTUnwrap(
            DailyUsage.windowDays(line: line, offStretches: offStretches, rangeStart: rangeStart, now: now, calendar: cal)
        )
        XCTAssertEqual(result.days.count, 1)
        return result.days[0]
    }

    // MARK: - Untouched windows (plan 2026-11-25-antigravity-untouched-window.md, T8)

    // A used window that comes back with no reset was refilled, so it is a reset outright. The segments are the ones
    // history draws: the refill breaks the line, first use after it does not.
    func testRefillToUntouchedIsAResetSoThePeakClears() throws {
        let r = date(2026, 10, 24, 0, 0)
        let rNew = date(2026, 10, 27, 9, 10)
        let day = try runSingleDayAnchored(segments: [
            [try point(date(2026, 10, 20, 9, 0), 54, resetsAt: r)],
            [try point(date(2026, 10, 20, 9, 5), 0, resetsAt: nil),
             try point(date(2026, 10, 20, 9, 10), 10, resetsAt: rNew)],
        ])
        assertDayUsed(day, percent: 10, doubtful: 0)
    }

    // The same with a dated zero first. That zero leaves the old peak in place, so only the refill can clear it.
    func testRefillAfterADatedZeroIsAResetSoThePeakClears() throws {
        let r = date(2026, 10, 24, 0, 0)
        let rNew = date(2026, 10, 27, 9, 15)
        let day = try runSingleDayAnchored(segments: [
            [try point(date(2026, 10, 20, 9, 0), 54, resetsAt: r),
             try point(date(2026, 10, 20, 9, 5), 0, resetsAt: r)],
            [try point(date(2026, 10, 20, 9, 10), 0, resetsAt: nil),
             try point(date(2026, 10, 20, 9, 15), 10, resetsAt: rNew)],
        ])
        assertDayUsed(day, percent: 10, doubtful: 0)
    }

    // MARK: - D1 & D2 Rule Table

    func testRisesCountOnTheirDay() throws {
        let r = date(2026, 10, 25, 0, 0)
        let pts = [
            try point(date(2026, 10, 20, 9, 0), 10, resetsAt: r),
            try point(date(2026, 10, 20, 9, 5), 12, resetsAt: r),
            try point(date(2026, 10, 20, 9, 10), 15, resetsAt: r),
        ]
        let day = try runSingleDayAnchored(segments: [pts])
        assertDayUsed(day, percent: 5)
    }

    func testScheduledResetCountsFromZero() throws {
        let r0 = date(2026, 10, 20, 7, 0)
        let r1 = date(2026, 10, 27, 7, 0)
        let day = try runSingleDayAnchored(segments: [
            [try point(date(2026, 10, 20, 0, 54), 86, resetsAt: r0)],
            [try point(date(2026, 10, 20, 14, 39), 1, resetsAt: r1)],
        ])
        assertDayUsed(day, percent: 1)
    }

    func testEarlyResetCountsFromZero() throws {
        let r = date(2026, 10, 25, 0, 0)
        let rNew = r.addingTimeInterval(51 * 3600)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 13, 49), 98, resetsAt: r),
            try point(date(2026, 10, 20, 13, 54), 3, resetsAt: rNew),
            try point(date(2026, 10, 20, 13, 59), 4, resetsAt: rNew),
        ]])
        assertDayUsed(day, percent: 4)
    }

    func testResetTimeMovedEarlierIsNotAReset() throws {
        let r = date(2026, 10, 25, 0, 0)
        let rEarlier = r.addingTimeInterval(-2 * 3600)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 9, 0), 40, resetsAt: r),
            try point(date(2026, 10, 20, 9, 5), 39.5, resetsAt: rEarlier),
            try point(date(2026, 10, 20, 9, 10), 40.5, resetsAt: rEarlier),
        ]])
        assertDayUsed(day, percent: 0.5)
    }

    func testDayCanPassOneHundred() throws {
        let r = date(2026, 10, 25, 0, 0)
        let rMoved = r.addingTimeInterval(51 * 3600)
        var pts: [HistoryPoint] = []
        // 00:04 79 to 13:49 98 by +1 steps (19 rises -> 19)
        let startRise = date(2026, 10, 20, 0, 4)
        let endFirst = date(2026, 10, 20, 13, 49)
        for i in 0...19 {
            let t = i == 19 ? endFirst : startRise.addingTimeInterval(Double(i) * 300)
            pts.append(try point(t, Double(79 + i), resetsAt: r))
        }
        // Moved reset to 0, then 0 to 85 by +1 to 23:55
        let startSecond = date(2026, 10, 20, 13, 54)
        let endDay = date(2026, 10, 20, 23, 55)
        for i in 0...85 {
            let t = i == 85 ? endDay : startSecond.addingTimeInterval(Double(i) * 300)
            pts.append(try point(t, Double(i), resetsAt: rMoved))
        }
        let day = try runSingleDayAnchored(segments: [pts])
        assertDayUsed(day, percent: 104)
    }

    func testResetTimeWobbleIsNotAReset() throws {
        let r = date(2026, 10, 25, 0, 0)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 9, 0), 71.34, resetsAt: r),
            try point(date(2026, 10, 20, 9, 5), 70.94, resetsAt: r.addingTimeInterval(1)),
            try point(date(2026, 10, 20, 9, 10), 71.35, resetsAt: r),
        ]])
        assertDayUsed(day, percent: 0.01)
    }

    func testMoveUnderAnHourIsNotAReset() throws {
        let r = date(2026, 10, 25, 0, 0)
        let rPlus47 = r.addingTimeInterval(47 * 60)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 9, 0), 40, resetsAt: r),
            try point(date(2026, 10, 20, 9, 5), 39.6, resetsAt: rPlus47),
            try point(date(2026, 10, 20, 9, 10), 40.2, resetsAt: rPlus47),
        ]])
        assertDayUsed(day, percent: 0.2)
    }

    func testUnmarkedDropCountsFromTheNewReading() throws {
        let r = date(2026, 10, 25, 0, 0)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 9, 0), 48, resetsAt: r),
            try point(date(2026, 10, 20, 9, 5), 1, resetsAt: r),
            try point(date(2026, 10, 20, 9, 10), 4, resetsAt: r),
        ]])
        assertDayUsed(day, percent: 3, doubtful: 3)
    }

    func testUnmarkedDropToZero() throws {
        let r = date(2026, 10, 25, 0, 0)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 9, 0), 48, resetsAt: r),
            try point(date(2026, 10, 20, 9, 5), 0, resetsAt: r),
            try point(date(2026, 10, 20, 9, 10), 3, resetsAt: r),
        ]])
        assertDayUsed(day, percent: 3, doubtful: 3)
    }

    func testReboundAfterADropIsDoubtful() throws {
        let r = date(2026, 10, 25, 0, 0)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 9, 0), 40, resetsAt: r),
            try point(date(2026, 10, 20, 9, 5), 38.5, resetsAt: r),
            try point(date(2026, 10, 20, 9, 10), 40, resetsAt: r),
            try point(date(2026, 10, 20, 9, 15), 38.5, resetsAt: r),
            try point(date(2026, 10, 20, 9, 20), 40, resetsAt: r),
        ]])
        assertDayUsed(day, percent: 3, doubtful: 3)
    }

    func testRiseAboveTheOldPeakIsNotDoubtful() throws {
        let r = date(2026, 10, 25, 0, 0)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 9, 0), 40, resetsAt: r),
            try point(date(2026, 10, 20, 9, 5), 38.5, resetsAt: r),
            try point(date(2026, 10, 20, 9, 10), 42, resetsAt: r),
        ]])
        assertDayUsed(day, percent: 3.5, doubtful: 1.5)
    }

    func testResetClearsDoubt() throws {
        let r = date(2026, 10, 25, 0, 0)
        let rNext = date(2026, 11, 1, 0, 0)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 9, 0), 40, resetsAt: r),
            try point(date(2026, 10, 20, 9, 5), 30, resetsAt: r),
            try point(date(2026, 10, 20, 9, 10), 3, resetsAt: rNext),
            try point(date(2026, 10, 20, 9, 15), 10, resetsAt: rNext),
        ]])
        assertDayUsed(day, percent: 10)
    }

    func testPassedResetWithoutADropCountsFromZero() throws {
        let r0 = date(2026, 10, 20, 10, 3)
        let r1 = date(2026, 10, 27, 10, 3)
        let day = try runSingleDayAnchored(segments: [
            [try point(date(2026, 10, 20, 10, 0), 5, resetsAt: r0)],
            [try point(date(2026, 10, 20, 10, 5), 7, resetsAt: r1)],
        ])
        assertDayUsed(day, percent: 7)
    }

    func testMovedResetTimeAloneIsARise() throws {
        let r = date(2026, 10, 25, 0, 0)
        let rPlus2h = r.addingTimeInterval(2 * 3600)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 10, 0), 5, resetsAt: r),
            try point(date(2026, 10, 20, 10, 5), 7, resetsAt: rPlus2h),
        ]])
        assertDayUsed(day, percent: 2)
    }

    func testGapInsideADayIsPlaced() throws {
        let r = date(2026, 10, 25, 0, 0)
        let day = try runSingleDayAnchored(segments: [
            [try point(date(2026, 10, 20, 9, 0), 20, resetsAt: r)],
            [try point(date(2026, 10, 20, 15, 0), 30, resetsAt: r)],
        ])
        assertDayUsed(day, percent: 10)
    }

    func testGapAcrossMidnightIsUnplaced() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = anchoredLine(segments: [
            [try point(date(2026, 10, 20, 23, 0), 20, resetsAt: r)],
            [try point(date(2026, 10, 21, 7, 0), 30, resetsAt: r)],
        ])
        let rangeStart = date(2026, 10, 20, 0, 0)
        let now = date(2026, 10, 21, 12, 0)
        let result = try XCTUnwrap(DailyUsage.windowDays(line: line, offStretches: [], rangeStart: rangeStart, now: now, calendar: cal))
        XCTAssertEqual(result.days.count, 2)
        assertDayUsed(result.days[0], percent: 0)
        assertDayUsed(result.days[1], percent: 0, unplaced: 10)
    }

    func testReboundAcrossABreakIsUnplacedWithoutDoubt() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = anchoredLine(segments: [
            [
                try point(date(2026, 10, 20, 22, 55), 40, resetsAt: r),
                try point(date(2026, 10, 20, 23, 0), 38.5, resetsAt: r),
            ],
            [try point(date(2026, 10, 21, 7, 0), 40, resetsAt: r)],
        ])
        let rangeStart = date(2026, 10, 20, 0, 0)
        let now = date(2026, 10, 21, 12, 0)
        let result = try XCTUnwrap(DailyUsage.windowDays(line: line, offStretches: [], rangeStart: rangeStart, now: now, calendar: cal))
        XCTAssertEqual(result.days.count, 2)
        assertDayUsed(result.days[0], percent: 0)
        assertDayUsed(result.days[1], percent: 0, unplaced: 1.5, doubtful: 0)
    }

    func testResetInAGapIsPlacedFromTheResetTime() throws {
        let r0 = date(2026, 10, 21, 7, 0)
        let r1 = date(2026, 10, 28, 7, 0)
        let line = anchoredLine(segments: [
            [try point(date(2026, 10, 20, 23, 27), 80, resetsAt: r0)],
            [try point(date(2026, 10, 21, 20, 14), 5, resetsAt: r1)],
        ])
        let rangeStart = date(2026, 10, 20, 0, 0)
        let now = date(2026, 10, 21, 22, 0)
        let result = try XCTUnwrap(DailyUsage.windowDays(line: line, offStretches: [], rangeStart: rangeStart, now: now, calendar: cal))
        XCTAssertEqual(result.days.count, 2)
        assertDayUsed(result.days[1], percent: 5)
    }

    func testResetInAGapBeforeMidnightIsUnplaced() throws {
        let r0 = date(2026, 10, 20, 23, 0)
        let r1 = date(2026, 10, 27, 23, 0)
        let line = anchoredLine(segments: [
            [try point(date(2026, 10, 20, 22, 0), 80, resetsAt: r0)],
            [try point(date(2026, 10, 21, 8, 0), 5, resetsAt: r1)],
        ])
        let rangeStart = date(2026, 10, 20, 0, 0)
        let now = date(2026, 10, 21, 12, 0)
        let result = try XCTUnwrap(DailyUsage.windowDays(line: line, offStretches: [], rangeStart: rangeStart, now: now, calendar: cal))
        XCTAssertEqual(result.days.count, 2)
        assertDayUsed(result.days[1], percent: 0, unplaced: 5)
    }

    func testEarlyResetInAGapIsPlacedFromThePreviousReading() throws {
        let r0 = date(2026, 10, 23, 0, 0)
        let r1 = date(2026, 10, 27, 0, 0)
        let day = try runSingleDayAnchored(segments: [
            [try point(date(2026, 10, 20, 10, 0), 50, resetsAt: r0)],
            [try point(date(2026, 10, 20, 15, 0), 2, resetsAt: r1)],
        ])
        assertDayUsed(day, percent: 2)
    }

    func testPairAcrossMidnightInsideASegmentGoesToTheLaterDay() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = anchoredLine(segments: [[
            try point(date(2026, 10, 20, 23, 58), 10, resetsAt: r),
            try point(date(2026, 10, 21, 0, 3), 12, resetsAt: r),
        ]])
        let rangeStart = date(2026, 10, 20, 0, 0)
        let now = date(2026, 10, 21, 12, 0)
        let result = try XCTUnwrap(DailyUsage.windowDays(line: line, offStretches: [], rangeStart: rangeStart, now: now, calendar: cal))
        XCTAssertEqual(result.days.count, 2)
        assertDayUsed(result.days[0], percent: 0)
        assertDayUsed(result.days[1], percent: 2)
    }

    // MARK: - Day Kinds, Ranges & Builder

    func testDaysBeforeTheFirstPointAreNoReadings() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = HistoryLine(
            window: weeklyID,
            period: .weekly,
            displayLabel: "7d",
            segments: [[try point(date(2026, 10, 12, 12, 0), 40, resetsAt: r)]]
        )
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [],
            rangeStart: date(2026, 10, 10, 0, 0),
            now: date(2026, 10, 14, 12, 0),
            calendar: cal
        ))
        XCTAssertEqual(result.days.count, 5)
        XCTAssertEqual(result.days[0].kind, .noReadings)
        XCTAssertEqual(result.days[1].kind, .noReadings)
        guard case .startsMidDay = result.days[2].kind else {
            XCTFail("Expected .startsMidDay on day 3, got \(result.days[2].kind)")
            return
        }
    }

    func testOffBeforeTheFirstPointIsOff() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = HistoryLine(
            window: weeklyID,
            period: .weekly,
            displayLabel: "7d",
            segments: [[try point(date(2026, 10, 12, 12, 0), 40, resetsAt: r)]]
        )
        let off = ProviderOffStretch(from: date(2026, 10, 10, 0, 0), until: date(2026, 10, 12, 0, 0))
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [off],
            rangeStart: date(2026, 10, 10, 0, 0),
            now: date(2026, 10, 14, 12, 0),
            calendar: cal
        ))
        XCTAssertEqual(result.days.count, 5)
        XCTAssertEqual(result.days[0].kind, .off)
        XCTAssertEqual(result.days[1].kind, .off)
    }

    func testFirstPointDayStartsMidDay() throws {
        let r = date(2026, 10, 25, 0, 0)
        let firstT = date(2026, 10, 11, 12, 0)
        let line = HistoryLine(
            window: weeklyID,
            period: .weekly,
            displayLabel: "7d",
            segments: [[
                try point(firstT, 40, resetsAt: r),
                try point(date(2026, 10, 11, 12, 5), 42, resetsAt: r),
                try point(date(2026, 10, 11, 12, 10), 43, resetsAt: r),
            ]]
        )
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [],
            rangeStart: date(2026, 10, 10, 0, 0),
            now: date(2026, 10, 11, 18, 0),
            calendar: cal
        ))
        XCTAssertEqual(result.days.count, 2)
        XCTAssertEqual(result.days[0].kind, .noReadings)
        guard case let .startsMidDay(firstReading: t, since: since) = result.days[1].kind else {
            XCTFail("Expected .startsMidDay on day 2, got \(result.days[1].kind)")
            return
        }
        XCTAssertEqual(t, firstT)
        assertAmountEqual(since, percent: 3)
    }

    func testFirstPointAtMidnightIsAFullDay() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = HistoryLine(
            window: weeklyID,
            period: .weekly,
            displayLabel: "7d",
            segments: [[
                try point(date(2026, 10, 11, 0, 0), 40, resetsAt: r),
                try point(date(2026, 10, 11, 0, 5), 42, resetsAt: r),
            ]]
        )
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [],
            rangeStart: date(2026, 10, 10, 0, 0),
            now: date(2026, 10, 11, 12, 0),
            calendar: cal
        ))
        XCTAssertEqual(result.days.count, 2)
        assertDayUsed(result.days[1], percent: 2)
    }

    func testZeroUseDayIsUsedNotNoReadings() throws {
        let r = date(2026, 10, 25, 0, 0)
        let day = try runSingleDayAnchored(segments: [[
            try point(date(2026, 10, 20, 9, 0), 20, resetsAt: r),
            try point(date(2026, 10, 20, 12, 0), 20, resetsAt: r),
            try point(date(2026, 10, 20, 15, 0), 20, resetsAt: r),
        ]])
        assertDayUsed(day, percent: 0)
    }

    func testDayWithoutPointsIsNoReadings() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = anchoredLine(segments: [
            [try point(date(2026, 10, 10, 9, 0), 20, resetsAt: r)],
            [try point(date(2026, 10, 12, 9, 0), 20, resetsAt: r)],
        ])
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [],
            rangeStart: date(2026, 10, 10, 0, 0),
            now: date(2026, 10, 12, 12, 0),
            calendar: cal
        ))
        XCTAssertEqual(result.days.count, 3)
        XCTAssertEqual(result.days[1].kind, .noReadings)
    }

    func testWholeDayOffIsOff() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = anchoredLine(segments: [
            [try point(date(2026, 10, 10, 9, 0), 20, resetsAt: r)],
            [try point(date(2026, 10, 12, 9, 0), 20, resetsAt: r)],
        ])
        let off = ProviderOffStretch(from: date(2026, 10, 10, 23, 0), until: date(2026, 10, 12, 1, 0))
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [off],
            rangeStart: date(2026, 10, 10, 0, 0),
            now: date(2026, 10, 12, 12, 0),
            calendar: cal
        ))
        XCTAssertEqual(result.days.count, 3)
        XCTAssertEqual(result.days[1].kind, .off)
    }

    func testAdjacentOffStretchesCoverADay() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = anchoredLine(segments: [
            [try point(date(2026, 10, 10, 9, 0), 20, resetsAt: r)],
            [try point(date(2026, 10, 12, 9, 0), 20, resetsAt: r)],
        ])
        let offs = [
            ProviderOffStretch(from: date(2026, 10, 11, 0, 0), until: date(2026, 10, 11, 12, 0)),
            ProviderOffStretch(from: date(2026, 10, 11, 12, 0), until: date(2026, 10, 12, 0, 0)),
        ]
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: offs,
            rangeStart: date(2026, 10, 10, 0, 0),
            now: date(2026, 10, 12, 12, 0),
            calendar: cal
        ))
        XCTAssertEqual(result.days.count, 3)
        XCTAssertEqual(result.days[1].kind, .off)
    }

    func testPartDayOffWithoutPointsIsNoReadings() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = anchoredLine(segments: [
            [try point(date(2026, 10, 10, 9, 0), 20, resetsAt: r)],
            [try point(date(2026, 10, 12, 9, 0), 20, resetsAt: r)],
        ])
        let off = ProviderOffStretch(from: date(2026, 10, 10, 23, 0), until: date(2026, 10, 11, 12, 0))
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [off],
            rangeStart: date(2026, 10, 10, 0, 0),
            now: date(2026, 10, 12, 12, 0),
            calendar: cal
        ))
        XCTAssertEqual(result.days.count, 3)
        XCTAssertEqual(result.days[1].kind, .noReadings)
    }

    func testTodayIsLastAndMarked() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = anchoredLine(segments: [[try point(date(2026, 10, 19, 9, 0), 20, resetsAt: r)]])
        let off = ProviderOffStretch(from: date(2026, 10, 20, 0, 0), until: nil)
        let now = date(2026, 10, 20, 14, 0)
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [off],
            rangeStart: date(2026, 10, 19, 0, 0),
            now: now,
            calendar: cal
        ))
        let last = try XCTUnwrap(result.days.last)
        XCTAssertEqual(last.start, date(2026, 10, 20, 0, 0))
        XCTAssertTrue(last.isToday)
        XCTAssertEqual(last.kind, .off)
        XCTAssertFalse(result.days[0].isToday)
    }

    func testTodayAtMidnightIsNoReadings() throws {
        let r = date(2026, 10, 25, 0, 0)
        let line = anchoredLine(segments: [[try point(date(2026, 10, 19, 9, 0), 20, resetsAt: r)]])
        let off = ProviderOffStretch(from: date(2026, 10, 19, 23, 0), until: nil)
        let now = date(2026, 10, 20, 0, 0)
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [off],
            rangeStart: date(2026, 10, 19, 0, 0),
            now: now,
            calendar: cal
        ))
        let last = try XCTUnwrap(result.days.last)
        XCTAssertEqual(last.start, date(2026, 10, 20, 0, 0))
        XCTAssertTrue(last.isToday)
        XCTAssertEqual(last.kind, .noReadings)
    }

    func testFirstPartialDayIsNotShown() {
        let now = date(2026, 10, 14, 12, 0)
        XCTAssertEqual(
            DailyUsage.firstDay(rangeStart: date(2026, 10, 10, 10, 0), now: now, calendar: cal),
            date(2026, 10, 11, 0, 0)
        )
        XCTAssertEqual(
            DailyUsage.firstDay(rangeStart: date(2026, 10, 11, 0, 0), now: now, calendar: cal),
            date(2026, 10, 11, 0, 0)
        )
    }

    func testRecordingThatBeganTodayShowsToday() {
        XCTAssertEqual(
            DailyUsage.firstDay(
                rangeStart: date(2026, 10, 20, 9, 0),
                now: date(2026, 10, 20, 14, 0),
                calendar: cal
            ),
            date(2026, 10, 20, 0, 0)
        )
    }

    func testDaylightSavingDayIsOneDay() throws {
        var sydney = Calendar(identifier: .gregorian)
        sydney.timeZone = TimeZone(identifier: "Australia/Sydney")!
        let r = date(2026, 10, 10, 0, 0, in: sydney)
        let anchorTime = date(2026, 10, 2, 23, 55, in: sydney)
        let oct3 = date(2026, 10, 3, 9, 0, in: sydney)
        let oct4Noon = date(2026, 10, 4, 12, 0, in: sydney)
        let oct5 = date(2026, 10, 5, 9, 0, in: sydney)
        let line = HistoryLine(
            window: weeklyID,
            period: .weekly,
            displayLabel: "7d",
            segments: [[
                try point(anchorTime, 10, resetsAt: r),
                try point(oct3, 10, resetsAt: r),
                try point(oct4Noon, 15, resetsAt: r),
                try point(oct5, 17, resetsAt: r),
            ]]
        )
        let result = try XCTUnwrap(DailyUsage.windowDays(
            line: line,
            offStretches: [],
            rangeStart: date(2026, 10, 3, 0, 0, in: sydney),
            now: date(2026, 10, 5, 12, 0, in: sydney),
            calendar: sydney
        ))
        XCTAssertEqual(result.days.count, 3)
        XCTAssertEqual(result.days[0].start, date(2026, 10, 3, 0, 0, in: sydney))
        XCTAssertEqual(result.days[1].start, date(2026, 10, 4, 0, 0, in: sydney))
        XCTAssertEqual(result.days[2].start, date(2026, 10, 5, 0, 0, in: sydney))
        XCTAssertEqual(result.days[1].start.timeIntervalSince(result.days[0].start), 24 * 3600, accuracy: 0.001)
        XCTAssertEqual(result.days[2].start.timeIntervalSince(result.days[1].start), 23 * 3600, accuracy: 0.001)
        assertDayUsed(result.days[1], percent: 5)
        assertDayUsed(result.days[2], percent: 2)
    }

    func testSessionLineHasNoDays() throws {
        let sessionID = try WindowID(validating: "claude.five-hour")
        let r = date(2026, 10, 21, 0, 0)
        let line = HistoryLine(
            window: sessionID,
            period: .session,
            displayLabel: "5h",
            segments: [[try point(date(2026, 10, 20, 9, 0), 10, resetsAt: r)]]
        )
        XCTAssertNil(DailyUsage.windowDays(
            line: line,
            offStretches: [],
            rangeStart: date(2026, 10, 20, 0, 0),
            now: date(2026, 10, 20, 12, 0),
            calendar: cal
        ))
    }

    func testProviderDaysKeepLineOrderAndSkipSessions() throws {
        let sID = try WindowID(validating: "test.session")
        let aID = try WindowID(validating: "test.weekly-a")
        let bID = try WindowID(validating: "test.weekly-b")
        let r = date(2026, 10, 25, 0, 0)
        let t = date(2026, 10, 20, 9, 0)
        let pt = try point(t, 10, resetsAt: r)
        let providerHistory = ProviderHistory(
            provider: .claude,
            isRegistered: true,
            canChart: true,
            lines: [
                HistoryLine(window: sID, period: .session, displayLabel: "5h", segments: [[pt]]),
                HistoryLine(window: aID, period: .weekly, displayLabel: "A", segments: [[pt]]),
                HistoryLine(window: bID, period: .weekly, displayLabel: "B", segments: [[pt]]),
            ],
            failures: []
        )
        let start = date(2026, 10, 19, 0, 0)
        let end = date(2026, 10, 20, 12, 0)
        let history = UsageHistory(
            span: .month,
            start: start,
            end: end,
            providers: [providerHistory],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        let days = DailyUsage.providerDays(providerHistory, history: history, calendar: cal)
        XCTAssertEqual(days.map(\.window), [aID, bID])
    }

    func testProviderDaysFromBuilderLines() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.seven-day")
        let resetFixed = date(2026, 10, 22, 9, 0)
        let resetNext = date(2026, 10, 27, 9, 0)
        let now = date(2026, 10, 20, 11, 0)

        func readingSample(at t: Date, used: Double, resetsAt: Date) throws -> UsageSample {
            let w = UsageWindow(id: winID, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: used), resetsAt: resetsAt)
            let snap = ProviderSnapshot(
                provider: provider,
                reading: ProviderReading(windows: [w], pools: []),
                source: try SourceID(validating: "claude.test"),
                sourceDisplayName: "Test",
                readAt: t
            )
            return UsageSample(v: 1, t: t, provider: provider, outcome: UsageSample.liveOutcome, snapshot: snap)
        }

        let samples: [UsageSample] = [
            try readingSample(at: date(2026, 10, 19, 23, 55), used: 10, resetsAt: resetFixed),
            try readingSample(at: date(2026, 10, 20, 9, 0), used: 10, resetsAt: resetFixed),
            try readingSample(at: date(2026, 10, 20, 9, 5), used: 15, resetsAt: resetFixed),
            UsageSample(v: 1, t: date(2026, 10, 20, 9, 10), provider: provider, outcome: "transport", snapshot: nil),
            try readingSample(at: date(2026, 10, 20, 9, 20), used: 18, resetsAt: resetFixed),
            try readingSample(at: date(2026, 10, 20, 9, 45), used: 20, resetsAt: resetFixed),
            try readingSample(at: date(2026, 10, 20, 10, 0), used: 0, resetsAt: resetNext),
        ]

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: samples,
            span: .month,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        let prov = try XCTUnwrap(history.providers.first { $0.provider == provider })
        let windowDaysList = DailyUsage.providerDays(prov, history: history, calendar: cal)
        XCTAssertEqual(windowDaysList.count, 1)
        let lastDay = try XCTUnwrap(windowDaysList[0].days.last)
        XCTAssertEqual(lastDay.start, date(2026, 10, 20, 0, 0))
        assertDayUsed(lastDay, percent: 10)
    }

    func testFirstRecordingDayFromBuilderLines() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.seven-day")
        let resetsAt = date(2026, 10, 27, 9, 0)
        let firstT = date(2026, 10, 20, 9, 0)
        let now = date(2026, 10, 20, 14, 0)

        func readingSample(at t: Date, used: Double) throws -> UsageSample {
            let w = UsageWindow(id: winID, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: used), resetsAt: resetsAt)
            let snap = ProviderSnapshot(
                provider: provider,
                reading: ProviderReading(windows: [w], pools: []),
                source: try SourceID(validating: "claude.test"),
                sourceDisplayName: "Test",
                readAt: t
            )
            return UsageSample(v: 1, t: t, provider: provider, outcome: UsageSample.liveOutcome, snapshot: snap)
        }

        let samples = [
            try readingSample(at: firstT, used: 10),
            try readingSample(at: date(2026, 10, 20, 9, 5), used: 12),
            try readingSample(at: date(2026, 10, 20, 9, 10), used: 15),
        ]

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: samples,
            span: .month,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: firstT,
            someHistoryUnreadable: false
        )
        let prov = try XCTUnwrap(history.providers.first { $0.provider == provider })
        let windowDaysList = DailyUsage.providerDays(prov, history: history, calendar: cal)
        XCTAssertEqual(windowDaysList.count, 1)
        XCTAssertEqual(windowDaysList[0].days.count, 1)
        let onlyDay = windowDaysList[0].days[0]
        XCTAssertEqual(onlyDay.start, date(2026, 10, 20, 0, 0))
        XCTAssertTrue(onlyDay.isToday)
        guard case let .startsMidDay(firstReading: t, since: since) = onlyDay.kind else {
            XCTFail("Expected .startsMidDay, got \(onlyDay.kind)")
            return
        }
        XCTAssertEqual(t, firstT)
        assertAmountEqual(since, percent: 5)
    }
}
