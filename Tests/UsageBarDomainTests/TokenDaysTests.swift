import Foundation
import XCTest
@testable import UsageBarDomain

final class TokenDaysTests: XCTestCase {
    private func calendar(identifier: String) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: identifier)!
        return cal
    }

    private func date(
        _ year: Int, _ month: Int, _ day: Int,
        hour: Int = 0, minute: Int = 0, second: Int = 0,
        calendar: Calendar
    ) -> Date {
        let components = DateComponents(
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        return calendar.date(from: components)!
    }

    func testTotalAddsAllFiveKinds() {
        let counts = TokenCounts(input: 1, cacheWrite: 2, cacheRead: 4, output: 8, unsplit: 16)
        XCTAssertEqual(counts.total, 31)
    }

    func testThirtyDaysEndToday() {
        let cal = calendar(identifier: "Australia/Brisbane")
        let now = date(2026, 11, 13, hour: 10, calendar: cal)
        let days = TokenDays.days([:], now: now, calendar: cal, count: 30)

        XCTAssertEqual(days.count, 30)
        XCTAssertEqual(days.first?.start, date(2026, 10, 15, calendar: cal))
        XCTAssertEqual(days.last?.start, date(2026, 11, 13, calendar: cal))
        XCTAssertEqual(days.last?.isToday, true)
        XCTAssertTrue(days.dropLast().allSatisfy { !$0.isToday })
    }

    func testMissingDayIsZero() {
        let cal = calendar(identifier: "Australia/Brisbane")
        let now = date(2026, 11, 13, hour: 10, calendar: cal)
        let presentDay = date(2026, 11, 13, calendar: cal)
        let missingDay = date(2026, 11, 12, calendar: cal)
        let days = TokenDays.days(
            [presentDay: TokenCounts(input: 9)],
            now: now,
            calendar: cal,
            count: 30
        )

        XCTAssertEqual(days.first(where: { $0.start == missingDay })?.counts, .zero)
        XCTAssertEqual(days.last?.counts.total, 9)
    }

    func testSevenAndThirtyDayTotals() {
        let cal = calendar(identifier: "Australia/Brisbane")
        let now = date(2026, 11, 13, hour: 10, calendar: cal)
        let today = cal.startOfDay(for: now)

        var log: [Date: TokenCounts] = [:]
        for offset in 0..<30 {
            let start = cal.date(byAdding: .day, value: -(29 - offset), to: today)!
            log[start] = TokenCounts(input: offset + 1)
        }

        let days = TokenDays.days(log, now: now, calendar: cal, count: 30)
        XCTAssertEqual(TokenDays.total(days, last: 7), 189)
        XCTAssertEqual(TokenDays.total(days, last: 30), 465)
    }

    func testDaysAcrossClockChangeEachOnce() {
        let cal = calendar(identifier: "Europe/London")
        let now = date(2026, 11, 13, hour: 10, calendar: cal)
        let days = TokenDays.days([:], now: now, calendar: cal, count: 30)

        let starts = days.map(\.start)
        XCTAssertEqual(starts.count, 30)
        XCTAssertEqual(Set(starts).count, 30)

        let oct25 = date(2026, 10, 25, calendar: cal)
        XCTAssertEqual(starts.filter { $0 == oct25 }.count, 1)
    }

    func testBucketByLocalDay() {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let timestamp = iso.date(from: "2026-11-12T15:30:00Z")!
        let entries = [DatedCounts(at: timestamp, counts: TokenCounts(output: 42))]

        let brisbane = calendar(identifier: "Australia/Brisbane")
        let brisbaneBuckets = TokenDays.bucket(entries, calendar: brisbane)
        XCTAssertEqual(
            brisbaneBuckets,
            [date(2026, 11, 13, calendar: brisbane): TokenCounts(output: 42)]
        )

        let london = calendar(identifier: "Europe/London")
        let londonBuckets = TokenDays.bucket(entries, calendar: london)
        XCTAssertEqual(
            londonBuckets,
            [date(2026, 11, 12, calendar: london): TokenCounts(output: 42)]
        )
    }
}
