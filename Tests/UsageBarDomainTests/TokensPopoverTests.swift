import Darwin
import Foundation
import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

@MainActor
final class TokensPopoverTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Australia/Brisbane")!
        return calendar
    }()
    private let now = ISO8601DateFormatter().date(from: "2026-11-13T02:00:00Z")!   // 12:00 in Brisbane

    private func log(_ days: [Date: TokenCounts], failures: [TokenFailureKind] = [], undated: Int = 0) -> TokenLogRead {
        .read(TokenLog(days: days, failures: failures.map { TokenFileFailure(file: "f", kind: $0, reason: "r") },
                       undatedTokens: undated))
    }

    func testSelectorOffersQuotaTokensHistoryInOrder() {
        XCTAssertEqual(CoordinatorStatusItem.PopoverView.allCases.map(\.title), ["Quota", "Tokens", "History"])
    }

    func testBlocksFollowTheUsersOrderAndLeaveOutSwitchedOffProviders() {
        let (_, model) = RenderProbe.makeThreeProvidersManyPoolsPopover(now: now)
        let reads: [ProviderID: TokenLogRead] = [.claude: log([:]), .codex: .noLogs, .antigravity: log([:])]
        XCTAssertEqual(TokensBlock.blocks(reads, active: model.activeProviderIDs(), now: now, calendar: calendar).map(\.provider),
                       [.claude, .codex, .antigravity])

        // Antigravity to the top, then Claude off.
        let order = model.orderedProviderIDs()
        model.moveProviders(fromOffsets: IndexSet(integer: order.firstIndex(of: .antigravity)!), toOffset: 0)
        model.setProvider(.claude, on: false)

        let blocks = TokensBlock.blocks(reads, active: model.activeProviderIDs(), now: now, calendar: calendar)
        XCTAssertEqual(blocks.map(\.provider), [.antigravity, .codex])
        XCTAssertEqual(blocks.map(\.name), ["Antigravity", "Codex"])
    }

    func testOnlyAReadLogHasDays() {
        let today = calendar.startOfDay(for: now)
        let reads: [ProviderID: TokenLogRead] = [
            .claude: log([today: TokenCounts(output: 5)]), .codex: .noLogs, .antigravity: .unreadable(errno: EACCES),
        ]
        let blocks = TokensBlock.blocks(reads, active: [.claude, .codex, .antigravity], now: now, calendar: calendar)
        let days = blocks[0].days
        XCTAssertEqual(days?.count, 30)
        XCTAssertEqual(days?.last, TokenDay(start: today, isToday: true, counts: TokenCounts(output: 5)))
        XCTAssertNil(blocks[1].days)
        XCTAssertNil(blocks[2].days)
    }

    /// The gate compares this text with `reference-days.py`'s by `diff`, so its format is pinned line by line.
    func testReferenceTextMatchesTheOracleFormat() {
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        let reads: [ProviderID: TokenLogRead] = [
            .claude: log([today: TokenCounts(input: 412_000, cacheRead: 11_761_000, output: 527_000),
                          yesterday: TokenCounts(input: 1, cacheWrite: 2, cacheRead: 3, output: 4, unsplit: 5)],
                         failures: [.database, .unexpectedFormat, .unexpectedFormat], undated: 1_234_567),
            .codex: .tooManyCalls(count: 123_456_789),
            .antigravity: .unreadable(errno: EACCES),
        ]
        let lines = RenderProbe.tokensReferenceText(reads, now: now, calendar: calendar).components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "Local days 2026-10-15 to 2026-11-13. Columns: total, then input, cacheWrite, cacheRead, output, unsplit.")
        XCTAssertEqual(lines[1], "Claude Code")
        XCTAssertEqual(lines[2], "  2026-10-15               0  0  0  0  0  0")
        XCTAssertEqual(lines[30], "  2026-11-12              15  1  2  3  4  5")
        XCTAssertEqual(lines[31], "  2026-11-13      12,700,000  412,000  0  11,761,000  527,000  0")
        XCTAssertEqual(lines[32], "  7 days 12,700,015; 30 days 12,700,015")
        XCTAssertEqual(lines[33], "  failed files: unexpectedFormat 2, database 1")
        XCTAssertEqual(lines[34], "  undated tokens (all time): 1,234,567")
        XCTAssertEqual(Array(lines[35...]), ["Codex", "  too many calls 123,456,789", "Antigravity", "  unreadable errno 13", ""])

        let quiet = RenderProbe.tokensReferenceText([.claude: log([:]), .codex: .noLogs, .antigravity: .changedWhileReading],
                                                    now: now, calendar: calendar).components(separatedBy: "\n")
        XCTAssertEqual(Array(quiet[32...]), ["  7 days 0; 30 days 0", "  failed files: none", "  undated tokens (all time): 0",
                                             "Codex", "  no logs", "Antigravity", "  changed while reading", ""])
    }
}
