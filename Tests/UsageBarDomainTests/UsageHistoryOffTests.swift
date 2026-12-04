import XCTest
@testable import UsageBarDomain

/// v1.3 Settings slice 2, Task 3: the builder draws off. Off stretches cut "no readings" gaps, split lines, get their
/// own explanation, and never become failures. `state` loads from switch evidence alone (Codex F3 on plan v1).
/// The existing builder and explanation suites, unchanged, are the regression for "no stretches".
final class UsageHistoryOffTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let provider = ProviderID.codex
    private var start: Date { now.addingTimeInterval(-HistorySpan.day.duration) }

    /// Hours from ten hours before `now`: `h(10) == now`.
    private func h(_ hours: Double) -> Date { now.addingTimeInterval((hours - 10) * 3600) }

    private func pool() throws -> QuotaPool { try QuotaPool(validating: "codex.subscription") }
    private func input() throws -> HistoryProviderInput {
        HistoryProviderInput(provider: provider, corePool: try pool(), pollInterval: 300)
    }

    private func sample(_ t: Date, outcome: String = UsageSample.liveOutcome) throws -> UsageSample {
        guard outcome == UsageSample.liveOutcome else {
            return UsageSample(v: 1, t: t, provider: provider, outcome: outcome, snapshot: nil)
        }
        let window = try UsageWindow(id: try WindowID(validating: "codex.5h"), pool: try pool(), period: .session,
                                     displayLabel: "5h", used: try Percentage(used: 20),
                                     resetsAt: now.addingTimeInterval(3600))
        let snapshot = ProviderSnapshot(provider: provider,
                                        reading: ProviderReading(windows: [window],
                                                                 pools: [QuotaPoolInfo(pool: try pool(), displayName: "Codex")]),
                                        source: try SourceID(validating: "codex.test"), sourceDisplayName: "Test",
                                        readAt: t)
        return UsageSample(v: 1, t: t, provider: provider, outcome: UsageSample.liveOutcome, snapshot: snapshot)
    }

    /// Live samples every five minutes from `from` to `to`, both included.
    private func every5(_ from: Date, _ to: Date) throws -> [UsageSample] {
        try stride(from: 0, through: to.timeIntervalSince(from), by: 300).map { try sample(from.addingTimeInterval($0)) }
    }

    private func build(_ samples: [UsageSample], off: [ProviderOffStretch], recordingStartedAt: Date? = nil,
                       switchLogUnreadable: Bool = false) throws -> UsageHistory {
        UsageHistoryBuilder.build(samples: samples, span: .day, now: now, registered: [try input()],
                                  known: [try input()], recordingStartedAt: recordingStartedAt ?? h(0),
                                  someHistoryUnreadable: false, offStretches: [provider: off],
                                  switchLogUnreadable: switchLogUnreadable)
    }

    private func stretch(_ from: Date, _ until: Date?) -> ProviderOffStretch {
        ProviderOffStretch(from: from, until: until)
    }

    // MARK: Builder rules

    func testOffStretchReplacesNoReadings() throws {
        let history = try build(try every5(h(0), h(1)) + every5(h(3), h(10)), off: [stretch(h(1), h(3))])
        let codex = try XCTUnwrap(history.providers.first)
        XCTAssertEqual(codex.explanations, [.off(from: h(1), until: h(3))])
        XCTAssertEqual(codex.offStretches, [stretch(h(1), h(3))])
    }

    func testGapLongerThanOffKeepsNoReadingsRemainder() throws {
        let history = try build(try every5(h(0), h(1)) + every5(h(5), h(10)), off: [stretch(h(2), h(3))])
        XCTAssertEqual(history.providers.first?.explanations,
                       [.noReadings(from: h(3), until: h(5)), .off(from: h(2), until: h(3)),
                        .noReadings(from: h(1), until: h(2))])
    }

    func testLeadingRemainderBeforeOff() throws {
        let history = try build(try every5(h(3), h(10)), off: [stretch(h(1), h(3))])
        XCTAssertEqual(history.providers.first?.explanations,
                       [.off(from: h(1), until: h(3)), .noReadings(from: h(0), until: h(1))])
    }

    func testTrailingRemainderAfterOffStaysOpen() throws {
        let history = try build(try every5(h(0), h(5)), off: [stretch(h(5), h(7))])
        XCTAssertEqual(history.providers.first?.explanations,
                       [.noReadings(from: h(7), until: nil), .off(from: h(5), until: h(7))])
    }

    func testRemainderAtThresholdNotEmitted() throws {
        // The remainder before the stretch is exactly 2 * pollInterval (600 s): not longer, so not emitted.
        let history = try build(try every5(h(0), h(1)) + every5(h(3), h(10)),
                                off: [stretch(h(1).addingTimeInterval(600), h(3))])
        XCTAssertEqual(history.providers.first?.explanations, [.off(from: h(1).addingTimeInterval(600), until: h(3))])
    }

    func testShortOffSplitsLine() throws {
        // Three minutes off between two samples five minutes apart: under the gap threshold, same window, no reset.
        let offFrom = h(5).addingTimeInterval(60)
        let history = try build(try every5(h(0), h(10)), off: [stretch(offFrom, offFrom.addingTimeInterval(180))])
        let codex = try XCTUnwrap(history.providers.first)
        XCTAssertEqual(codex.lines.first?.segments.count, 2)
        XCTAssertEqual(codex.explanations, [.off(from: offFrom, until: offFrom.addingTimeInterval(180))])
    }

    func testTrailingOffOpen() throws {
        let history = try build(try every5(h(0), h(9)), off: [stretch(h(9), nil)])
        XCTAssertEqual(history.providers.first?.explanations, [.off(from: h(9), until: nil)])
    }

    func testLeadingOffFromBeforeSpan() throws {
        let history = UsageHistoryBuilder.build(samples: try every5(h(2), h(10)), span: .day, now: now,
                                                registered: [try input()], known: [try input()],
                                                recordingStartedAt: nil, someHistoryUnreadable: false,
                                                offStretches: [provider: [stretch(start, h(2))]])
        XCTAssertEqual(history.providers.first?.explanations, [.off(from: start, until: h(2))])
    }

    func testProviderOffWholeSpanNoSamples() throws {
        let history = try build([], off: [stretch(start, nil)])
        let codex = try XCTUnwrap(history.providers.first)
        XCTAssertEqual(codex.offStretches, [stretch(start, nil)])
        XCTAssertEqual(codex.explanations, [.off(from: start, until: nil)])
        XCTAssertTrue(codex.lines.isEmpty)
        XCTAssertTrue(codex.failures.isEmpty)
    }

    func testOffNeverBecomesFailure() throws {
        let fixtures = [
            try build(try every5(h(0), h(1)) + every5(h(3), h(10)), off: [stretch(h(1), h(3))]),
            try build(try every5(h(0), h(9)), off: [stretch(h(9), nil)]),
            try build([], off: [stretch(start, nil)]),
        ]
        for history in fixtures {
            let codex = try XCTUnwrap(history.providers.first)
            XCTAssertTrue(codex.failures.isEmpty)
            XCTAssertFalse(codex.events.contains { if case .failure = $0.kind { return true }; return false })
        }
    }

    func testExplanationOrderWithOff() throws {
        // A cancelled read at 5h and an off stretch from 5h share a `from`: off comes first.
        let samples = try every5(h(0), h(5).addingTimeInterval(-300)) + [try sample(h(5), outcome: "cancelled")]
            + every5(h(6), h(10))
        let history = try build(samples, off: [stretch(h(5), h(6))])
        XCTAssertEqual(history.providers.first?.explanations,
                       [.off(from: h(5), until: h(6)), .cancelled(count: 1, from: h(5), to: h(5))])
    }

    // MARK: state over both sources

    private func read(_ folder: UsageHistoryRead.Folder, hasRecording: Bool = false,
                      samples: [UsageSample] = [], skipped: Int = 0) -> UsageHistoryRead {
        UsageHistoryRead(folder: folder, hasRecording: hasRecording, samples: samples,
                         recordingStartedAt: samples.first?.t, skippedLines: skipped, unreadableFiles: 0)
    }

    private func state(_ read: UsageHistoryRead, off: [ProviderOffStretch] = [], unreadable: Bool = false,
                       notRecorded: Bool = false) throws -> HistoryState
    {
        UsageHistoryBuilder.state(read: read, span: .day, now: now, registered: [try input()], known: [try input()],
                                  offStretches: off.isEmpty ? [:] : [provider: off], switchLogUnreadable: unreadable,
                                  switchNotRecorded: notRecorded)
    }

    // F3 (Fable's diff review): a click that was not written is not a read failure.

    func testNotRecordedWithNoSamplesLoads() throws {
        for folder in [read(.missing), read(.present, hasRecording: false)] {
            let result = try state(folder, notRecorded: true)
            guard case let .loaded(history) = result else { return XCTFail("expected .loaded, got \(result)") }
            XCTAssertTrue(history.switchNotRecorded)
            XCTAssertFalse(history.someHistoryUnreadable)
        }
    }

    func testNotRecordedIsNotUnreadable() throws {
        let result = try state(read(.present, hasRecording: true, samples: try every5(h(0), h(10))), notRecorded: true)
        guard case let .loaded(history) = result else { return XCTFail("expected .loaded, got \(result)") }
        XCTAssertTrue(history.switchNotRecorded)
        XCTAssertFalse(history.someHistoryUnreadable)
    }

    func testMissingSamplesWithStretchesLoads() throws {
        let result = try state(read(.missing), off: [stretch(h(1), nil)])
        guard case let .loaded(history) = result else { return XCTFail("expected .loaded, got \(result)") }
        XCTAssertEqual(history.providers.first?.offStretches, [stretch(h(1), nil)])
        XCTAssertNil(history.recordingStartedAt)
        XCTAssertFalse(history.someHistoryUnreadable)
    }

    func testNoRecordingWithStretchesLoads() throws {
        let result = try state(read(.present, hasRecording: false), off: [stretch(h(1), nil)])
        guard case let .loaded(history) = result else { return XCTFail("expected .loaded, got \(result)") }
        XCTAssertEqual(history.providers.first?.offStretches, [stretch(h(1), nil)])
    }

    func testMissingSamplesUnreadableSwitchLogIsUnreadable() throws {
        XCTAssertEqual(try state(read(.missing), unreadable: true), .unreadable)
    }

    func testNoRecordingUnreadableSwitchLogIsUnreadable() throws {
        XCTAssertEqual(try state(read(.present, hasRecording: false), unreadable: true), .unreadable)
    }

    func testUnreadableSamplesWithStretchesStaysUnreadable() throws {
        XCTAssertEqual(try state(read(.unreadable), off: [stretch(h(1), nil)]), .unreadable)
    }

    func testLoadedSwitchLogFlagSetsUnreadable() throws {
        let result = try state(read(.present, hasRecording: true, samples: try every5(h(0), h(10))), unreadable: true)
        guard case let .loaded(history) = result else { return XCTFail("expected .loaded, got \(result)") }
        XCTAssertTrue(history.someHistoryUnreadable)
    }

    func testNoSourcesStaysNoHistory() throws {
        XCTAssertEqual(try state(read(.missing)), .noHistory)
        XCTAssertEqual(try state(read(.present, hasRecording: false)), .noHistory)
    }
}
