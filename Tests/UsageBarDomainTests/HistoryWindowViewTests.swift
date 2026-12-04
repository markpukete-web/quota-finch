import XCTest
import SwiftUI
import AppKit
@testable import UsageBarDomain
@testable import UsageBarRuntime

@MainActor
final class HistoryWindowViewTests: XCTestCase {

    // 1. testPopoverChartIsUnchangedByTheExtraction (measured at 8ac4a3b on 2 October 2026: width 123.0 pt, height 162.0 pt)
    func testPopoverChartIsUnchangedByTheExtraction() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (_, statusItem) = RenderProbe.makeThreeProvidersManyPoolsPopover(now: now)
        let pool = try QuotaPool(validating: "primary")
        let window = UsageWindow(
            id: try WindowID(validating: "claude.five-hour"),
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 40),
            resetsAt: now.addingTimeInterval(3_600)
        )
        let readAt = now.addingTimeInterval(-600)
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [window], pools: []),
            source: try SourceID(validating: "claude.test"),
            sourceDisplayName: "Test",
            readAt: readAt
        )
        let sample = UsageSample(v: 1, t: readAt, provider: .claude, outcome: UsageSample.liveOutcome, snapshot: snapshot)
        let input = HistoryProviderInput(provider: .claude, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [sample],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        statusItem.setHistoryStateForProbe(.loaded(history), span: .day)

        let view = HistoryView(model: statusItem, history: statusItem.popoverHistory)
        let hostingView = NSHostingView(rootView: view)
        let size = hostingView.fittingSize

        // Baseline measured at 8ac4a3b on 2 October 2026: fitting size was 123.0 × 162.0 pt with 110 pt chart.
        // With the new expand button added to the header row beside the picker, the new fitting width is 148.0 pt.
        XCTAssertEqual(size.width, 148.0, accuracy: 0.5)
        XCTAssertEqual(size.height, 162.0, accuracy: 0.5)
    }

    // 2. testShowHistoryWindowFromARowOpensThatProvider
    func testShowHistoryWindowFromARowOpensThatProvider() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let (_, statusItem) = RenderProbe.makeThreeProvidersManyPoolsPopover(now: now)
        statusItem.presentWindow = presentInvisibly
        defer {
            statusItem.historyWindowController?.close()
        }

        let view = HistoryView(model: statusItem, history: statusItem.popoverHistory)
        view.rowAction(provider: ProviderID.codex, span: HistorySpan.week)

        XCTAssertEqual(statusItem.historyWindowProvider, ProviderID.codex)
        XCTAssertEqual(statusItem.windowHistory.span, HistorySpan.week)
        XCTAssertTrue(statusItem.windowHistory.isActive)
    }
}
