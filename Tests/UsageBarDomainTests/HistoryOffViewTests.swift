import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

/// v1.3 Settings slice 2, Task 5: the History views say "Off". Copy from the plan's Global Constraints.
@MainActor
final class HistoryOffViewTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    /// Tue 2 Jan 2024 00:00 UTC, the start of a 24h span.
    private let spanStart = Date(timeIntervalSince1970: 1_704_153_600)

    private func h(_ hours: Double) -> Date { spanStart.addingTimeInterval(hours * 3600) }

    private func reading(_ t: Date) throws -> HistoryEvent {
        HistoryEvent(t: t, kind: .reading([HistoryEventValue(window: try WindowID(validating: "codex.5h"), label: "5h",
                                                             used: try Percentage(used: 20))]))
    }

    private func provider(events: [HistoryEvent] = [], off: [ProviderOffStretch]) -> ProviderHistory {
        ProviderHistory(provider: .codex, isRegistered: true, canChart: true, lines: [], failures: [], events: events,
                        offStretches: off)
    }

    private func readout(_ provider: ProviderHistory, hover: Date?) -> String {
        HistoryWindowPresentation.readout(for: provider, name: "Codex", span: .day, hover: hover, timeZone: utc,
                                          spanStart: spanStart)
    }

    private func explanation(_ item: HistoryExplanation) -> String {
        HistoryWindowPresentation.explanationText(item, provider: .codex, name: "Codex", span: .day, timeZone: utc,
                                                  spanStart: spanStart)
    }

    private func spoken(_ provider: ProviderHistory) -> String {
        HistoryPresentation.accessibilityLabel(name: "Codex", history: provider, span: .day, spanStart: spanStart,
                                               timeZone: utc)
    }

    // MARK: Readout

    func testHoverInsideOffShowsOff() throws {
        // A reading nine minutes before the hover: the nearest-event path would describe it.
        let codex = provider(events: [try reading(h(9.95))], off: [ProviderOffStretch(from: h(10), until: h(12))])
        XCTAssertEqual(readout(codex, hover: h(10.1)), "Off Tue 10:00 – 12:00")
    }

    func testHoverOutsideOffUnchanged() throws {
        let codex = provider(events: [try reading(h(9.9))], off: [ProviderOffStretch(from: h(10), until: h(12))])
        XCTAssertEqual(readout(codex, hover: h(9.95)), "Tue 09:54 · 5h 80% left")
        XCTAssertEqual(readout(codex, hover: h(12)), "Tue 09:54 · 5h 80% left", "until is outside the stretch")
    }

    func testLatestReadoutOffSince() throws {
        let codex = provider(events: [try reading(h(9.9))], off: [ProviderOffStretch(from: h(10), until: nil)])
        XCTAssertEqual(readout(codex, hover: nil), "Off since Tue 10:00")
    }

    func testHoverRuleDrawsAtHoverInsideOff() throws {
        let codex = provider(events: [try reading(h(9.95))], off: [ProviderOffStretch(from: h(10), until: h(12))])
        XCTAssertEqual(HistoryWindowPresentation.hoverRuleTime(for: codex, hover: h(10.1)), h(10.1))
        XCTAssertEqual(HistoryWindowPresentation.hoverRuleTime(for: codex, hover: h(9.9)), h(9.95))
        XCTAssertNil(HistoryWindowPresentation.hoverRuleTime(for: codex, hover: nil))
    }

    // MARK: Explanation and empty-state text

    func testOffUntilWhenBegunBeforeSpan() {
        XCTAssertEqual(explanation(.off(from: spanStart, until: h(3))), "Off until Tue 03:00")
        XCTAssertEqual(explanation(.off(from: h(1), until: h(3))), "Off Tue 01:00 – 03:00")
        XCTAssertEqual(readout(provider(off: [ProviderOffStretch(from: spanStart, until: h(3))]), hover: h(1)),
                       "Off until Tue 03:00")
    }

    func testOffWholeSpanText() {
        let whole = provider(off: [ProviderOffStretch(from: spanStart, until: nil)])
        XCTAssertEqual(explanation(.off(from: spanStart, until: nil)), "Off for the last 24 hours")
        XCTAssertEqual(HistoryPresentation.noDataText(for: whole, span: .day, spanStart: spanStart),
                       "Off for the last 24 hours")
        XCTAssertEqual(readout(whole, hover: nil), "Off for the last 24 hours")
    }

    func testPartlyOffNoReadingsText() {
        for off in [ProviderOffStretch(from: h(10), until: h(12)), ProviderOffStretch(from: h(10), until: nil),
                    ProviderOffStretch(from: spanStart, until: h(3))] {
            XCTAssertEqual(HistoryPresentation.noDataText(for: provider(off: [off]), span: .day, spanStart: spanStart),
                           "No readings while on")
        }
    }

    func testNoOffNoReadingsTextUnchanged() {
        XCTAssertEqual(HistoryPresentation.noDataText(for: provider(off: []), span: .day, spanStart: spanStart),
                       "No readings in the last 24 hours")
        XCTAssertEqual(readout(provider(off: []), hover: nil), "No readings in the last 24 hours")
    }

    // MARK: VoiceOver

    func testAccessibilityOffWholeSpan() {
        XCTAssertEqual(spoken(provider(off: [ProviderOffStretch(from: spanStart, until: nil)])),
                       "Codex, off for the last 24 hours.")
    }

    func testAccessibilityOffSince() {
        XCTAssertEqual(spoken(provider(off: [ProviderOffStretch(from: h(10), until: nil)])),
                       "Codex, no readings while on. Off since Tue 10:00.")
    }

    func testAccessibilityOffPart() {
        XCTAssertEqual(spoken(provider(off: [ProviderOffStretch(from: h(10), until: h(12))])),
                       "Codex, no readings while on. Off for part of the last 24 hours.")
    }

    // MARK: F3 notes

    func testNotesSayASwitchWasNotRecorded() {
        func notes(unreadable: Bool, notRecorded: Bool) -> [String] {
            HistoryPresentation.notes(for: UsageHistory(span: .day, start: spanStart, end: h(24), providers: [],
                                                        recordingStartedAt: nil, someHistoryUnreadable: unreadable,
                                                        switchNotRecorded: notRecorded))
        }
        XCTAssertEqual(notes(unreadable: false, notRecorded: true), ["A switch was not recorded"])
        XCTAssertEqual(notes(unreadable: true, notRecorded: true),
                       ["Some history could not be read", "A switch was not recorded"])
        XCTAssertEqual(notes(unreadable: false, notRecorded: false), [])
    }
}
