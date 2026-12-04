import XCTest
import SwiftUI
import AppKit
@testable import UsageBarDomain
@testable import UsageBarRuntime

@MainActor
final class HistoryViewTests: XCTestCase {

    // 1. testRunsCarryRemainingNotUsed
    func testRunsCarryRemainingNotUsed() throws {
        let t0 = Date(timeIntervalSince1970: 1000)
        let t1 = Date(timeIntervalSince1970: 1300)
        let p0 = HistoryPoint(t: t0, used: try Percentage(used: 10), resetsAt: t0.addingTimeInterval(86_400))
        let p1 = HistoryPoint(t: t1, used: try Percentage(used: 73), resetsAt: t1.addingTimeInterval(86_400))
        let line = HistoryLine(
            window: try WindowID(validating: "claude.five-hour"),
            period: .session,
            displayLabel: "5h",
            segments: [[p0, p1]]
        )
        let runs = HistoryPresentation.runs(for: line)
        XCTAssertEqual(runs.count, 1)
        guard let firstRun = runs.first else { return }
        let pts = firstRun.points
        XCTAssertEqual(pts.count, 2)
        guard pts.count >= 2 else { return }
        XCTAssertEqual(pts[0].remaining, 90.0, accuracy: 0.001)
        XCTAssertEqual(pts[1].remaining, 27.0, accuracy: 0.001)
    }

    // 2. testRunsSplitAtSegmentsWithStableIDs
    func testRunsSplitAtSegmentsWithStableIDs() throws {
        let t0 = Date(timeIntervalSince1970: 1000)
        let t1 = Date(timeIntervalSince1970: 2000)
        let p0 = HistoryPoint(t: t0, used: try Percentage(used: 10), resetsAt: t0.addingTimeInterval(86_400))
        let p1 = HistoryPoint(t: t1, used: try Percentage(used: 20), resetsAt: t1.addingTimeInterval(86_400))
        let line = HistoryLine(
            window: try WindowID(validating: "claude.five-hour"),
            period: .session,
            displayLabel: "5h",
            segments: [[p0], [p1]]
        )
        let runs = HistoryPresentation.runs(for: line)
        XCTAssertEqual(runs.count, 2)
        guard runs.count >= 2 else { return }
        XCTAssertEqual(runs[0].id, "claude.five-hour#0")
        XCTAssertEqual(runs[1].id, "claude.five-hour#1")
    }

    // 3. testEqualTimePointsKeepDistinctIDs
    func testEqualTimePointsKeepDistinctIDs() throws {
        let t0 = Date(timeIntervalSince1970: 1000)
        let p0 = HistoryPoint(t: t0, used: try Percentage(used: 10), resetsAt: t0.addingTimeInterval(86_400))
        let p1 = HistoryPoint(t: t0, used: try Percentage(used: 20), resetsAt: t0.addingTimeInterval(86_400))
        let line = HistoryLine(
            window: try WindowID(validating: "claude.five-hour"),
            period: .session,
            displayLabel: "5h",
            segments: [[p0, p1]]
        )
        let runs = HistoryPresentation.runs(for: line)
        XCTAssertEqual(runs.count, 1)
        guard let firstRun = runs.first else { return }
        let pts = firstRun.points
        XCTAssertEqual(pts.count, 2)
        guard pts.count >= 2 else { return }
        XCTAssertEqual(pts[0].id, 0)
        XCTAssertEqual(pts[1].id, 1)
        XCTAssertNotEqual(pts[0].id, pts[1].id)
    }

    // 4. testYAxisLabelsComeFromTheQuotaFormatter
    func testYAxisLabelsComeFromTheQuotaFormatter() throws {
        XCTAssertEqual(HistoryPresentation.yAxisLabel(remaining: 0), "0% left")
        XCTAssertEqual(HistoryPresentation.yAxisLabel(remaining: 50), "50% left")
        XCTAssertEqual(HistoryPresentation.yAxisLabel(remaining: 100), "100% left")

        XCTAssertEqual(
            HistoryPresentation.yAxisLabel(remaining: 0),
            CoordinatorStatusItem.formatRemainingPercentage(try Percentage(used: 100))
        )
        XCTAssertEqual(
            HistoryPresentation.yAxisLabel(remaining: 50),
            CoordinatorStatusItem.formatRemainingPercentage(try Percentage(used: 50))
        )
        XCTAssertEqual(
            HistoryPresentation.yAxisLabel(remaining: 100),
            CoordinatorStatusItem.formatRemainingPercentage(try Percentage(used: 0))
        )
    }

    // 5. testAccessibilityLabelWithDataAndFailures
    func testAccessibilityLabelWithDataAndFailures() throws {
        let t0 = Date(timeIntervalSince1970: 1000)
        let t1 = Date(timeIntervalSince1970: 1300)
        let t2 = Date(timeIntervalSince1970: 1600)
        let line5h = HistoryLine(
            window: try WindowID(validating: "claude.five-hour"),
            period: .session,
            displayLabel: "5h",
            segments: [[
                HistoryPoint(t: t0, used: try Percentage(used: 10), resetsAt: t0.addingTimeInterval(86_400)),
                HistoryPoint(t: t1, used: try Percentage(used: 60), resetsAt: t1.addingTimeInterval(86_400)),
                HistoryPoint(t: t2, used: try Percentage(used: 30), resetsAt: t2.addingTimeInterval(86_400))
            ]]
        )
        let line7d = HistoryLine(
            window: try WindowID(validating: "claude.seven-day"),
            period: .weekly,
            displayLabel: "7d",
            segments: [[
                HistoryPoint(t: t0, used: try Percentage(used: 70), resetsAt: t0.addingTimeInterval(86_400)),
                HistoryPoint(t: t1, used: try Percentage(used: 73), resetsAt: t1.addingTimeInterval(86_400))
            ]]
        )
        let failures = [
            HistoryFailure(t: t1, outcome: "transport"),
            HistoryFailure(t: t2, outcome: "transport")
        ]
        let history = ProviderHistory(
            provider: .claude,
            isRegistered: true,
            canChart: true,
            lines: [line5h, line7d],
            failures: failures
        )
        let label = HistoryPresentation.accessibilityLabel(name: "Claude", history: history, span: .day)
        XCTAssertEqual(
            label,
            "Claude, the last 24 hours. 5h: latest 70% left, lowest 40% left. 7d: latest 27% left, lowest 27% left. 2 failed reads."
        )
    }

    // 6. testAccessibilityLabelUsesTheFormattersBoundaries
    func testAccessibilityLabelUsesTheFormattersBoundaries() throws {
        let t0 = Date(timeIntervalSince1970: 1000)
        let line = HistoryLine(
            window: try WindowID(validating: "claude.five-hour"),
            period: .session,
            displayLabel: "5h",
            segments: [[
                HistoryPoint(t: t0, used: try Percentage(used: 59.99), resetsAt: t0.addingTimeInterval(86_400))
            ]]
        )
        let history = ProviderHistory(
            provider: .claude,
            isRegistered: true,
            canChart: true,
            lines: [line],
            failures: []
        )
        let label = HistoryPresentation.accessibilityLabel(name: "Claude", history: history, span: .day)
        // Spoken words, not the screen's ">" (Fable P3-3, 10 Oct 2026). Before 12 Nov this asserted the symbol.
        XCTAssertTrue(label.contains("latest more than 40% left"), label)
        XCTAssertTrue(label.contains("lowest more than 40% left"), label)
    }

    // 7. testAccessibilityLabelSingularFailureAndNoData
    func testAccessibilityLabelSingularFailureAndNoData() throws {
        // No data, no failure
        let emptyHistory = ProviderHistory(
            provider: .claude,
            isRegistered: true,
            canChart: true,
            lines: [],
            failures: []
        )
        let emptyLabel = HistoryPresentation.accessibilityLabel(name: "Claude", history: emptyHistory, span: .day)
        XCTAssertEqual(emptyLabel, "Claude, no readings in the last 24 hours.")

        // With singular failure
        let t0 = Date(timeIntervalSince1970: 1000)
        let line = HistoryLine(
            window: try WindowID(validating: "claude.five-hour"),
            period: .session,
            displayLabel: "5h",
            segments: [[
                HistoryPoint(t: t0, used: try Percentage(used: 10), resetsAt: t0.addingTimeInterval(86_400))
            ]]
        )
        let singleFailHistory = ProviderHistory(
            provider: .claude,
            isRegistered: true,
            canChart: true,
            lines: [line],
            failures: [HistoryFailure(t: t0, outcome: "transport")]
        )
        let failLabel = HistoryPresentation.accessibilityLabel(name: "Claude", history: singleFailHistory, span: .day)
        XCTAssertTrue(failLabel.hasSuffix("1 failed read."))
    }

    // 7b. testAccessibilityLabelForAProviderThatCannotBeCharted
    func testAccessibilityLabelForAProviderThatCannotBeCharted() throws {
        let t0 = Date(timeIntervalSince1970: 1000)
        let zeta = try ProviderID(validating: "zeta")
        let history = ProviderHistory(
            provider: zeta,
            isRegistered: false,
            canChart: false,
            lines: [],
            failures: [HistoryFailure(t: t0, outcome: "transport")]
        )
        let label = HistoryPresentation.accessibilityLabel(name: "Zeta", history: history, span: .day)
        XCTAssertEqual(
            label,
            "Zeta, the last 24 hours. This version of Quota Finch cannot chart this provider. 1 failed read."
        )
    }

    // 8. testNotesRecordingSinceOnlyWhenRecordingStartedInsideSpan
    func testNotesRecordingSinceOnlyWhenRecordingStartedInsideSpan() throws {
        let locale = Locale(identifier: "en_AU")
        let timeZone = TimeZone(identifier: "Australia/Brisbane")!
        // Fixed date: 23 Sep 2026
        let df = ISO8601DateFormatter()
        let start = df.date(from: "2026-09-20T00:00:00Z")!
        let recordedInside = df.date(from: "2026-09-23T12:00:00Z")!
        let recordedOutside = df.date(from: "2026-09-19T12:00:00Z")!

        // Inside span: shows "Recording since 23 Sep" (or localized format in Australia/Brisbane)
        let h1 = UsageHistory(
            span: .month,
            start: start,
            end: start.addingTimeInterval(86400 * 30),
            providers: [],
            recordingStartedAt: recordedInside,
            someHistoryUnreadable: false
        )
        let notes1 = HistoryPresentation.notes(for: h1, locale: locale, timeZone: timeZone)
        XCTAssertEqual(notes1.count, 1)
        guard !notes1.isEmpty else { return }
        XCTAssertEqual(notes1[0], "Recording since 23 Sep")

        // Outside span (recordingStartedAt <= start): note does not appear
        let h2 = UsageHistory(
            span: .month,
            start: start,
            end: start.addingTimeInterval(86400 * 30),
            providers: [],
            recordingStartedAt: recordedOutside,
            someHistoryUnreadable: false
        )
        let notes2 = HistoryPresentation.notes(for: h2, locale: locale, timeZone: timeZone)
        XCTAssertTrue(notes2.isEmpty)
    }

    // 9. testNotesPartialUnreadable
    func testNotesPartialUnreadable() {
        let start = Date(timeIntervalSince1970: 1000)
        let h = UsageHistory(
            span: .day,
            start: start,
            end: start.addingTimeInterval(86400),
            providers: [],
            recordingStartedAt: nil,
            someHistoryUnreadable: true
        )
        let notes = HistoryPresentation.notes(for: h)
        XCTAssertEqual(notes, ["Some history could not be read"])
    }

    // 10. testPinnedChromeMeasurement
    func testPinnedChromeMeasurement() {
        XCTAssertEqual(SingleProviderPopoverView.internalChromeHeight, 96)
    }

    // 11. testAxisLabelsUse24HourAppStyle
    func testAxisLabelsUse24HourAppStyle() throws {
        let formatter = ISO8601DateFormatter()
        let date = try XCTUnwrap(formatter.date(from: "2023-09-03T19:00:00Z"))
        let timeZone = try XCTUnwrap(TimeZone(identifier: "Australia/Brisbane"))

        XCTAssertEqual(HistoryPresentation.axisLabel(for: date, span: .day, timeZone: timeZone), "05:00")
        XCTAssertEqual(HistoryPresentation.axisLabel(for: date, span: .week, timeZone: timeZone), "Mon")
        XCTAssertEqual(HistoryPresentation.axisLabel(for: date, span: .month, timeZone: timeZone), "4 Sep")
    }

    // 12. testSevenAndThirtyDaysHideSessionLinesAndSayWhere (decisions 11 and 12)
    func testSevenAndThirtyDaysHideSessionLinesAndSayWhere() throws {
        let session = try historyLine(id: "claude.5h", period: .session, label: "5h")
        let weekly = try historyLine(id: "claude.7d", period: .weekly, label: "7d")
        let provider = ProviderHistory(provider: .claude, isRegistered: true, canChart: true, lines: [session, weekly], failures: [])

        for span in [HistorySpan.week, .month] {
            let chart = HistoryPresentation.chartLines(for: provider, span: span)
            XCTAssertTrue(chart.sessionHidden, "\(span)")
            XCTAssertEqual(chart.lines, [weekly], "\(span)")
        }
        XCTAssertEqual(HistoryPresentation.hiddenSessionLegendNote, "5h in 24h")
    }

    // 13. testTwentyFourHoursKeepsSessionLines
    func testTwentyFourHoursKeepsSessionLines() throws {
        let session = try historyLine(id: "claude.5h", period: .session, label: "5h")
        let weekly = try historyLine(id: "claude.7d", period: .weekly, label: "7d")
        let provider = ProviderHistory(provider: .claude, isRegistered: true, canChart: true, lines: [session, weekly], failures: [])

        let chart = HistoryPresentation.chartLines(for: provider, span: .day)
        XCTAssertFalse(chart.sessionHidden)
        XCTAssertEqual(chart.lines, [session, weekly])
    }

    // 14. testSessionOnlyProviderAtSevenAndThirtyDays
    func testSessionOnlyProviderAtSevenAndThirtyDays() throws {
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try historyLine(id: "claude.5h", period: .session, label: "5h", at: time)
        let provider = ProviderHistory(
            provider: .claude,
            isRegistered: true,
            canChart: true,
            lines: [session],
            failures: [HistoryFailure(t: time, outcome: "transport")]
        )

        for (span, phrase) in [(HistorySpan.week, "the last 7 days"), (.month, "the last 30 days")] {
            let chart = HistoryPresentation.chartLines(for: provider, span: span)
            let label = HistoryPresentation.accessibilityLabel(name: "Claude", history: provider, span: span)
            XCTAssertTrue(chart.sessionHidden, "\(span)")
            XCTAssertTrue(chart.lines.isEmpty, "\(span)")
            XCTAssertEqual(label, "Claude, \(phrase). 1 failed read. 5-hour detail is shown for 24 hours.")
            XCTAssertFalse(label.contains("no readings"), "\(span)")
        }
        XCTAssertEqual(provider.failures.count, 1)
    }

    // 15. Slice 1.1, Codex plan review F2. A session-only row with no failures draws no chart, and the full spoken
    // label was bound only to the chart, so VoiceOver heard "Claude" and "5h in 24h" and never the sentence.
    func testSessionOnlyRowWithoutFailuresSpeaksWhereFiveHourDetailIs() throws {
        let now = RenderProbe.fixtureCapturedAt
        let pool = try QuotaPool(validating: "claude.subscription")
        let window = UsageWindow(id: try WindowID(validating: "claude.five-hour"), pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 40), resetsAt: now.addingTimeInterval(3_600))
        let readAt = now.addingTimeInterval(-600)
        let snapshot = ProviderSnapshot(provider: .claude, reading: ProviderReading(windows: [window], pools: []), source: try SourceID(validating: "claude.test"), sourceDisplayName: "Test", readAt: readAt)
        let sample = UsageSample(v: 1, t: readAt, provider: .claude, outcome: UsageSample.liveOutcome, snapshot: snapshot)
        let input = HistoryProviderInput(provider: .claude, corePool: pool, pollInterval: 300)

        for (span, phrase) in [(HistorySpan.week, "the last 7 days"), (.month, "the last 30 days")] {
            let history = UsageHistoryBuilder.build(samples: [sample], span: span, now: now, registered: [input], known: [input], recordingStartedAt: nil, someHistoryUnreadable: false)
            let (_, statusItem) = RenderProbe.makeThreeProvidersManyPoolsPopover(now: now)
            statusItem.setHistoryStateForProbe(.loaded(history), span: span)

            let hostingView = NSHostingView(rootView: HistoryView(model: statusItem, history: statusItem.popoverHistory))
            hostingView.frame = NSRect(x: 0, y: 0, width: 420, height: 600)
            let hostWindow = NSWindow(contentRect: hostingView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            hostWindow.contentView = hostingView
            hostingView.layoutSubtreeIfNeeded()

            let rootChildren = hostingView.accessibilityChildren() ?? []
            let labels = accessibilityLabels(in: hostingView)
            guard !rootChildren.isEmpty else {
                throw XCTSkip("NSHostingView returned no accessibility children; this test process cannot reach the SwiftUI accessibility tree.")
            }
            XCTAssertTrue(labels.contains("Claude, \(phrase). 5-hour detail is shown for 24 hours."), "\(span): \(labels)")
        }
    }

    // Walks the mounted view's accessibility tree as VoiceOver would, collecting every non-empty label.
    private func accessibilityLabels(in element: NSAccessibilityProtocol) -> [String] {
        var labels: [String] = []
        if let label = element.accessibilityLabel(), !label.isEmpty { labels.append(label) }
        for child in element.accessibilityChildren() ?? [] {
            if let child = child as? NSAccessibilityProtocol { labels += accessibilityLabels(in: child) }
        }
        return labels
    }

    private func historyLine(
        id: String,
        period: QuotaPeriod,
        label: String,
        at date: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) throws -> HistoryLine {
        HistoryLine(
            window: try WindowID(validating: id),
            period: period,
            displayLabel: label,
            segments: [[HistoryPoint(t: date, used: try Percentage(used: 40), resetsAt: date.addingTimeInterval(86_400))]]
        )
    }
}
