import XCTest
@testable import UsageBarDomain

/// v1.3 Settings slice 2, Task 1: turning switch records into proven off stretches. Every test asserts the whole
/// result, stretches and `incomplete` together: a stretch-only assertion let the sort and future-record mutations
/// pass (Codex F5 on plan v1, 6 Nov 2026).
final class ProviderOffStretchTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var end: Date { t0.addingTimeInterval(10 * 3600) }

    private func at(_ hours: Double) -> Date { t0.addingTimeInterval(hours * 3600) }

    /// Codex records numbered 1, 2, 3 ... in file order, unless `legacy` (no seq).
    private func records(_ steps: [(Double, Bool)], legacy: Bool = false) -> [ProviderSwitchRecord] {
        steps.enumerated().map { index, step in
            ProviderSwitchRecord(t: at(step.0), provider: .codex, on: step.1, seq: legacy ? nil : index + 1)
        }
    }

    private func rec(_ hours: Double, on: Bool, seq: Int?, provider: ProviderID = .codex) -> ProviderSwitchRecord {
        ProviderSwitchRecord(t: at(hours), provider: provider, on: on, seq: seq)
    }

    private func stretches(_ records: [ProviderSwitchRecord], currentlyOff: Bool, expectedSeq: Int? = nil)
        -> ProviderOffStretches
    {
        ProviderSwitchHistory.offStretches(records: records, provider: .codex, currentlyOff: currentlyOff,
                                           expectedSeq: expectedSeq, start: t0, end: end)
    }

    private func expect(_ pairs: [(Double, Double?)], incomplete: Bool) -> ProviderOffStretches {
        ProviderOffStretches(
            stretches: pairs.map { ProviderOffStretch(from: at($0.0), until: $0.1.map(at)) },
            incomplete: incomplete
        )
    }

    // MARK: Codex's sequences (plan review F1 and F2, 6 Nov)

    func testOneLostWriteDropsTheBridgedStretch() {
        let log = [rec(1, on: false, seq: 1), rec(3, on: false, seq: 3), rec(4, on: true, seq: 4)]
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([(3, 4)], incomplete: true))
    }

    func testTwoLostWritesDrawNothing() {
        let log = [rec(1, on: false, seq: 1), rec(4, on: true, seq: 4)]
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([], incomplete: true))
    }

    func testRewindBetweenStretchesCutsEarlierStretch() {
        let log = records([(1, false), (8, true), (3, false), (4, true)])
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([(1, 3), (3, 4)], incomplete: true))
    }

    func testRewindPastRecordAfterEnd() {
        let log = records([(1, false), (2, true), (11, false)])
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([(1, 2)], incomplete: true))
    }

    func testLostTailDropsOpenStretch() {
        let log = [rec(1, on: false, seq: 1)]
        XCTAssertEqual(stretches(log, currentlyOff: true, expectedSeq: 3), expect([], incomplete: true))
    }

    func testLostTailKeepsClosedStretches() {
        let log = records([(1, false), (2, true), (3, false)])
        XCTAssertEqual(stretches(log, currentlyOff: true, expectedSeq: 5), expect([(1, 2)], incomplete: true))
    }

    func testCountBelowFileIsFlagged() {
        let log = records([(1, false), (2, true)])
        XCTAssertEqual(stretches(log, currentlyOff: false, expectedSeq: 1), expect([(1, 2)], incomplete: true))
    }

    func testCountEqualToFileIsComplete() {
        let log = records([(1, false), (2, true)])
        XCTAssertEqual(stretches(log, currentlyOff: false, expectedSeq: 2), expect([(1, 2)], incomplete: false))
    }

    func testLegacyOnlyLogWithExpectedCountIsTailGap() {
        let log = records([(1, false)], legacy: true)
        XCTAssertEqual(stretches(log, currentlyOff: true, expectedSeq: 1), expect([], incomplete: true))
    }

    // MARK: One or more per rule

    func testNoRecordsMeansOnThroughout() {
        XCTAssertEqual(stretches([], currentlyOff: false), expect([], incomplete: false))
    }

    func testOffThenOnGivesOneClosedStretch() {
        XCTAssertEqual(stretches(records([(1, false), (3, true)]), currentlyOff: false),
                       expect([(1, 3)], incomplete: false))
    }

    func testOffStillOpenAtEndWhenCurrentlyOff() {
        XCTAssertEqual(stretches(records([(1, false)]), currentlyOff: true), expect([(1, nil)], incomplete: false))
    }

    func testOtherProvidersRecordsIgnored() {
        let log = [rec(1, on: false, seq: 1), rec(2, on: false, seq: 1, provider: .claude),
                   rec(3, on: true, seq: 2), rec(4, on: true, seq: 2, provider: .claude)]
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([(1, 3)], incomplete: false))
    }

    func testRepeatedOffIsAGap() {
        let log = records([(1, false), (2, false), (3, true)], legacy: true)
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([(2, 3)], incomplete: true))
    }

    func testRepeatedOnIsAGap() {
        let log = records([(1, true), (2, false), (3, true), (4, true)], legacy: true)
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([(2, 3)], incomplete: true))
    }

    func testFirstOnIsALostOff() {
        // Before the first record the provider was on (rule 3), and an unchanged click writes nothing, so a first On
        // proves its Off was lost (Fable diff review F1, 6 Nov 2026).
        XCTAssertEqual(stretches(records([(2, true)], legacy: true), currentlyOff: false), expect([], incomplete: true))
    }

    func testMaxSeqIsAGapNotATrap() {
        // A damaged or hand-edited number at Int.max: the next number cannot follow it, so the fold reads a gap
        // rather than trapping on `lastSeq + 1` (Codex P2 on PR #19, 6 Nov 2026).
        let log = [rec(1, on: false, seq: .max), rec(2, on: true, seq: 1)]
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([], incomplete: true))
    }

    func testFirstSeqAboveOneIsAGap() {
        let log = [rec(1, on: false, seq: 3), rec(2, on: true, seq: 4)]
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([(1, 2)], incomplete: true))
    }

    func testSeqAfterLegacyIsContinuous() {
        let log = [rec(1, on: false, seq: nil), rec(2, on: true, seq: 1)]
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([(1, 2)], incomplete: false))
    }

    func testFileOrderNotTimeOrder() {
        XCTAssertEqual(stretches(records([(5, false), (4, true)]), currentlyOff: false),
                       expect([], incomplete: true))
    }

    func testSortedOrderWouldDrawFalseStretch() {
        // Sorted by time these give [3h, 8h]; in file order the rewind cuts that away and Off(1) stays open.
        let log = records([(3, false), (8, true), (1, false)])
        XCTAssertEqual(stretches(log, currentlyOff: true), expect([(1, nil)], incomplete: true))
    }

    func testFutureRecordWithAgreeingSettingIsFlagged() {
        // Without rule 6, On(11) would close the stretch and the clip would give [1h, 10h], complete.
        let log = records([(1, false), (11, true)])
        XCTAssertEqual(stretches(log, currentlyOff: false), expect([], incomplete: true))
    }

    func testStretchStartingBeforeSpanIsClipped() {
        XCTAssertEqual(stretches(records([(-2, false), (1, true)]), currentlyOff: false),
                       expect([(0, 1)], incomplete: false))
    }

    func testOffBeforeSpanStillOffIsWholeSpan() {
        // The spec's "state at the start of any span, even before the oldest sample file" (spec lines 140-141).
        XCTAssertEqual(stretches(records([(-20 * 24, false)]), currentlyOff: true),
                       expect([(0, nil)], incomplete: false))
    }

    func testStretchWhollyBeforeSpanDropped() {
        XCTAssertEqual(stretches(records([(-3, false), (-2, true)]), currentlyOff: false),
                       expect([], incomplete: false))
    }

    func testLostOnRecordDropsOpenStretch() {
        XCTAssertEqual(stretches(records([(1, false)]), currentlyOff: false), expect([], incomplete: true))
    }

    func testLostOffRecordDrawsNothing() {
        XCTAssertEqual(stretches([], currentlyOff: true), expect([], incomplete: true))
    }

    func testLostOnKeepsEarlierClosedStretches() {
        XCTAssertEqual(stretches(records([(1, false), (2, true), (3, false)]), currentlyOff: false),
                       expect([(1, 2)], incomplete: true))
    }

    func testOutputSortedAndDisjoint() {
        let log = [rec(1, on: false, seq: 1), rec(5, on: true, seq: 2), rec(3, on: false, seq: 3),
                   rec(6, on: true, seq: 4), rec(2, on: false, seq: 5), rec(4, on: true, seq: 6),
                   rec(7, on: false, seq: 8), rec(8, on: true, seq: 9)]
        let result = stretches(log, currentlyOff: false)
        XCTAssertTrue(result.incomplete)
        XCTAssertFalse(result.stretches.isEmpty)
        for (index, stretch) in result.stretches.enumerated() {
            let until = try? XCTUnwrap(stretch.until)
            XCTAssertNotNil(until)
            if let until { XCTAssertLessThan(stretch.from, until) }
            if index > 0, let previousUntil = result.stretches[index - 1].until {
                XCTAssertLessThanOrEqual(previousUntil, stretch.from)
            }
        }
    }

    // MARK: Coding

    func testLegacyLineDecodes() throws {
        // The exact shape slice 1 writes: sorted keys, no seq (`ProviderSwitchLog.swift`, `append`).
        let line = #"{"on":false,"provider":"codex","t":"2026-11-06T09:00:00.000Z"}"#
        let record = try CacheCoding.decoder().decode(ProviderSwitchRecord.self, from: Data(line.utf8))
        XCTAssertEqual(record.provider, .codex)
        XCTAssertFalse(record.on)
        XCTAssertNil(record.seq)
    }

    func testSeqRoundTrips() throws {
        let encoder = CacheCoding.encoder()
        encoder.outputFormatting = [.sortedKeys]
        let numbered = rec(1, on: true, seq: 7)
        let data = try encoder.encode(numbered)
        XCTAssertEqual(try CacheCoding.decoder().decode(ProviderSwitchRecord.self, from: data), numbered)
        let legacy = try encoder.encode(rec(1, on: true, seq: nil))
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("seq"), "nil seq must not be encoded")
    }
}
