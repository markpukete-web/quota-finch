import Darwin
import Foundation
import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class TokensPresentationTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Australia/Brisbane")!
        return calendar
    }()

    private func day(_ iso: String, isToday: Bool = false, _ counts: TokenCounts) -> TokenDay {
        let formatter = ISO8601DateFormatter()
        return TokenDay(start: calendar.startOfDay(for: formatter.date(from: iso)!), isToday: isToday, counts: counts)
    }

    func testCompactNumbersAtEachBoundary() {
        let cases: [(Int, String)] = [
            (0, "0"), (999, "999"), (1_000, "1K"), (1_234, "1.23K"), (1_200, "1.2K"), (412_000, "412K"),
            (999_499, "999K"), (999_500, "1M"), (1_234_567, "1.23M"), (12_700_000, "12.7M"), (870_000_000, "870M"),
            (999_500_000, "1B"), (1_550_000_000, "1.55B"), (7_740_000_000, "7.74B"), (1_550_000_000_000, "1,550B"),
        ]
        for (value, text) in cases {
            XCTAssertEqual(TokensPresentation.compact(value), text, "\(value)")
        }
    }

    func testLevelAtEachBoundary() {
        let cases: [(Int, Int)] = [
            (0, 0), (1, 1), (29_999_999, 1), (30_000_000, 2), (99_999_999, 2), (100_000_000, 3), (299_999_999, 3),
            (300_000_000, 4),
        ]
        for (total, level) in cases {
            XCTAssertEqual(TokensPresentation.level(total: total), level, "\(total)")
        }
        XCTAssertEqual(TokensPresentation.legend, ["None", "Under 30M", "30M–100M", "100M–300M", "300M or more"])
    }

    func testNamesAndHelpTexts() {
        XCTAssertEqual(TokensPresentation.logName(.claude), "Claude Code")
        XCTAssertEqual(TokensPresentation.logName(.codex), "Codex")
        XCTAssertEqual(TokensPresentation.logName(.antigravity), "Antigravity")
        XCTAssertEqual(TokensPresentation.help(.claude),
                       "Each reply's usage, advisor calls included. A reply copied into another session counts once.")
        XCTAssertEqual(TokensPresentation.help(.codex),
                       "Per-call records, and running totals in sessions before those records start. Running-total changes after records start are left out.")
        XCTAssertEqual(TokensPresentation.help(.antigravity),
                       "Each reply's own usage. Retried attempts listed beside a reply are left out.")
    }

    func testFixedCopy() {
        XCTAssertEqual(TokensPresentation.caption,
                       "Tokens each local day, as the coding tools on this Mac logged them. Cache reads included. Not claude.ai, the Claude app or other Macs.")
        XCTAssertEqual(TokensPresentation.idleReadout, "Hover over a day to see its tokens by kind.")
        XCTAssertEqual(TokensPresentation.loadingText, "Reading the tools' logs…")
        XCTAssertEqual(TokensPresentation.unwiredText, "Tokens are not available in this build.")
    }

    func testDayReadout() {
        let counts = TokenCounts(input: 412_000, cacheWrite: 0, cacheRead: 11_800_000, output: 527_000)
        XCTAssertEqual(TokensPresentation.dayReadout(day("2026-11-12T02:00:00Z", counts), logName: "Codex", calendar: calendar),
                       "Thu 12 Nov · Codex: 12.7M tokens · 412K new input, 0 cache write, 11.8M cache read, 527K output")

        var unsplit = counts
        unsplit.unsplit = 100
        XCTAssertEqual(TokensPresentation.dayReadout(day("2026-11-12T02:00:00Z", unsplit), logName: "Codex", calendar: calendar),
                       "Thu 12 Nov · Codex: 12.7M tokens · 412K new input, 0 cache write, 11.8M cache read, 527K output, 100 of no stated kind")

        XCTAssertEqual(TokensPresentation.dayReadout(day("2026-11-13T02:00:00Z", isToday: true, counts), logName: "Codex", calendar: calendar),
                       "Today so far · Codex: 12.7M tokens · 412K new input, 0 cache write, 11.8M cache read, 527K output")

        XCTAssertEqual(TokensPresentation.dayReadout(day("2026-11-12T02:00:00Z", .zero), logName: "Antigravity", calendar: calendar),
                       "Thu 12 Nov · Antigravity: 0 tokens")
    }

    func testSums() {
        let days = (0..<30).map { i in
            TokenDay(start: Date(timeIntervalSince1970: Double(i) * 86_400), isToday: i == 29,
                     counts: TokenCounts(cacheRead: i < 23 ? 100_000_000 : 221_428_571))
        }
        // 7 days 1,549,999,997; 30 days 2,300,000,000 + 1,549,999,997.
        XCTAssertEqual(TokensPresentation.sums(days), "7 days 1.55B · 30 days 3.85B")
    }

    func testFailureNotes() {
        func failures(_ kinds: [TokenFailureKind]) -> TokenLog {
            TokenLog(days: [:], failures: kinds.map { TokenFileFailure(file: "f", kind: $0, reason: "r") }, undatedTokens: 0)
        }
        XCTAssertEqual(TokensPresentation.notes(failures([.changedWhileReading, .unexpectedFormat, .unexpectedFormat])),
                       ["3 files could not be read: 2 in an unexpected format, 1 changed while being read. Their tokens are not counted."])
        XCTAssertEqual(TokensPresentation.notes(failures([.unexpectedFormat])),
                       ["1 file could not be read: 1 in an unexpected format. Its tokens are not counted."])
        XCTAssertEqual(TokensPresentation.notes(failures([])), [])

        let phrases: [(TokenFailureKind, String, String)] = [
            (.unreadable, "1 could not be opened", "2 could not be opened"),
            (.unsafe, "1 a link or another user's file", "2 links or other users' files"),
            (.unexpectedFormat, "1 in an unexpected format", "2 in an unexpected format"),
            (.tooLarge, "1 too large to decode", "2 too large to decode"),
            (.changedWhileReading, "1 changed while being read", "2 changed while being read"),
            (.database, "1 with a database error", "2 with database errors"),
        ]
        XCTAssertEqual(phrases.map(\.0), TokenFailureKind.allCases, "one row per kind, in the kind's order")
        for (kind, one, two) in phrases {
            XCTAssertEqual(TokensPresentation.notes(failures([kind])), ["1 file could not be read: \(one). Its tokens are not counted."])
            XCTAssertEqual(TokensPresentation.notes(failures([kind, kind])), ["2 files could not be read: \(two). Their tokens are not counted."])
        }
    }

    func testUndatedNote() {
        let log = TokenLog(days: [:], failures: [TokenFileFailure(file: "f", kind: .database, reason: "r")], undatedTokens: 1_200_000)
        XCTAssertEqual(TokensPresentation.notes(log), [
            "1 file could not be read: 1 with a database error. Its tokens are not counted.",
            "1.2M tokens have no date and are not shown.",
        ])
        XCTAssertEqual(TokensPresentation.notes(TokenLog(days: [:], failures: [], undatedTokens: 1)),
                       ["1 token has no date and is not shown."])
    }

    func testReadTexts() {
        XCTAssertNil(TokensPresentation.readText(.read(TokenLog(days: [:], failures: [], undatedTokens: 0)), logName: "Codex"))
        XCTAssertEqual(TokensPresentation.readText(.noLogs, logName: "Codex"), "No Codex logs on this Mac.")
        XCTAssertEqual(TokensPresentation.readText(.unreadable(errno: EACCES), logName: "Codex"),
                       "Could not read the Codex log folder: Permission denied.")
        XCTAssertEqual(TokensPresentation.readText(.tooManyCalls(count: 123_000_000), logName: "Codex"),
                       "The Codex logs hold more calls than the app can add up safely (123M). Their tokens are not counted.")
        XCTAssertEqual(TokensPresentation.readText(.changedWhileReading, logName: "Codex"),
                       "The Codex logs changed during each of 3 reads. Their tokens are not counted. Refresh to try again.")
    }
}
