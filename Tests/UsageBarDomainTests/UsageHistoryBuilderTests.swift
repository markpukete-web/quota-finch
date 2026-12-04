import XCTest
@testable import UsageBarDomain

final class UsageHistoryBuilderTests: XCTestCase {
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

    // 1. testGapSplitsOnlyBeyondTwicePollInterval
    func testGapSplitsOnlyBeyondTwicePollInterval() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-2000)
        let s0 = try makeSample(t: base, provider: provider, windows: [try makeWin()])
        let s1 = try makeSample(t: base.addingTimeInterval(300), provider: provider, windows: [try makeWin()])
        let s2 = try makeSample(t: base.addingTimeInterval(900), provider: provider, windows: [try makeWin()])
        let s3 = try makeSample(t: base.addingTimeInterval(1501), provider: provider, windows: [try makeWin()])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2, s3],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let lines = history.providers.first?.lines ?? []
        XCTAssertEqual(lines.count, 1)
        let segments = lines[0].segments
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].count, 3)
        XCTAssertEqual(segments[1].count, 1)
    }

    // 2. testGapThresholdFollowsEachProvidersPollInterval
    func testGapThresholdFollowsEachProvidersPollInterval() throws {
        let provider = ProviderID.antigravity
        let pool = try QuotaPool(validating: "gemini")
        let winID = try WindowID(validating: "ag.session")
        let reset = now.addingTimeInterval(3600)

        func makeWin() throws -> UsageWindow {
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        }

        let base = now.addingTimeInterval(-1000)
        let s0 = try makeSample(t: base, provider: provider, windows: [try makeWin()])
        let s1 = try makeSample(t: base.addingTimeInterval(60), provider: provider, windows: [try makeWin()])
        let s2 = try makeSample(t: base.addingTimeInterval(180), provider: provider, windows: [try makeWin()]) // 120s apart -> <= 2 * 60
        let s3 = try makeSample(t: base.addingTimeInterval(301), provider: provider, windows: [try makeWin()]) // 121s apart -> > 2 * 60

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 60)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2, s3],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let lines = history.providers.first?.lines ?? []
        XCTAssertEqual(lines.count, 1)
        let segments = lines[0].segments
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].count, 3)
        XCTAssertEqual(segments[1].count, 1)
    }

    // Slice 1.1, decision 14. A reading at or past the previous reading's reset starts a new segment, even
    // inside the gap threshold, so the chart never joins the old period's last value to the new one's first.
    func testReadingAtOrPastTheLastResetStartsANewSegment() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let base = now.addingTimeInterval(-2000)
        let firstReset = base.addingTimeInterval(600)
        let secondReset = firstReset.addingTimeInterval(18_000)

        func makeWin(used: Double, resetsAt: Date) throws -> UsageWindow {
            UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: used), resetsAt: resetsAt)
        }

        let s0 = try makeSample(t: base, provider: provider, windows: [try makeWin(used: 90, resetsAt: firstReset)])
        let s1 = try makeSample(t: base.addingTimeInterval(300), provider: provider, windows: [try makeWin(used: 99, resetsAt: firstReset)])
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        // Exactly at the old reset, and one second past it, where real polls land (Codex, slice 1.1 plan review
        // F1). Either way s2 is at most 301 s after s1, inside the gap threshold, so only the reset can split it.
        for offset: TimeInterval in [0, 1] {
            let s2 = try makeSample(t: firstReset.addingTimeInterval(offset), provider: provider, windows: [try makeWin(used: 1, resetsAt: secondReset)])
            let s3 = try makeSample(t: s2.t.addingTimeInterval(300), provider: provider, windows: [try makeWin(used: 3, resetsAt: secondReset)])

            let history = UsageHistoryBuilder.build(
                samples: [s0, s1, s2, s3],
                span: .day,
                now: now,
                registered: [input],
                known: [input],
                recordingStartedAt: nil,
                someHistoryUnreadable: false
            )

            let line = try XCTUnwrap(history.providers.first?.lines.first)
            XCTAssertEqual(line.segments.map { $0.map(\.t) }, [[s0.t, s1.t], [s2.t, s3.t]], "offset \(offset)")
        }
    }

    // Slice 1.1, decision 14. The reset time moving before it has passed is not a reset: Claude's moves about
    // 1 s on every reading, Antigravity's 5-hour one by up to 47 min (Mark's history, 28 Sep).
    func testResetTimeMovingBeforeItPassesKeepsOneSegment() throws {
        let provider = ProviderID.antigravity
        let pool = try QuotaPool(validating: "gemini")
        let winID = try WindowID(validating: "antigravity.gemini-5h")
        let base = now.addingTimeInterval(-2000)
        let reset = base.addingTimeInterval(10_000)
        let resets = [reset, reset.addingTimeInterval(1.2), reset.addingTimeInterval(-2_795), reset.addingTimeInterval(2_795)]

        let samples = try resets.enumerated().map { index, resetsAt in
            try makeSample(
                t: base.addingTimeInterval(Double(index) * 300),
                provider: provider,
                windows: [UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: Double(10 + index)), resetsAt: resetsAt)]
            )
        }

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: samples,
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let line = try XCTUnwrap(history.providers.first?.lines.first)
        XCTAssertEqual(line.segments.map(\.count), [4])
    }

    // 3. testFailedReadBreaksEveryLineAndMarks
    func testFailedReadBreaksEveryLineAndMarks() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)

        let base = now.addingTimeInterval(-1000)
        let s0 = try makeSample(t: base, provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        ])
        let s1 = try makeSample(t: base.addingTimeInterval(300), provider: provider, outcome: "transport")
        let s2 = try makeSample(t: base.addingTimeInterval(600), provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 15), resetsAt: reset)
        ])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let provHistory = try XCTUnwrap(history.providers.first)
        XCTAssertEqual(provHistory.lines.count, 1)
        XCTAssertEqual(provHistory.lines[0].segments.count, 2)
        XCTAssertEqual(provHistory.failures.count, 1)
        XCTAssertEqual(provHistory.failures[0].outcome, "transport")
        XCTAssertEqual(provHistory.failures[0].t, base.addingTimeInterval(300))
    }

    // 4. testCancelledReadBreaksEveryLineWithoutMark
    func testCancelledReadBreaksEveryLineWithoutMark() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(3600)

        let base = now.addingTimeInterval(-1000)
        let s0 = try makeSample(t: base, provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        ])
        let s1 = try makeSample(t: base.addingTimeInterval(300), provider: provider, outcome: "cancelled")
        let s2 = try makeSample(t: base.addingTimeInterval(600), provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 15), resetsAt: reset)
        ])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let provHistory = try XCTUnwrap(history.providers.first)
        XCTAssertEqual(provHistory.lines.count, 1)
        XCTAssertEqual(provHistory.lines[0].segments.count, 2)
        XCTAssertTrue(provHistory.failures.isEmpty)
    }

    // 5. testMissingWindowBreaksOnlyThatLine
    func testMissingWindowBreaksOnlyThatLine() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")
        let winWeekly = try WindowID(validating: "claude.7d")
        let reset = now.addingTimeInterval(3600)

        let wSession = try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        let wWeekly = try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: reset)

        let base = now.addingTimeInterval(-1000)
        let s0 = try makeSample(t: base, provider: provider, windows: [wSession, wWeekly])
        let s1 = try makeSample(t: base.addingTimeInterval(300), provider: provider, windows: [wWeekly]) // session missing
        let s2 = try makeSample(t: base.addingTimeInterval(600), provider: provider, windows: [wSession, wWeekly])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let provHistory = try XCTUnwrap(history.providers.first)
        let lineSession = try XCTUnwrap(provHistory.lines.first { $0.window == winSession })
        let lineWeekly = try XCTUnwrap(provHistory.lines.first { $0.window == winWeekly })

        XCTAssertEqual(lineWeekly.segments.count, 1)
        XCTAssertEqual(try XCTUnwrap(lineWeekly.segments.first).count, 3)

        XCTAssertEqual(lineSession.segments.count, 2)
        XCTAssertEqual(try XCTUnwrap(lineSession.segments.first).count, 1)
        XCTAssertEqual(try XCTUnwrap(lineSession.segments.dropFirst().first).count, 1)
    }

    // 6. testStaleWindowBreaksOnlyThatLine
    func testStaleWindowBreaksOnlyThatLine() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")
        let winWeekly = try WindowID(validating: "claude.7d")

        let base = now.addingTimeInterval(-1000)
        let wSession0 = try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: base.addingTimeInterval(3600))
        let wWeekly0 = try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: base.addingTimeInterval(86400))

        let wSessionStale = try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: base.addingTimeInterval(200)) // resetsAt < t (1200 < 1300)
        let wWeekly1 = try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: base.addingTimeInterval(86400))

        let wSession2 = try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: base.addingTimeInterval(3600))
        let wWeekly2 = try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: base.addingTimeInterval(86400))

        let s0 = try makeSample(t: base, provider: provider, windows: [wSession0, wWeekly0])
        let s1 = try makeSample(t: base.addingTimeInterval(300), provider: provider, windows: [wSessionStale, wWeekly1])
        let s2 = try makeSample(t: base.addingTimeInterval(600), provider: provider, windows: [wSession2, wWeekly2])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let provHistory = try XCTUnwrap(history.providers.first)
        let lineSession = try XCTUnwrap(provHistory.lines.first { $0.window == winSession })
        let lineWeekly = try XCTUnwrap(provHistory.lines.first { $0.window == winWeekly })

        XCTAssertEqual(lineWeekly.segments.count, 1)
        XCTAssertEqual(lineWeekly.segments[0].count, 3)

        XCTAssertEqual(lineSession.segments.count, 2)
        XCTAssertEqual(lineSession.segments[0].count, 1)
        XCTAssertEqual(lineSession.segments[1].count, 1)
    }

    // 7. testWindowAtOrPastResetIsLeftOut
    func testWindowAtOrPastResetIsLeftOut() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")

        let base = now.addingTimeInterval(-1000)
        let t0 = base
        let t1 = base.addingTimeInterval(300)
        let t2 = base.addingTimeInterval(600)

        let w0 = try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: t0) // resetsAt == t
        let w1 = try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: t1.addingTimeInterval(-1)) // resetsAt < t
        let w2 = try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: t2.addingTimeInterval(0.001)) // resetsAt > t

        let s0 = try makeSample(t: t0, provider: provider, windows: [w0])
        let s1 = try makeSample(t: t1, provider: provider, windows: [w1])
        let s2 = try makeSample(t: t2, provider: provider, windows: [w2])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let provHistory = try XCTUnwrap(history.providers.first)
        XCTAssertEqual(provHistory.lines.count, 1)
        XCTAssertEqual(provHistory.lines[0].segments.count, 1)
        XCTAssertEqual(provHistory.lines[0].segments[0].count, 1)
        XCTAssertEqual(provHistory.lines[0].segments[0][0].t, t2)
    }

    // 8. testOnlyCorePoolWindowsDrawWhenACorePoolIsDeclared
    func testOnlyCorePoolWindowsDrawWhenACorePoolIsDeclared() throws {
        let provider = ProviderID.claude
        let poolA = try QuotaPool(validating: "claude.subscription")
        let poolB = try QuotaPool(validating: "claude.extra")
        let winA = try UsageWindow(id: try WindowID(validating: "claude.5h"), pool: poolA, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: now.addingTimeInterval(3600))
        let winB = try UsageWindow(id: try WindowID(validating: "claude.extra"), pool: poolB, period: .session, displayLabel: "extra", used: try Percentage(used: 10), resetsAt: now.addingTimeInterval(3600))

        let sample = try makeSample(t: now.addingTimeInterval(-100), provider: provider, windows: [winA, winB])

        // Declared core pool: only poolA draws
        let inputWithCore = HistoryProviderInput(provider: provider, corePool: poolA, pollInterval: 300)
        let h1 = UsageHistoryBuilder.build(
            samples: [sample],
            span: .day,
            now: now,
            registered: [inputWithCore],
            known: [inputWithCore],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        XCTAssertEqual(h1.providers.first?.lines.count, 1)
        XCTAssertEqual(h1.providers.first?.lines[0].window.rawValue, "claude.5h")

        // corePool: nil -> both draw
        let inputNilCore = HistoryProviderInput(provider: provider, corePool: nil, pollInterval: 300)
        let h2 = UsageHistoryBuilder.build(
            samples: [sample],
            span: .day,
            now: now,
            registered: [inputNilCore],
            known: [inputNilCore],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        XCTAssertEqual(h2.providers.first?.lines.count, 2)
    }

    // 9. testEveryOutcomeTokenHasItsTreatment
    func testEveryOutcomeTokenHasItsTreatment() {
        struct PlainError: Error {}
        let errors: [any Error] = [
            TimeoutError(),
            ReadFailure.unavailable(.providerNotRunning),
            ReadFailure.unavailable(.credentialMissing),
            ReadFailure.unavailable(.endpointNotFound),
            ReadFailure.unavailable(.authorizationNeededNotAsked),
            ReadFailure.unavailable(.providerBinaryMissing),
            ReadFailure.unavailable(.providerSpawnFailed("spawn failed")),
            ReadFailure.unavailable(.providerNotReady),
            ReadFailure.unavailable(.authorizationDeclined),
            ReadFailure.unavailable(.credentialUnreadable),
            ReadFailure.authenticationRequired(remedy: "Login"),
            ReadFailure.rateLimited(until: Date()),
            ReadFailure.transport("Failed"),
            ReadFailure.invalidPayload("Bad JSON"),
            ReadFailure.unsupportedPayload("Mismatch"),
            PlainError()
        ]

        for err in errors {
            let token = UsageSample.outcome(for: err)
            XCTAssertEqual(UsageHistoryBuilder.treatment(ofOutcome: token), .failure, "Failed for \(token)")
        }

        let cancelledToken = UsageSample.outcome(for: CancellationError())
        XCTAssertEqual(UsageHistoryBuilder.treatment(ofOutcome: cancelledToken), .ignored)
        XCTAssertEqual(UsageHistoryBuilder.treatment(ofOutcome: "cancelled"), .ignored)

        XCTAssertEqual(UsageHistoryBuilder.treatment(ofOutcome: UsageSample.liveOutcome), .reading)
        XCTAssertEqual(UsageHistoryBuilder.treatment(ofOutcome: "live"), .reading)
        XCTAssertEqual(UsageHistoryBuilder.treatment(ofOutcome: "someFutureToken"), .failure)
    }

    // 10. testRegisteredProviderWithNoDataIsPresentAndEmpty
    func testRegisteredProviderWithNoDataIsPresentAndEmpty() throws {
        let input = HistoryProviderInput(provider: .claude, corePool: try QuotaPool(validating: "claude.subscription"), pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        XCTAssertEqual(history.providers.count, 1)
        let p = history.providers[0]
        XCTAssertEqual(p.provider, .claude)
        XCTAssertTrue(p.isRegistered)
        XCTAssertTrue(p.canChart)
        XCTAssertTrue(p.lines.isEmpty)
        XCTAssertTrue(p.failures.isEmpty)
        XCTAssertFalse(p.hasData)
    }

    // 11. testRetainedKnownProviderUsesItsKnownCorePool
    func testRetainedKnownProviderUsesItsKnownCorePool() throws {
        let poolGemini = try QuotaPool(validating: "gemini")
        let pool3p = try QuotaPool(validating: "3p")
        let winGemini = try UsageWindow(id: try WindowID(validating: "ag.gemini"), pool: poolGemini, period: .weekly, displayLabel: "Gemini", used: try Percentage(used: 10), resetsAt: now.addingTimeInterval(86400))
        let win3p = try UsageWindow(id: try WindowID(validating: "ag.3p"), pool: pool3p, period: .weekly, displayLabel: "3p", used: try Percentage(used: 5), resetsAt: now.addingTimeInterval(86400))

        let poolClaudeSub = try QuotaPool(validating: "claude.subscription")
        let poolClaudeFable = try QuotaPool(validating: "claude.fable")
        let winClaudeSub = try UsageWindow(id: try WindowID(validating: "claude.5h"), pool: poolClaudeSub, period: .session, displayLabel: "5h", used: try Percentage(used: 20), resetsAt: now.addingTimeInterval(3600))
        let winClaudeFable = try UsageWindow(id: try WindowID(validating: "claude.fable"), pool: poolClaudeFable, period: .session, displayLabel: "fable", used: try Percentage(used: 0), resetsAt: now.addingTimeInterval(3600))

        let sClaude = try makeSample(t: now.addingTimeInterval(-200), provider: .claude, windows: [winClaudeSub, winClaudeFable])
        let sAG = try makeSample(t: now.addingTimeInterval(-100), provider: .antigravity, windows: [winGemini, win3p])

        let regClaude = HistoryProviderInput(provider: .claude, corePool: poolClaudeSub, pollInterval: 300)
        let knownAG = HistoryProviderInput(provider: .antigravity, corePool: poolGemini, pollInterval: 60)

        // Only Claude is registered. Antigravity is unregistered but known.
        let history = UsageHistoryBuilder.build(
            samples: [sClaude, sAG],
            span: .day,
            now: now,
            registered: [regClaude],
            known: [regClaude, knownAG],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        XCTAssertEqual(history.providers.count, 2)

        let pClaude = history.providers[0]
        XCTAssertEqual(pClaude.provider, .claude)
        XCTAssertTrue(pClaude.isRegistered)
        XCTAssertTrue(pClaude.canChart)
        XCTAssertEqual(pClaude.lines.count, 1)
        XCTAssertEqual(pClaude.lines[0].window.rawValue, "claude.5h")

        let pAG = history.providers[1]
        XCTAssertEqual(pAG.provider, .antigravity)
        XCTAssertFalse(pAG.isRegistered)
        XCTAssertTrue(pAG.canChart)
        XCTAssertEqual(pAG.lines.count, 1)
        XCTAssertEqual(pAG.lines[0].window.rawValue, "ag.gemini")
    }

    // 12. testUnknownRetainedProviderKeepsItsRowAndFailuresWithoutLines
    func testUnknownRetainedProviderKeepsItsRowAndFailuresWithoutLines() throws {
        let zeta = try ProviderID(validating: "zeta")
        let pool = try QuotaPool(validating: "zeta.pool")
        let win = try UsageWindow(id: try WindowID(validating: "zeta.win"), pool: pool, period: .session, displayLabel: "Z", used: try Percentage(used: 10), resetsAt: now.addingTimeInterval(3600))

        let s0 = try makeSample(t: now.addingTimeInterval(-200), provider: zeta, windows: [win])
        let s1 = try makeSample(t: now.addingTimeInterval(-100), provider: zeta, outcome: "transport")

        let regClaude = HistoryProviderInput(provider: .claude, corePool: try QuotaPool(validating: "claude.subscription"), pollInterval: 300)

        let history = UsageHistoryBuilder.build(
            samples: [s0, s1],
            span: .day,
            now: now,
            registered: [regClaude],
            known: [regClaude],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        XCTAssertEqual(history.providers.count, 2)
        let pZeta = try XCTUnwrap(history.providers.first { $0.provider == zeta })
        XCTAssertEqual(pZeta.provider, zeta)
        XCTAssertFalse(pZeta.isRegistered)
        XCTAssertFalse(pZeta.canChart)
        XCTAssertTrue(pZeta.lines.isEmpty)
        XCTAssertEqual(pZeta.failures.count, 1)
        XCTAssertEqual(pZeta.failures[0].outcome, "transport")
    }

    // 13. testRetainedProvidersFollowRegisteredByID
    func testRetainedProvidersFollowRegisteredByID() throws {
        let alpha = try ProviderID(validating: "alpha")
        let beta = try ProviderID(validating: "beta")
        let zeta = try ProviderID(validating: "zeta")

        let pool = try QuotaPool(validating: "test.pool")
        let win = try UsageWindow(id: try WindowID(validating: "test.win"), pool: pool, period: .session, displayLabel: "W", used: try Percentage(used: 10), resetsAt: now.addingTimeInterval(3600))

        let sZeta = try makeSample(t: now.addingTimeInterval(-200), provider: zeta, windows: [win])
        let sBeta = try makeSample(t: now.addingTimeInterval(-100), provider: beta, windows: [win])

        let regAlpha = HistoryProviderInput(provider: alpha, corePool: pool, pollInterval: 300)
        let knownBeta = HistoryProviderInput(provider: beta, corePool: pool, pollInterval: 300)

        let history = UsageHistoryBuilder.build(
            samples: [sZeta, sBeta],
            span: .day,
            now: now,
            registered: [regAlpha],
            known: [regAlpha, knownBeta],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let ids = history.providers.map(\.provider)
        XCTAssertEqual(ids, [alpha, beta, zeta])
    }

    // 14. testLineStaysKeyedByWindowIDAcrossLabelChange
    func testLineStaysKeyedByWindowIDAcrossLabelChange() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.five-hour")

        let w0 = try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: now.addingTimeInterval(3600))
        let w1 = try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "Session", used: try Percentage(used: 20), resetsAt: now.addingTimeInterval(3600))

        let s0 = try makeSample(t: now.addingTimeInterval(-300), provider: provider, windows: [w0])
        let s1 = try makeSample(t: now.addingTimeInterval(-100), provider: provider, windows: [w1])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let lines = history.providers.first?.lines ?? []
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].displayLabel, "Session")
        XCTAssertEqual(lines[0].segments.count, 1)
        XCTAssertEqual(lines[0].segments[0].count, 2)
    }

    // 15. testTwoCoreWindowsOfOnePeriodGiveTwoLines
    func testTwoCoreWindowsOfOnePeriodGiveTwoLines() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winA = try UsageWindow(id: try WindowID(validating: "claude.session-a"), pool: pool, period: .session, displayLabel: "A", used: try Percentage(used: 10), resetsAt: now.addingTimeInterval(3600))
        let winB = try UsageWindow(id: try WindowID(validating: "claude.session-b"), pool: pool, period: .session, displayLabel: "B", used: try Percentage(used: 20), resetsAt: now.addingTimeInterval(3600))

        let s0 = try makeSample(t: now.addingTimeInterval(-100), provider: provider, windows: [winB, winA])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let lines = history.providers.first?.lines ?? []
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(try XCTUnwrap(lines.first).window.rawValue, "claude.session-a")
        XCTAssertEqual(try XCTUnwrap(lines.dropFirst().first).window.rawValue, "claude.session-b")
    }

    // 16. testWindowAppearingMidSpanStartsWhereItStarts
    func testWindowAppearingMidSpanStartsWhereItStarts() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winWeekly = try WindowID(validating: "claude.7d")
        let winSession = try WindowID(validating: "claude.5h")

        let t0 = now.addingTimeInterval(-4000)
        let t1 = now.addingTimeInterval(-3000)
        let t2 = now.addingTimeInterval(-2000)
        let t3 = now.addingTimeInterval(-1000)

        let wWeek = try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 30), resetsAt: now.addingTimeInterval(86400))
        let wSess = try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 15), resetsAt: now.addingTimeInterval(3600))

        let s0 = try makeSample(t: t0, provider: provider, windows: [wWeek])
        let s1 = try makeSample(t: t1, provider: provider, windows: [wWeek])
        let s2 = try makeSample(t: t2, provider: provider, windows: [wWeek, wSess])
        let s3 = try makeSample(t: t3, provider: provider, windows: [wWeek, wSess])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1, s2, s3],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let lines = history.providers.first?.lines ?? []
        let sessionLine = try XCTUnwrap(lines.first { $0.window == winSession })
        let firstPoint = try XCTUnwrap(sessionLine.segments.first?.first)
        XCTAssertEqual(firstPoint.t, t2)
        XCTAssertEqual(firstPoint.used.used, 15)
    }

    // 17. testFutureSamplesAreDroppedAndEqualTimesKept
    func testFutureSamplesAreDroppedAndEqualTimesKept() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")

        let wFuture = try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 99), resetsAt: now.addingTimeInterval(3600))
        let wEq1 = try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: now.addingTimeInterval(3600))
        let wEq2 = try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 20), resetsAt: now.addingTimeInterval(3600))
        let wPast = try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 5), resetsAt: now.addingTimeInterval(3600))

        let sFuture = try makeSample(t: now.addingTimeInterval(60), provider: provider, windows: [wFuture])
        let sEq1 = try makeSample(t: now.addingTimeInterval(-100), provider: provider, windows: [wEq1])
        let sEq2 = try makeSample(t: now.addingTimeInterval(-100), provider: provider, windows: [wEq2])
        let sPast = try makeSample(t: now.addingTimeInterval(-200), provider: provider, windows: [wPast])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [sFuture, sEq1, sEq2, sPast],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let lines = history.providers.first?.lines ?? []
        XCTAssertEqual(lines.count, 1)
        let allPoints = lines[0].segments.flatMap { $0 }
        XCTAssertEqual(allPoints.count, 3)
        XCTAssertEqual(allPoints[0].t, now.addingTimeInterval(-200))
        XCTAssertEqual(allPoints[0].used.used, 5)
        XCTAssertEqual(allPoints[1].t, now.addingTimeInterval(-100))
        XCTAssertEqual(allPoints[1].used.used, 10)
        XCTAssertEqual(allPoints[2].t, now.addingTimeInterval(-100))
        XCTAssertEqual(allPoints[2].used.used, 20)
    }

    // 18. testStateMapping
    func testStateMapping() throws {
        let input = HistoryProviderInput(provider: .claude, corePool: try QuotaPool(validating: "claude.subscription"), pollInterval: 300)
        let sample = try makeSample(t: now.addingTimeInterval(-100), provider: .claude, windows: [
            try UsageWindow(id: try WindowID(validating: "claude.5h"), pool: try QuotaPool(validating: "claude.subscription"), period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: now.addingTimeInterval(3600))
        ])

        // 1. folder .missing -> .noHistory
        let r1 = UsageHistoryRead(folder: .missing, hasRecording: false, samples: [], recordingStartedAt: nil, skippedLines: 0, unreadableFiles: 0)
        XCTAssertEqual(UsageHistoryBuilder.state(read: r1, span: .day, now: now, registered: [input], known: [input]), .noHistory)

        // 2. folder .unreadable -> .unreadable
        let r2 = UsageHistoryRead(folder: .unreadable, hasRecording: false, samples: [], recordingStartedAt: nil, skippedLines: 0, unreadableFiles: 0)
        XCTAssertEqual(UsageHistoryBuilder.state(read: r2, span: .day, now: now, registered: [input], known: [input]), .unreadable)

        // 3. .present, no samples, skippedLines + unreadableFiles > 0 -> .unreadable
        let r3a = UsageHistoryRead(folder: .present, hasRecording: false, samples: [], recordingStartedAt: nil, skippedLines: 1, unreadableFiles: 0)
        XCTAssertEqual(UsageHistoryBuilder.state(read: r3a, span: .day, now: now, registered: [input], known: [input]), .unreadable)
        let r3b = UsageHistoryRead(folder: .present, hasRecording: false, samples: [], recordingStartedAt: nil, skippedLines: 0, unreadableFiles: 1)
        XCTAssertEqual(UsageHistoryBuilder.state(read: r3b, span: .day, now: now, registered: [input], known: [input]), .unreadable)

        // 4. .present, no samples, no problems, hasRecording == false -> .noHistory
        let r4 = UsageHistoryRead(folder: .present, hasRecording: false, samples: [], recordingStartedAt: nil, skippedLines: 0, unreadableFiles: 0)
        XCTAssertEqual(UsageHistoryBuilder.state(read: r4, span: .day, now: now, registered: [input], known: [input]), .noHistory)

        // 5. .present, no samples, no problems, hasRecording == true -> .loaded (every row empty)
        let r5 = UsageHistoryRead(folder: .present, hasRecording: true, samples: [], recordingStartedAt: nil, skippedLines: 0, unreadableFiles: 0)
        guard case .loaded(let h5) = UsageHistoryBuilder.state(read: r5, span: .day, now: now, registered: [input], known: [input]) else {
            XCTFail("Expected .loaded")
            return
        }
        XCTAssertEqual(h5.providers.count, 1)
        XCTAssertFalse(h5.providers[0].hasData)

        // 6. .present, samples -> .loaded, someHistoryUnreadable based on skippedLines + unreadableFiles
        let r6a = UsageHistoryRead(folder: .present, hasRecording: true, samples: [sample], recordingStartedAt: nil, skippedLines: 0, unreadableFiles: 0)
        guard case .loaded(let h6a) = UsageHistoryBuilder.state(read: r6a, span: .day, now: now, registered: [input], known: [input]) else {
            XCTFail("Expected .loaded")
            return
        }
        XCTAssertFalse(h6a.someHistoryUnreadable)

        let r6b = UsageHistoryRead(folder: .present, hasRecording: true, samples: [sample], recordingStartedAt: nil, skippedLines: 1, unreadableFiles: 0)
        guard case .loaded(let h6b) = UsageHistoryBuilder.state(read: r6b, span: .day, now: now, registered: [input], known: [input]) else {
            XCTFail("Expected .loaded")
            return
        }
        XCTAssertTrue(h6b.someHistoryUnreadable)
    }

    // 19. testFiveRegisteredProvidersAllAppearInOrder
    func testFiveRegisteredProvidersAllAppearInOrder() throws {
        let p1 = try ProviderID(validating: "p1")
        let p2 = try ProviderID(validating: "p2")
        let p3 = try ProviderID(validating: "p3")
        let p4 = try ProviderID(validating: "p4")
        let p5 = try ProviderID(validating: "p5")

        let inputs = [p1, p2, p3, p4, p5].map { HistoryProviderInput(provider: $0, corePool: nil, pollInterval: 300) }
        let history = UsageHistoryBuilder.build(
            samples: [],
            span: .day,
            now: now,
            registered: inputs,
            known: inputs,
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        XCTAssertEqual(history.providers.map(\.provider), [p1, p2, p3, p4, p5])
    }

    // 20. testSpanDurationsTitlesAndPhrases
    func testSpanDurationsTitlesAndPhrases() {
        XCTAssertEqual(HistorySpan.day.duration, 86_400)
        XCTAssertEqual(HistorySpan.week.duration, 7 * 86_400)
        XCTAssertEqual(HistorySpan.month.duration, 30 * 86_400)

        XCTAssertEqual(HistorySpan.day.title, "24h")
        XCTAssertEqual(HistorySpan.week.title, "7d")
        XCTAssertEqual(HistorySpan.month.title, "30d")

        XCTAssertEqual(HistorySpan.day.phrase, "the last 24 hours")
        XCTAssertEqual(HistorySpan.week.phrase, "the last 7 days")
        XCTAssertEqual(HistorySpan.month.phrase, "the last 30 days")
    }

    // 21. testPointCarriesItsReadingsResetTime
    func testPointCarriesItsReadingsResetTime() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.seven-day")

        let t0 = now.addingTimeInterval(-600)
        let t1 = now.addingTimeInterval(-300)
        let r0 = now.addingTimeInterval(3 * 86_400)
        let r1 = r0.addingTimeInterval(1)

        let w0 = UsageWindow(id: winID, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 10), resetsAt: r0)
        let w1 = UsageWindow(id: winID, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 12), resetsAt: r1)
        let s0 = try makeSample(t: t0, provider: provider, windows: [w0])
        let s1 = try makeSample(t: t1, provider: provider, windows: [w1])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )

        let lines = history.providers.first?.lines ?? []
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].segments.count, 1)
        let points = lines[0].segments[0]
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(points[0].resetsAt, r0)
        XCTAssertEqual(points[1].resetsAt, r1)
    }
}
