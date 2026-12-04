import XCTest
@testable import UsageBarDomain

final class UsageHistoryExplanationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeSample(
        t: Date,
        provider: ProviderID,
        outcome: String = UsageSample.liveOutcome,
        windows: [UsageWindow] = [],
        pools: [QuotaPoolInfo] = []
    ) throws -> UsageSample {
        let snap: ProviderSnapshot?
        if outcome == UsageSample.liveOutcome {
            snap = ProviderSnapshot(
                provider: provider,
                reading: ProviderReading(windows: windows, pools: pools),
                source: try SourceID(validating: "\(provider.rawValue).test"),
                sourceDisplayName: "Test",
                readAt: t
            )
        } else {
            snap = nil
        }
        return UsageSample(v: 1, t: t, provider: provider, outcome: outcome, snapshot: snap)
    }

    // 1. testGapBeyondThresholdBetweenSamplesIsNoReadings: samples 601 s apart → one item; 600 s apart → none.
    func testGapBeyondThresholdBetweenSamplesIsNoReadings() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-2000)
        let testNow = base.addingTimeInterval(900)
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        // 601 s apart -> one .noReadings item between s0 and s1
        let s0 = try makeSample(t: base, provider: provider, windows: [try makeWin()])
        let s1 = try makeSample(t: base.addingTimeInterval(601), provider: provider, windows: [try makeWin()])

        let h601 = UsageHistoryBuilder.build(
            samples: [s0, s1],
            span: .day,
            now: testNow,
            registered: [input],
            known: [input],
            recordingStartedAt: base,
            someHistoryUnreadable: false
        )
        let explanations601 = h601.providers.first?.explanations ?? []
        XCTAssertEqual(explanations601, [.noReadings(from: s0.t, until: s1.t)])

        // 600 s apart -> none between s0 and s1
        let s1_600 = try makeSample(t: base.addingTimeInterval(600), provider: provider, windows: [try makeWin()])
        let h600 = UsageHistoryBuilder.build(
            samples: [s0, s1_600],
            span: .day,
            now: testNow,
            registered: [input],
            known: [input],
            recordingStartedAt: base,
            someHistoryUnreadable: false
        )
        let explanations600 = h600.providers.first?.explanations ?? []
        XCTAssertEqual(explanations600, [])
    }

    // 2. testTrailingGapIsNoReadingsUntilNil: last sample 601 s before end → .noReadings(from: last, until: nil); 600 s → none.
    func testTrailingGapIsNoReadingsUntilNil() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        // 601 s before end -> .noReadings(from: last, until: nil)
        let t601 = now.addingTimeInterval(-601)
        let s601 = try makeSample(t: t601, provider: provider, windows: [try makeWin()])
        let h601 = UsageHistoryBuilder.build(
            samples: [s601],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t601,
            someHistoryUnreadable: false
        )
        XCTAssertEqual(h601.providers.first?.explanations, [.noReadings(from: t601, until: nil)])

        // 600 s before end -> none
        let t600 = now.addingTimeInterval(-600)
        let s600 = try makeSample(t: t600, provider: provider, windows: [try makeWin()])
        let h600 = UsageHistoryBuilder.build(
            samples: [s600],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t600,
            someHistoryUnreadable: false
        )
        XCTAssertEqual(h600.providers.first?.explanations, [])
    }

    // 3. testLeadingGapCountsFromRecordingStartWhenItIsInsideTheSpan (Codex F7):
    // recording started before the span, first sample 3,000 s after start → .noReadings(from: start, until: first).
    // recordingStartedAt 2,000 s after start → .noReadings(from: recordingStartedAt, until: first) (1,000 s > 600).
    // recordingStartedAt 2,700 s after start (300 s before the first sample) → none.
    func testLeadingGapCountsFromRecordingStartWhenItIsInsideTheSpan() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let start = now.addingTimeInterval(-HistorySpan.day.duration)
        let firstSampleTime = start.addingTimeInterval(3000)

        // Build samples from firstSampleTime to near now (every 300s) to avoid inter-sample or trailing gaps
        var samples: [UsageSample] = []
        var t = firstSampleTime
        while t <= now {
            samples.append(try makeSample(t: t, provider: provider, windows: [try makeWin()]))
            t = t.addingTimeInterval(300)
        }

        // Case 1: recording started before the span
        let hBefore = UsageHistoryBuilder.build(
            samples: samples,
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: start.addingTimeInterval(-1000),
            someHistoryUnreadable: false
        )
        XCTAssertEqual(hBefore.providers.first?.explanations, [.noReadings(from: start, until: firstSampleTime)])

        // Case 2: recordingStartedAt 2,000 s after start (1,000 s before first sample > 600)
        let recStart2000 = start.addingTimeInterval(2000)
        let h2000 = UsageHistoryBuilder.build(
            samples: samples,
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: recStart2000,
            someHistoryUnreadable: false
        )
        XCTAssertEqual(h2000.providers.first?.explanations, [.noReadings(from: recStart2000, until: firstSampleTime)])

        // Case 3: recordingStartedAt 2,700 s after start (300 s before first sample <= 600) -> none
        let recStart2700 = start.addingTimeInterval(2700)
        let h2700 = UsageHistoryBuilder.build(
            samples: samples,
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: recStart2700,
            someHistoryUnreadable: false
        )
        XCTAssertEqual(h2700.providers.first?.explanations, [])
    }

    // 4. testProviderWithNoSamplesHasNoExplanationsOrEvents
    func testProviderWithNoSamplesHasNoExplanationsOrEvents() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        let history = UsageHistoryBuilder.build(
            samples: [],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        XCTAssertTrue(prov.explanations.isEmpty)
        XCTAssertTrue(prov.events.isEmpty)
    }

    // 5. testConsecutiveFailuresOfOneKindAreOneItemAcrossBackoffGaps (focus 2):
    // transport at 0, 300, 900 and 2,700 s → one .failures(outcome: "transport", count: 4, from: 0, to: 2,700),
    // and one .noReadings(from: 900, until: 2,700).
    func testConsecutiveFailuresOfOneKindAreOneItemAcrossBackoffGaps() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        let base = now.addingTimeInterval(-3000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t900 = base.addingTimeInterval(900)
        let t2700 = base.addingTimeInterval(2700)

        let s0 = try makeSample(t: t0, provider: provider, outcome: "transport")
        let s1 = try makeSample(t: t300, provider: provider, outcome: "transport")
        let s2 = try makeSample(t: t900, provider: provider, outcome: "transport")
        let s3 = try makeSample(t: t2700, provider: provider, outcome: "transport")

        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2, s3],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        XCTAssertEqual(prov.explanations, [
            .noReadings(from: t900, until: t2700),
            .failures(outcome: "transport", count: 4, from: t0, to: t2700)
        ])
    }

    // 6. testDifferentOutcomeOrAReadingSplitsFailureRuns:
    // transport, timedOut → two items; transport, live, transport → two items.
    func testDifferentOutcomeOrAReadingSplitsFailureRuns() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-1000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)

        // Subcase 1: transport, timedOut
        let s0 = try makeSample(t: t0, provider: provider, outcome: "transport")
        let s1 = try makeSample(t: t300, provider: provider, outcome: "timedOut")
        let h1 = UsageHistoryBuilder.build(
            samples: [s0, s1],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )
        let prov1 = try XCTUnwrap(h1.providers.first)
        let failureItems1 = prov1.explanations.filter {
            if case .failures = $0 { return true }
            return false
        }
        XCTAssertEqual(failureItems1, [
            .failures(outcome: "timedOut", count: 1, from: t300, to: t300),
            .failures(outcome: "transport", count: 1, from: t0, to: t0)
        ])

        // Subcase 2: transport, live, transport
        let s2_0 = try makeSample(t: t0, provider: provider, outcome: "transport")
        let s2_1 = try makeSample(t: t300, provider: provider, windows: [try makeWin()])
        let s2_2 = try makeSample(t: t600, provider: provider, outcome: "transport")
        let h2 = UsageHistoryBuilder.build(
            samples: [s2_0, s2_1, s2_2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )
        let prov2 = try XCTUnwrap(h2.providers.first)
        let failureItems2 = prov2.explanations.filter {
            if case .failures = $0 { return true }
            return false
        }
        XCTAssertEqual(failureItems2, [
            .failures(outcome: "transport", count: 1, from: t600, to: t600),
            .failures(outcome: "transport", count: 1, from: t0, to: t0)
        ])
    }

    // 7. testCancelledReadIsExplainedAndEndsRuns (Codex F2):
    // live at 0, cancelled at 300, live at 600 → one .cancelled(count: 1, from: 300, to: 300), and no failure.
    // transport, cancelled, transport → two failure items and one cancelled item.
    func testCancelledReadIsExplainedAndEndsRuns() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-1000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)

        // Subcase 1: live, cancelled, live
        let s0 = try makeSample(t: t0, provider: provider, windows: [try makeWin()])
        let s1 = try makeSample(t: t300, provider: provider, outcome: "cancelled")
        let s2 = try makeSample(t: t600, provider: provider, windows: [try makeWin()])
        let h1 = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )
        let prov1 = try XCTUnwrap(h1.providers.first)
        let failureOrCancelled1 = prov1.explanations.filter {
            switch $0 {
            case .failures, .cancelled: return true
            default: return false
            }
        }
        XCTAssertEqual(failureOrCancelled1, [.cancelled(count: 1, from: t300, to: t300)])
        XCTAssertTrue(prov1.failures.isEmpty)

        // Subcase 2: transport, cancelled, transport
        let s2_0 = try makeSample(t: t0, provider: provider, outcome: "transport")
        let s2_1 = try makeSample(t: t300, provider: provider, outcome: "cancelled")
        let s2_2 = try makeSample(t: t600, provider: provider, outcome: "transport")
        let h2 = UsageHistoryBuilder.build(
            samples: [s2_0, s2_1, s2_2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )
        let prov2 = try XCTUnwrap(h2.providers.first)
        let failureOrCancelled2 = prov2.explanations.filter {
            switch $0 {
            case .failures, .cancelled: return true
            default: return false
            }
        }
        XCTAssertEqual(failureOrCancelled2, [
            .failures(outcome: "transport", count: 1, from: t600, to: t600),
            .cancelled(count: 1, from: t300, to: t300),
            .failures(outcome: "transport", count: 1, from: t0, to: t0)
        ])
    }

    // 8. testWholeDayWithoutASessionIsNoActiveSession (Codex F3; focus 3):
    // every Claude read all span has only the weekly core window, sessionAbsentMeansInactive: true →
    // one .noActiveSession from the first read to the last, and no .windowAbsent.
    // The same with sessionAbsentMeansInactive: false → nothing.
    func testWholeDayWithoutASessionIsNoActiveSession() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winWeekly = try WindowID(validating: "claude.7d")
        let reset = now.addingTimeInterval(86400)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-1000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)

        let s0 = try makeSample(t: t0, provider: provider, windows: [try makeWin()])
        let s1 = try makeSample(t: t300, provider: provider, windows: [try makeWin()])
        let s2 = try makeSample(t: t600, provider: provider, windows: [try makeWin()])

        // Policy on: sessionAbsentMeansInactive = true
        let inputActive = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: true)
        let hActive = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [inputActive],
            known: [inputActive],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )
        let provActive = try XCTUnwrap(hActive.providers.first)
        let windowOrSessionItemsActive = provActive.explanations.filter {
            switch $0 {
            case .noActiveSession, .windowAbsent: return true
            default: return false
            }
        }
        XCTAssertEqual(windowOrSessionItemsActive, [.noActiveSession(from: t0, to: t600)])

        // Policy off: sessionAbsentMeansInactive = false
        let inputInactive = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: false)
        let hInactive = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [inputInactive],
            known: [inputInactive],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )
        let provInactive = try XCTUnwrap(hInactive.providers.first)
        let windowOrSessionItemsInactive = provInactive.explanations.filter {
            switch $0 {
            case .noActiveSession, .windowAbsent: return true
            default: return false
            }
        }
        XCTAssertTrue(windowOrSessionItemsInactive.isEmpty)
    }

    // 9. testSessionStalePastResetAllSpanIsExplained (Codex F3):
    // a session window present in every read but past its reset → no session line, and one .windowAbsent(reason: .pastReset) over the whole span.
    func testSessionStalePastResetAllSpanIsExplained() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")

        let base = now.addingTimeInterval(-1000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)

        // Resets in the past (before sample t)
        let s0 = try makeSample(t: t0, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: t0.addingTimeInterval(-10))
        ])
        let s1 = try makeSample(t: t300, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: t0.addingTimeInterval(-10))
        ])
        let s2 = try makeSample(t: t600, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: t0.addingTimeInterval(-10))
        ])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        XCTAssertTrue(prov.lines.isEmpty)
        let windowAbsentItems = prov.explanations.filter {
            if case .windowAbsent = $0 { return true }
            return false
        }
        XCTAssertEqual(windowAbsentItems, [
            .windowAbsent(window: winSession, label: "5h", period: .session, reason: .pastReset, from: t0, to: t600)
        ])
    }

    // 10. testMissingWindowStretchIsOneItem:
    // for a provider with sessionAbsentMeansInactive: false, a session window drawable, missing in three reads, drawable →
    // one .windowAbsent(reason: .missing) from the first missing read to the last.
    func testMissingWindowStretchIsOneItem() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-2000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)
        let t900 = base.addingTimeInterval(900)
        let t1200 = base.addingTimeInterval(1200)

        let s0 = try makeSample(t: t0, provider: provider, windows: [try makeWin()])
        let s1 = try makeSample(t: t300, provider: provider, windows: [])
        let s2 = try makeSample(t: t600, provider: provider, windows: [])
        let s3 = try makeSample(t: t900, provider: provider, windows: [])
        let s4 = try makeSample(t: t1200, provider: provider, windows: [try makeWin()])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: false)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2, s3, s4],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        let windowAbsentItems = prov.explanations.filter {
            if case .windowAbsent = $0 { return true }
            return false
        }
        XCTAssertEqual(windowAbsentItems, [
            .windowAbsent(window: winSession, label: "5h", period: .session, reason: .missing, from: t300, to: t900)
        ])
    }

    // 11. testMissingSessionIsNotExplainedTwice:
    // the same input with sessionAbsentMeansInactive: true → one .noActiveSession, no .windowAbsent.
    func testMissingSessionIsNotExplainedTwice() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")
        let winWeekly = try WindowID(validating: "claude.7d")
        let reset = now.addingTimeInterval(3600)

        func makeSessionWin() throws -> UsageWindow {
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }
        func makeWeeklyWin() throws -> UsageWindow {
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-2000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)
        let t900 = base.addingTimeInterval(900)
        let t1200 = base.addingTimeInterval(1200)

        let s0 = try makeSample(t: t0, provider: provider, windows: [try makeSessionWin(), try makeWeeklyWin()])
        let s1 = try makeSample(t: t300, provider: provider, windows: [try makeWeeklyWin()])
        let s2 = try makeSample(t: t600, provider: provider, windows: [try makeWeeklyWin()])
        let s3 = try makeSample(t: t900, provider: provider, windows: [try makeWeeklyWin()])
        let s4 = try makeSample(t: t1200, provider: provider, windows: [try makeSessionWin(), try makeWeeklyWin()])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: true)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2, s3, s4],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        let sessionOrAbsentItems = prov.explanations.filter {
            switch $0 {
            case .noActiveSession, .windowAbsent: return true
            default: return false
            }
        }
        XCTAssertEqual(sessionOrAbsentItems, [.noActiveSession(from: t300, to: t900)])
    }

    // 11b. testMissingSessionBesideAnotherSessionIsStillExplained (Codex confirmation F3):
    // two core session windows S1 and S2 with different IDs. At 0 both drawable; at 300 S1 missing and S2 drawable;
    // at 600 both drawable. With sessionAbsentMeansInactive true and false alike → one .windowAbsent(S1, .missing, 300, 300)
    // and no .noActiveSession. The same with S2 present but past its reset at 300 → the same S1 item, plus S2's .pastReset item.
    func testMissingSessionBesideAnotherSessionIsStillExplained() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let s1ID = try WindowID(validating: "claude.5h-1")
        let s2ID = try WindowID(validating: "claude.5h-2")
        let reset = now.addingTimeInterval(3600)

        func makeS1(resetsAt: Date = reset) throws -> UsageWindow {
            try UsageWindow(id: s1ID, pool: pool, period: .session, displayLabel: "5h-1", used: try Percentage(used: 10), resetsAt: resetsAt)
        }
        func makeS2(resetsAt: Date = reset) throws -> UsageWindow {
            try UsageWindow(id: s2ID, pool: pool, period: .session, displayLabel: "5h-2", used: try Percentage(used: 10), resetsAt: resetsAt)
        }

        let base = now.addingTimeInterval(-1000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)

        let s0 = try makeSample(t: t0, provider: provider, windows: [try makeS1(), try makeS2()])
        let s1 = try makeSample(t: t300, provider: provider, windows: [try makeS2()])
        let s2 = try makeSample(t: t600, provider: provider, windows: [try makeS1(), try makeS2()])

        for policy in [false, true] {
            let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: policy)
            let history = UsageHistoryBuilder.build(
                samples: [s0, s1, s2],
                span: .day,
                now: now,
                registered: [input],
                known: [input],
                recordingStartedAt: t0,
                someHistoryUnreadable: false
            )
            let prov = try XCTUnwrap(history.providers.first)
            let items = prov.explanations.filter {
                switch $0 {
                case .noActiveSession, .windowAbsent: return true
                default: return false
                }
            }
            XCTAssertEqual(items, [
                .windowAbsent(window: s1ID, label: "5h-1", period: .session, reason: .missing, from: t300, to: t300)
            ], "policy: \(policy)")
        }

        // S2 present but past its reset at 300 -> S1 missing item plus S2's .pastReset item
        let s1_stale = try makeSample(t: t300, provider: provider, windows: [try makeS2(resetsAt: t300.addingTimeInterval(-10))])
        let inputStale = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: true)
        let hStale = UsageHistoryBuilder.build(
            samples: [s0, s1_stale, s2],
            span: .day,
            now: now,
            registered: [inputStale],
            known: [inputStale],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )
        let provStale = try XCTUnwrap(hStale.providers.first)
        let itemsStale = provStale.explanations.filter {
            switch $0 {
            case .noActiveSession, .windowAbsent: return true
            default: return false
            }
        }
        XCTAssertEqual(itemsStale, [
            .windowAbsent(window: s1ID, label: "5h-1", period: .session, reason: .missing, from: t300, to: t300),
            .windowAbsent(window: s2ID, label: "5h-2", period: .session, reason: .pastReset, from: t300, to: t300)
        ])
    }

    // 11c. testMissingSessionWithTheCorePoolAbsentIsStillExplained (Codex confirmation F3):
    // an observed session window, then a read holding only side-pool windows, then the session again.
    // Policy true and false → the S1 .missing item for the middle read, and no .noActiveSession.
    func testMissingSessionWithTheCorePoolAbsentIsStillExplained() throws {
        let provider = ProviderID.claude
        let corePool = try QuotaPool(validating: "claude.subscription")
        let sidePool = try QuotaPool(validating: "claude.side")
        let s1ID = try WindowID(validating: "claude.5h")
        let sideWinID = try WindowID(validating: "claude.side-win")
        let reset = now.addingTimeInterval(3600)

        func makeS1() throws -> UsageWindow {
            try UsageWindow(id: s1ID, pool: corePool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }
        func makeSideWin() throws -> UsageWindow {
            try UsageWindow(id: sideWinID, pool: sidePool, period: .session, displayLabel: "side", used: try Percentage(used: 10), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-1000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)

        let s0 = try makeSample(t: t0, provider: provider, windows: [try makeS1()])
        let s1 = try makeSample(t: t300, provider: provider, windows: [try makeSideWin()])
        let s2 = try makeSample(t: t600, provider: provider, windows: [try makeS1()])

        for policy in [false, true] {
            let input = HistoryProviderInput(provider: provider, corePool: corePool, pollInterval: 300, sessionAbsentMeansInactive: policy)
            let history = UsageHistoryBuilder.build(
                samples: [s0, s1, s2],
                span: .day,
                now: now,
                registered: [input],
                known: [input],
                recordingStartedAt: t0,
                someHistoryUnreadable: false
            )
            let prov = try XCTUnwrap(history.providers.first)
            let items = prov.explanations.filter {
                switch $0 {
                case .noActiveSession, .windowAbsent: return true
                default: return false
                }
            }
            XCTAssertEqual(items, [
                .windowAbsent(window: s1ID, label: "5h", period: .session, reason: .missing, from: t300, to: t300)
            ], "policy: \(policy)")
        }
    }

    // 11d. testCoveredReadSplitsUncoveredStretches:
    // policy true; S1 observed; reads where S1 is missing beside S2, then one read with no session window at all (rule 4),
    // then S1 missing beside S2 again → two S1 items and one .noActiveSession, never one S1 item spanning all three.
    func testCoveredReadSplitsUncoveredStretches() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let s1ID = try WindowID(validating: "claude.5h-1")
        let s2ID = try WindowID(validating: "claude.5h-2")
        let wID = try WindowID(validating: "claude.7d")
        let reset = now.addingTimeInterval(3600)

        func makeS1() throws -> UsageWindow {
            try UsageWindow(id: s1ID, pool: pool, period: .session, displayLabel: "5h-1", used: try Percentage(used: 10), resetsAt: reset)
        }
        func makeS2() throws -> UsageWindow {
            try UsageWindow(id: s2ID, pool: pool, period: .session, displayLabel: "5h-2", used: try Percentage(used: 10), resetsAt: reset)
        }
        func makeWeekly() throws -> UsageWindow {
            try UsageWindow(id: wID, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-2000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)
        let t900 = base.addingTimeInterval(900)
        let t1200 = base.addingTimeInterval(1200)

        // Read 0: S1, S2, W
        let s0 = try makeSample(t: t0, provider: provider, windows: [try makeS1(), try makeS2(), try makeWeekly()])
        // Read 1 (300): S1 missing beside S2 (uncovered)
        let s1 = try makeSample(t: t300, provider: provider, windows: [try makeS2(), try makeWeekly()])
        // Read 2 (600): No session window at all in core pool (covered by rule 4)
        let s2 = try makeSample(t: t600, provider: provider, windows: [try makeWeekly()])
        // Read 3 (900): S1 missing beside S2 (uncovered)
        let s3 = try makeSample(t: t900, provider: provider, windows: [try makeS2(), try makeWeekly()])
        // Read 4 (1200): S1, S2, W
        let s4 = try makeSample(t: t1200, provider: provider, windows: [try makeS1(), try makeS2(), try makeWeekly()])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: true)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2, s3, s4],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        let items = prov.explanations.filter {
            switch $0 {
            case .noActiveSession, .windowAbsent: return true
            default: return false
            }
        }
        XCTAssertEqual(items, [
            .windowAbsent(window: s1ID, label: "5h-1", period: .session, reason: .missing, from: t900, to: t900),
            .noActiveSession(from: t600, to: t600),
            .windowAbsent(window: s1ID, label: "5h-1", period: .session, reason: .missing, from: t300, to: t300)
        ])
    }

    // 12. testReasonChangeStartsANewItem: missing, then past reset → two .windowAbsent items.
    func testReasonChangeStartsANewItem() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)

        func makeWin(resetsAt: Date = reset) throws -> UsageWindow {
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: resetsAt)
        }

        let base = now.addingTimeInterval(-2000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)
        let t900 = base.addingTimeInterval(900)

        let s0 = try makeSample(t: t0, provider: provider, windows: [try makeWin()])
        let s1 = try makeSample(t: t300, provider: provider, windows: []) // missing
        let s2 = try makeSample(t: t600, provider: provider, windows: [try makeWin(resetsAt: t600.addingTimeInterval(-10))]) // past reset
        let s3 = try makeSample(t: t900, provider: provider, windows: [try makeWin()])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: false)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2, s3],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        let windowAbsentItems = prov.explanations.filter {
            if case .windowAbsent = $0 { return true }
            return false
        }
        XCTAssertEqual(windowAbsentItems, [
            .windowAbsent(window: winSession, label: "5h", period: .session, reason: .pastReset, from: t600, to: t600),
            .windowAbsent(window: winSession, label: "5h", period: .session, reason: .missing, from: t300, to: t300)
        ])
    }

    // 13. testUnknownProviderGetsGapFailureAndCancelledItemsOnly:
    // canChart == false → never .noActiveSession or .windowAbsent.
    // The fixture must include an observed window that then goes missing, and a read with no session window,
    // so that M9 has something to wrongly explain.
    func testUnknownProviderGetsGapFailureAndCancelledItemsOnly() throws {
        let provider = try ProviderID(validating: "unknown-corp")
        let pool = try QuotaPool(validating: "unknown.pool")
        let winID = try WindowID(validating: "unknown.session")
        let reset = now.addingTimeInterval(3600)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "session", used: try Percentage(used: 10), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-3000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t600 = base.addingTimeInterval(600)
        let t900 = base.addingTimeInterval(900)
        let t1800 = base.addingTimeInterval(1800)

        // t0: window observed
        let s0 = try makeSample(t: t0, provider: provider, windows: [try makeWin()])
        // t300: window missing and no session window
        let s1 = try makeSample(t: t300, provider: provider, windows: [])
        // t600: failure
        let s2 = try makeSample(t: t600, provider: provider, outcome: "transport")
        // t900: cancelled
        let s3 = try makeSample(t: t900, provider: provider, outcome: "cancelled")
        // t1800: failure across gap
        let s4 = try makeSample(t: t1800, provider: provider, outcome: "transport")

        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2, s3, s4],
            span: .day,
            now: now,
            registered: [],
            known: [],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        XCTAssertFalse(prov.canChart)
        for exp in prov.explanations {
            switch exp {
            case .noActiveSession, .windowAbsent, .off:
                XCTFail("Unknown provider must not produce noActiveSession, windowAbsent or off: \(exp)")
            case .noReadings, .failures, .cancelled:
                break
            }
        }
        let hasNoReadings = prov.explanations.contains { if case .noReadings = $0 { return true }; return false }
        let hasFailures = prov.explanations.contains { if case .failures = $0 { return true }; return false }
        let hasCancelled = prov.explanations.contains { if case .cancelled = $0 { return true }; return false }
        XCTAssertTrue(hasNoReadings, "Must have noReadings")
        XCTAssertTrue(hasFailures, "Must have failures")
        XCTAssertTrue(hasCancelled, "Must have cancelled")
    }

    // 14. testItemsAreNewestFirst: at least three items with distinct from times, so reversal is observable.
    func testItemsAreNewestFirst() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        let base = now.addingTimeInterval(-2000)
        let t0 = base
        let t300 = base.addingTimeInterval(300)
        let t1000 = base.addingTimeInterval(1000) // 700 s gap > 600

        let s0 = try makeSample(t: t0, provider: provider, outcome: "transport")
        let s1 = try makeSample(t: t300, provider: provider, outcome: "cancelled")
        let s2 = try makeSample(t: t1000, provider: provider, outcome: "transport")

        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        func fromDate(of exp: HistoryExplanation) -> Date {
            switch exp {
            case let .noReadings(from, _): return from
            case let .failures(_, _, from, _): return from
            case let .cancelled(_, from, _): return from
            case let .noActiveSession(from, _): return from
            case let .windowAbsent(_, _, _, _, from, _): return from
            case let .off(from, _): return from
            }
        }
        let dates = prov.explanations.map(fromDate)
        XCTAssertGreaterThanOrEqual(dates.count, 3)
        guard dates.count >= 3 else { return }
        for i in 0..<(dates.count - 1) {
            XCTAssertGreaterThanOrEqual(dates[i], dates[i + 1])
        }
        XCTAssertEqual(dates.first, t1000)
        XCTAssertEqual(dates.last, t0)
    }

    // 15. testEventsAreWholeReadsInRecordedOrder (Codex F1):
    // two reads at the same t (A: session used 20, weekly 40; B: weekly 60, no session),
    // then a failure at the same t → three events in that order, A with two values and B with one.
    func testEventsAreWholeReadsInRecordedOrder() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let sID = try WindowID(validating: "claude.5h")
        let wID = try WindowID(validating: "claude.7d")
        let reset = now.addingTimeInterval(3600)
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        let t0 = now.addingTimeInterval(-1000)
        let winSessionA = try UsageWindow(id: sID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 20), resetsAt: reset)
        let winWeeklyA = try UsageWindow(id: wID, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 40), resetsAt: reset)
        let sampleA = try makeSample(t: t0, provider: provider, windows: [winWeeklyA, winSessionA]) // note order; line order is session first

        let winWeeklyB = try UsageWindow(id: wID, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 60), resetsAt: reset)
        let sampleB = try makeSample(t: t0, provider: provider, windows: [winWeeklyB])

        let sampleC = try makeSample(t: t0, provider: provider, outcome: "transport")

        let history = UsageHistoryBuilder.build(
            samples: [sampleA, sampleB, sampleC],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: t0,
            someHistoryUnreadable: false
        )

        let prov = try XCTUnwrap(history.providers.first)
        XCTAssertEqual(prov.events.count, 3)
        guard prov.events.count == 3 else { return }

        // Event A: reading with session (used 20) and weekly (used 40) in line order
        XCTAssertEqual(prov.events[0].t, t0)
        XCTAssertEqual(prov.events[0].kind, .reading([
            try HistoryEventValue(window: sID, label: "5h", used: Percentage(used: 20)),
            try HistoryEventValue(window: wID, label: "7d", used: Percentage(used: 40))
        ]))

        // Event B: reading with weekly (used 60)
        XCTAssertEqual(prov.events[1].t, t0)
        XCTAssertEqual(prov.events[1].kind, .reading([
            try HistoryEventValue(window: wID, label: "7d", used: Percentage(used: 60))
        ]))

        // Event C: failure(outcome: "transport")
        XCTAssertEqual(prov.events[2].t, t0)
        XCTAssertEqual(prov.events[2].kind, .failure(outcome: "transport"))
    }

    // 16. testLinesAreUnchangedBySlice2:
    // rerun one slice 1 builder input from each of its rule 5 tests (live / failure / live; missing window; stale window),
    // and the inputs of slice 1.1's testReadingAtOrPastTheLastResetStartsANewSegment and testResetTimeMovingBeforeItPassesKeepsOneSegment,
    // and assert the lines equal those tests' expectations.
    func testLinesAreUnchangedBySlice2() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")
        let winWeekly = try WindowID(validating: "claude.7d")
        let reset = now.addingTimeInterval(3600)
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        // 1. live / failure / live
        let base1 = now.addingTimeInterval(-1000)
        let s1_0 = try makeSample(t: base1, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        ])
        let s1_1 = try makeSample(t: base1.addingTimeInterval(300), provider: provider, outcome: "transport")
        let s1_2 = try makeSample(t: base1.addingTimeInterval(600), provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 15), resetsAt: reset)
        ])
        let h1 = UsageHistoryBuilder.build(
            samples: [s1_0, s1_1, s1_2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        let p1 = try XCTUnwrap(h1.providers.first)
        XCTAssertEqual(p1.lines.count, 1)
        XCTAssertEqual(p1.lines[0].segments.count, 2)

        // 2. missing window
        let base2 = now.addingTimeInterval(-1000)
        let wSession2 = try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        let wWeekly2 = try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: reset)
        let s2_0 = try makeSample(t: base2, provider: provider, windows: [wSession2, wWeekly2])
        let s2_1 = try makeSample(t: base2.addingTimeInterval(300), provider: provider, windows: [wWeekly2])
        let s2_2 = try makeSample(t: base2.addingTimeInterval(600), provider: provider, windows: [wSession2, wWeekly2])
        let h2 = UsageHistoryBuilder.build(
            samples: [s2_0, s2_1, s2_2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        let p2 = try XCTUnwrap(h2.providers.first)
        let lineSession2 = try XCTUnwrap(p2.lines.first { $0.window == winSession })
        let lineWeekly2 = try XCTUnwrap(p2.lines.first { $0.window == winWeekly })
        XCTAssertEqual(lineWeekly2.segments.count, 1)
        XCTAssertEqual(lineWeekly2.segments[0].count, 3)
        XCTAssertEqual(lineSession2.segments.count, 2)
        XCTAssertEqual(lineSession2.segments[0].count, 1)
        XCTAssertEqual(lineSession2.segments[1].count, 1)

        // 3. stale window
        let base3 = now.addingTimeInterval(-1000)
        let wSession0_3 = try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: base3.addingTimeInterval(3600))
        let wWeekly0_3 = try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: base3.addingTimeInterval(86400))
        let wSessionStale_3 = try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: base3.addingTimeInterval(200))
        let wWeekly1_3 = try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: base3.addingTimeInterval(86400))
        let wSession2_3 = try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: base3.addingTimeInterval(3600))
        let wWeekly2_3 = try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: base3.addingTimeInterval(86400))
        let s3_0 = try makeSample(t: base3, provider: provider, windows: [wSession0_3, wWeekly0_3])
        let s3_1 = try makeSample(t: base3.addingTimeInterval(300), provider: provider, windows: [wSessionStale_3, wWeekly1_3])
        let s3_2 = try makeSample(t: base3.addingTimeInterval(600), provider: provider, windows: [wSession2_3, wWeekly2_3])
        let h3 = UsageHistoryBuilder.build(
            samples: [s3_0, s3_1, s3_2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        let p3 = try XCTUnwrap(h3.providers.first)
        let lineSession3 = try XCTUnwrap(p3.lines.first { $0.window == winSession })
        let lineWeekly3 = try XCTUnwrap(p3.lines.first { $0.window == winWeekly })
        XCTAssertEqual(lineWeekly3.segments.count, 1)
        XCTAssertEqual(lineWeekly3.segments[0].count, 3)
        XCTAssertEqual(lineSession3.segments.count, 2)
        XCTAssertEqual(lineSession3.segments[0].count, 1)
        XCTAssertEqual(lineSession3.segments[1].count, 1)

        // 4. slice 1.1 testReadingAtOrPastTheLastResetStartsANewSegment
        let base4 = now.addingTimeInterval(-2000)
        let firstReset = base4.addingTimeInterval(600)
        let secondReset = firstReset.addingTimeInterval(18_000)
        func makeWin4(used: Double, resetsAt: Date) throws -> UsageWindow {
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: used), resetsAt: resetsAt)
        }
        let s4_0 = try makeSample(t: base4, provider: provider, windows: [try makeWin4(used: 90, resetsAt: firstReset)])
        let s4_1 = try makeSample(t: base4.addingTimeInterval(300), provider: provider, windows: [try makeWin4(used: 99, resetsAt: firstReset)])
        for offset: TimeInterval in [0, 1] {
            let s4_2 = try makeSample(t: firstReset.addingTimeInterval(offset), provider: provider, windows: [try makeWin4(used: 1, resetsAt: secondReset)])
            let s4_3 = try makeSample(t: s4_2.t.addingTimeInterval(300), provider: provider, windows: [try makeWin4(used: 3, resetsAt: secondReset)])
            let h4 = UsageHistoryBuilder.build(
                samples: [s4_0, s4_1, s4_2, s4_3],
                span: .day,
                now: now,
                registered: [input],
                known: [input],
                recordingStartedAt: nil,
                someHistoryUnreadable: false
            )
            let line4 = try XCTUnwrap(h4.providers.first?.lines.first)
            XCTAssertEqual(line4.segments.map { $0.map(\.t) }, [[s4_0.t, s4_1.t], [s4_2.t, s4_3.t]], "offset \(offset)")
        }

        // 5. slice 1.1 testResetTimeMovingBeforeItPassesKeepsOneSegment
        let agProvider = ProviderID.antigravity
        let agPool = try QuotaPool(validating: "gemini")
        let agWinID = try WindowID(validating: "antigravity.gemini-5h")
        let base5 = now.addingTimeInterval(-2000)
        let reset5 = base5.addingTimeInterval(10_000)
        let resets5 = [reset5, reset5.addingTimeInterval(1.2), reset5.addingTimeInterval(-2_795), reset5.addingTimeInterval(2_795)]
        let samples5 = try resets5.enumerated().map { index, resetsAt in
            try makeSample(
                t: base5.addingTimeInterval(Double(index) * 300),
                provider: agProvider,
                windows: [UsageWindow(id: agWinID, pool: agPool, period: .session, displayLabel: "5h", used: try Percentage(used: Double(10 + index)), resetsAt: resetsAt)]
            )
        }
        let agInput = HistoryProviderInput(provider: agProvider, corePool: agPool, pollInterval: 300)
        let h5 = UsageHistoryBuilder.build(
            samples: samples5,
            span: .day,
            now: now,
            registered: [agInput],
            known: [agInput],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        let line5 = try XCTUnwrap(h5.providers.first?.lines.first)
        XCTAssertEqual(line5.segments.map(\.count), [4])
    }
}
