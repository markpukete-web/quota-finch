import Foundation
import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

@MainActor
final class DailyUsagePresentationTests: XCTestCase {
    private var cal: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Australia/Brisbane")!
        calendar.locale = Locale(identifier: "en_AU")
        calendar.firstWeekday = 2
        return calendar
    }

    private func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0, minute: Int = 0) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = 0
        return cal.date(from: components)!
    }

    private func makeWindow(days: [DayUse], label: String = "All models") throws -> WindowDays {
        WindowDays(
            window: try WindowID(validating: "claude.7d"),
            displayLabel: label,
            days: days
        )
    }

    func testLevelForKindAndThresholds() {
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 0))), 0)
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 0.1))), 1)
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 7.1))), 1)
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 100.0 / 14.0))), 2)
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 14.2))), 2)
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 100.0 / 7.0))), 3)
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 28.5))), 3)
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 200.0 / 7.0))), 4)
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 150))), 4)

        // The plan's values, either side of each bound (Task 3 Step 1).
        for (percent, level) in [(0.01, 1), (7.14, 1), (7.15, 2), (14.28, 2), (14.29, 3), (28.57, 3), (28.58, 4), (100, 4), (104, 4)] {
            XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: percent))), level, "\(percent)")
        }
        // A square draws only the placed figure. Unplaced and doubtful use are in the readout, not the colour.
        XCTAssertEqual(DailyUsagePresentation.level(for: .used(DayAmount(percent: 10, unplaced: 50, doubtful: 10))), 2)

        XCTAssertNil(DailyUsagePresentation.level(for: .noReadings))
        XCTAssertNil(DailyUsagePresentation.level(for: .off))
        XCTAssertNil(
            DailyUsagePresentation.level(
                for: .startsMidDay(firstReading: day(2026, 10, 20, hour: 9, minute: 30), since: DayAmount(percent: 25))
            )
        )
    }

    func testPercentTextRoundingAndSubOnePercent() {
        XCTAssertEqual(DailyUsagePresentation.percentText(0), "0%")
        XCTAssertEqual(DailyUsagePresentation.percentText(0.1), "under 1%")
        XCTAssertEqual(DailyUsagePresentation.percentText(0.49), "under 1%")
        XCTAssertEqual(DailyUsagePresentation.percentText(0.5), "1%")
        XCTAssertEqual(DailyUsagePresentation.percentText(14.4), "14%")
        XCTAssertEqual(DailyUsagePresentation.percentText(14.6), "15%")
        XCTAssertEqual(DailyUsagePresentation.percentText(120.0), "120%")
        XCTAssertEqual(DailyUsagePresentation.percentText(0.3), "under 1%")
        XCTAssertEqual(DailyUsagePresentation.percentText(31.6), "32%")
        XCTAssertEqual(DailyUsagePresentation.percentText(104), "104%")
    }

    func testDayText() {
        let today = DayUse(start: day(2026, 10, 21), isToday: true, kind: .noReadings)
        let tuesday = DayUse(start: day(2026, 10, 20), isToday: false, kind: .noReadings)

        XCTAssertEqual(DailyUsagePresentation.dayText(today, calendar: cal), "Today so far")
        XCTAssertEqual(DailyUsagePresentation.dayText(tuesday, calendar: cal), "Tue 20 Oct")
    }

    func testCellText() throws {
        let tuesdayStart = day(2026, 10, 20)
        let todayStart = day(2026, 10, 21)
        let firstReading = day(2026, 10, 21, hour: 9, minute: 15)
        let shortStart = CoordinatorStatusItem.shortTime(firstReading, in: cal.timeZone)

        let usedPlain = DayUse(start: tuesdayStart, isToday: false, kind: .used(DayAmount(percent: 22)))
        let usedDoubt = DayUse(start: tuesdayStart, isToday: false, kind: .used(DayAmount(percent: 22, doubtful: 5)))
        let usedUnplaced = DayUse(start: tuesdayStart, isToday: false, kind: .used(DayAmount(percent: 22, unplaced: 8)))
        let usedBoth = DayUse(
            start: tuesdayStart,
            isToday: false,
            kind: .used(DayAmount(percent: 22, unplaced: 8, doubtful: 5))
        )
        let midDay = DayUse(
            start: todayStart,
            isToday: true,
            kind: .startsMidDay(firstReading: firstReading, since: DayAmount(percent: 12, unplaced: 3, doubtful: 4))
        )
        let noReadings = DayUse(start: tuesdayStart, isToday: false, kind: .noReadings)
        let off = DayUse(start: tuesdayStart, isToday: false, kind: .off)

        let window = try makeWindow(days: [usedPlain])

        XCTAssertEqual(
            DailyUsagePresentation.cellText(usedPlain, window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: 22% of the week used"
        )
        XCTAssertEqual(
            DailyUsagePresentation.cellText(usedDoubt, window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: 22% of the week used · 5% of it rose back after a drop that the app did not count as a reset, so it may not be new use"
        )
        XCTAssertEqual(
            DailyUsagePresentation.cellText(usedUnplaced, window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: 22% of the week used · the reading rose 8% across a gap from an earlier day, not counted"
        )
        XCTAssertEqual(
            DailyUsagePresentation.cellText(usedBoth, window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: 22% of the week used · 5% of it rose back after a drop that the app did not count as a reset, so it may not be new use · the reading rose 8% across a gap from an earlier day, not counted"
        )
        XCTAssertEqual(
            DailyUsagePresentation.cellText(midDay, window: window, providerName: "Claude", calendar: cal),
            "Today so far · All models: readings start at \(shortStart) · 12% of the week used since then · 4% of it rose back after a drop that the app did not count as a reset, so it may not be new use · the reading rose 3% across a gap from an earlier day, not counted"
        )
        XCTAssertEqual(
            DailyUsagePresentation.cellText(noReadings, window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: no readings"
        )
        XCTAssertEqual(
            DailyUsagePresentation.cellText(off, window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · Claude was off all day"
        )

        // The readout's own figures, not only the helper's: a fraction rounds, a day over 100 keeps its number, and an
        // unplaced rise under 1 point still says it happened (Codex CC-1, 13 Nov).
        func used(_ amount: DayAmount) -> DayUse { DayUse(start: tuesdayStart, isToday: false, kind: .used(amount)) }
        XCTAssertEqual(
            DailyUsagePresentation.cellText(used(DayAmount(percent: 31.6)), window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: 32% of the week used"
        )
        XCTAssertEqual(
            DailyUsagePresentation.cellText(used(DayAmount(percent: 104)), window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: 104% of the week used"
        )
        XCTAssertEqual(
            DailyUsagePresentation.cellText(used(DayAmount(percent: 0, unplaced: 0.3)), window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: 0% of the week used · the reading rose under 1% across a gap from an earlier day, not counted"
        )

        // The plan's remaining cases: a used day today, and a first-reading day in the past, plain and with doubt.
        let usedToday = DayUse(start: todayStart, isToday: true, kind: .used(DayAmount(percent: 13)))
        XCTAssertEqual(
            DailyUsagePresentation.cellText(usedToday, window: window, providerName: "Claude", calendar: cal),
            "Today so far · All models: 13% of the week used"
        )
        let noon = day(2026, 10, 20, hour: 12)
        let noonText = CoordinatorStatusItem.shortTime(noon, in: cal.timeZone)
        let pastStart = DayUse(start: tuesdayStart, isToday: false, kind: .startsMidDay(firstReading: noon, since: DayAmount(percent: 3)))
        XCTAssertEqual(
            DailyUsagePresentation.cellText(pastStart, window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: readings start at \(noonText) · 3% of the week used since then"
        )
        let pastStartDoubt = DayUse(
            start: tuesdayStart,
            isToday: false,
            kind: .startsMidDay(firstReading: noon, since: DayAmount(percent: 1.5, doubtful: 1.5))
        )
        XCTAssertEqual(
            DailyUsagePresentation.cellText(pastStartDoubt, window: window, providerName: "Claude", calendar: cal),
            "Tue 20 Oct · All models: readings start at \(noonText) · 2% of the week used since then · 2% of it rose back after a drop that the app did not count as a reset, so it may not be new use"
        )
    }

    func testEmptyText() {
        XCTAssertEqual(
            DailyUsagePresentation.emptyText(providerName: "Claude"),
            "Claude has no weekly allowance readings in the last 30 days."
        )
    }

    func testWeekdaySymbolsFollowsFirstWeekday() {
        let symbols = cal.veryShortWeekdaySymbols
        XCTAssertEqual(
            DailyUsagePresentation.weekdaySymbols(calendar: cal),
            Array(symbols.dropFirst(1) + symbols.prefix(1))
        )

        var sundayFirst = cal
        sundayFirst.firstWeekday = 1
        XCTAssertEqual(
            DailyUsagePresentation.weekdaySymbols(calendar: sundayFirst),
            sundayFirst.veryShortWeekdaySymbols
        )

        // The plan's literal columns, so the expectation is not computed the way production computes it.
        XCTAssertEqual(DailyUsagePresentation.weekdaySymbols(calendar: cal).joined(separator: " "), "M T W T F S S")
        XCTAssertEqual(DailyUsagePresentation.weekdaySymbols(calendar: sundayFirst).joined(separator: " "), "S M T W T F S")
    }

    func testWeeksPaddingAndRows() {
        XCTAssertEqual(DailyUsagePresentation.weeks([], calendar: cal), [])

        // 2026-10-21 is Wednesday -> 2 leading nils (Mon, Tue) with firstWeekday = 2.
        let wednesday = DayUse(start: day(2026, 10, 21), isToday: true, kind: .noReadings)
        let singleRow = DailyUsagePresentation.weeks([wednesday], calendar: cal)
        XCTAssertEqual(singleRow.count, 1)
        XCTAssertEqual(singleRow[0], [nil, nil, wednesday, nil, nil, nil, nil])

        // 30 contiguous days starting 2026-10-01 (Thursday -> 3 leading nils for Mon/Tue/Wed).
        let start = day(2026, 10, 1)
        let thirtyDays: [DayUse] = (0..<30).map { offset in
            let d = cal.date(byAdding: .day, value: offset, to: start)!
            return DayUse(start: d, isToday: offset == 29, kind: .used(DayAmount(percent: Double(offset))))
        }
        let rows = DailyUsagePresentation.weeks(thirtyDays, calendar: cal)
        XCTAssertEqual(rows.count, 5)
        XCTAssertTrue(rows.allSatisfy { $0.count == 7 })
        XCTAssertEqual(rows[0].prefix(3).compactMap { $0 }.count, 0)
        XCTAssertEqual(rows.flatMap { $0 }.compactMap { $0 }, thirtyDays)
        // 3 leading nils + 30 days = 33 -> 2 trailing nils in row 4.
        XCTAssertEqual(rows[4].suffix(2).compactMap { $0 }.count, 0)
    }

    func testLegendCaptionAndIdleReadout() {
        XCTAssertEqual(
            DailyUsagePresentation.legend,
            [
                DaysLegendEntry(sample: .level(0), text: "0%"),
                DaysLegendEntry(sample: .level(1), text: "Under 7%"),
                DaysLegendEntry(sample: .level(2), text: "7–14%"),
                DaysLegendEntry(sample: .level(3), text: "14–29%"),
                DaysLegendEntry(sample: .level(4), text: "29% or more"),
                DaysLegendEntry(sample: .notAFullDay, text: "Not a full day of readings"),
                DaysLegendEntry(sample: .off, text: "Off")
            ]
        )
        XCTAssertEqual(
            DailyUsagePresentation.caption,
            "Share of each weekly allowance used each local day, from the rises the app read. An even day is 14%: a week's allowance spread over 7 days."
        )
        XCTAssertEqual(
            DailyUsagePresentation.idleReadout,
            "Hover over a day to see how much of the week it used."
        )
    }
}
