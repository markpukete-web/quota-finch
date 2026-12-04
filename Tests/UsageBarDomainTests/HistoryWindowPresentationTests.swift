import XCTest
import Foundation
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

@MainActor
final class HistoryWindowPresentationTests: XCTestCase {
    private let timeZone = TimeZone(identifier: "Australia/Brisbane")!
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = 0
        return calendar.date(from: components)!
    }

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

    // 1. testFailurePhraseForEveryToken
    func testFailurePhraseForEveryToken() {
        struct PlainError: Error {}

        let unavailabilities: [Unavailability] = [
            .providerNotRunning,
            .credentialMissing,
            .endpointNotFound,
            .authorizationNeededNotAsked,
            .providerBinaryMissing,
            .providerSpawnFailed("spawn failed"),
            .providerNotReady,
            .authorizationDeclined,
            .credentialUnreadable,
        ]

        // Exhaustive switch loops: these exist so that a new case fails to compile until it is added to the list above them.
        for u in unavailabilities {
            switch u {
            case .providerNotRunning: break
            case .credentialMissing: break
            case .endpointNotFound: break
            case .authorizationNeededNotAsked: break
            case .providerBinaryMissing: break
            case .providerSpawnFailed: break
            case .providerNotReady: break
            case .authorizationDeclined: break
            case .credentialUnreadable: break
            }
        }

        let readFailures: [ReadFailure] = unavailabilities.map { .unavailable($0) } + [
            .authenticationRequired(remedy: "Login"),
            .rateLimited(until: Date()),
            .transport("Failed"),
            .invalidPayload("Bad JSON"),
            .unsupportedPayload("Mismatch"),
        ]

        for rf in readFailures {
            switch rf {
            case .unavailable: break
            case .authenticationRequired: break
            case .rateLimited: break
            case .transport: break
            case .invalidPayload: break
            case .unsupportedPayload: break
            }
        }

        let errors: [any Error] = readFailures + [
            TimeoutError(),
            PlainError(),
            CancellationError()
        ]

        let expectedPhrasesForCodex: [String: String] = [
            "transport": "Read failed: could not reach Codex",
            "timedOut": "Read failed: Codex did not answer in time",
            "invalidPayload": "Read failed: reply not understood",
            "unsupportedPayload": "Read failed: reply not understood",
            "unknown": "Read failed: unexpected error",
            "authenticationRequired": "Sign in required",
            "rateLimited": "Rate limited",
            "unavailable:providerSpawnFailed": "Could not start",
            "unavailable:providerBinaryMissing": "CLI not found",
            "unavailable:providerNotRunning": "Not running",
            "unavailable:credentialMissing": "Credentials unavailable",
            "unavailable:endpointNotFound": "Endpoint not found",
            "unavailable:authorizationNeededNotAsked": "Authorisation needed",
            "unavailable:providerNotReady": "Not ready",
            "unavailable:authorizationDeclined": "Access denied",
            "unavailable:credentialUnreadable": "Credentials unreadable"
        ]

        var testedTokens = Set<String>()
        for err in errors {
            let token = UsageSample.outcome(for: err)
            if err is CancellationError {
                XCTAssertEqual(token, "cancelled")
                continue
            }
            guard let expected = expectedPhrasesForCodex[token] else {
                XCTFail("Generated token without expected phrase: \(token)")
                continue
            }
            testedTokens.insert(token)
            let actual = HistoryWindowPresentation.failurePhrase(outcome: token, provider: .codex, name: "Codex")
            XCTAssertEqual(actual, expected, "Failed for token \(token)")
        }

        XCTAssertEqual(testedTokens, Set(expectedPhrasesForCodex.keys))

        // Claude provider binary missing
        let claudePhrase = HistoryWindowPresentation.failurePhrase(
            outcome: "unavailable:providerBinaryMissing",
            provider: .claude,
            name: "Claude"
        )
        XCTAssertEqual(claudePhrase, "Helper or CLI not found")

        // Future token
        let futurePhrase = HistoryWindowPresentation.failurePhrase(outcome: "someFutureToken", provider: .codex, name: "Codex")
        XCTAssertEqual(futurePhrase, "Read failed")
    }

    // 2. testSharedTitlesAreWhatThePopoverShows
    func testSharedTitlesAreWhatThePopoverShows() {
        // failureTitle
        XCTAssertEqual(CoordinatorStatusItem.failureTitle(for: .transport, provider: .codex), CoordinatorStatusItem.readFailedTitle)
        XCTAssertEqual(CoordinatorStatusItem.failureTitle(for: .authenticationRequired(remedy: "x"), provider: .codex), CoordinatorStatusItem.signInRequiredTitle)
        XCTAssertEqual(CoordinatorStatusItem.failureTitle(for: .rateLimited(until: .distantFuture), provider: .codex), CoordinatorStatusItem.rateLimitedTitle)

        // failureStatusBlock
        let authBlock = CoordinatorStatusItem.failureStatusBlock(
            for: .authenticationRequired(remedy: "x"),
            provider: .codex,
            displayName: "Codex",
            claudeSource: nil,
            now: now
        )
        XCTAssertEqual(authBlock?.title, CoordinatorStatusItem.signInRequiredTitle)

        let rateBlock = CoordinatorStatusItem.failureStatusBlock(
            for: .rateLimited(until: .distantFuture),
            provider: .codex,
            displayName: "Codex",
            claudeSource: nil,
            now: now
        )
        XCTAssertEqual(rateBlock?.title, CoordinatorStatusItem.rateLimitedTitle)

        let failedBlock = CoordinatorStatusItem.failureStatusBlock(
            for: .failed("x"),
            provider: .codex,
            displayName: "Codex",
            claudeSource: nil,
            now: now
        )
        XCTAssertEqual(failedBlock?.title, CoordinatorStatusItem.readFailedTitle)

        let spawnBlock = CoordinatorStatusItem.failureStatusBlock(
            for: .unavailable(.providerSpawnFailed("detail")),
            provider: .codex,
            displayName: "Codex",
            claudeSource: nil,
            now: now
        )
        XCTAssertEqual(spawnBlock?.title, CoordinatorStatusItem.couldNotStartTitle)

        // unavailabilityNoticeTitle
        XCTAssertEqual(CoordinatorStatusItem.unavailabilityNoticeTitle(.providerSpawnFailed("detail")), CoordinatorStatusItem.couldNotStartTitle)
    }

    // 3. testClaudeBinaryMissingNeverClaimsASource
    func testClaudeBinaryMissingNeverClaimsASource() {
        let phrase = HistoryWindowPresentation.failurePhrase(
            outcome: "unavailable:providerBinaryMissing",
            provider: .claude,
            name: "Claude"
        )
        XCTAssertEqual(phrase, HistoryWindowPresentation.claudeBinaryMissingInHistory)
        XCTAssertEqual(phrase, "Helper or CLI not found")
    }

    // 4. testExplanationTextForEachKind
    func testExplanationTextForEachKind() throws {
        let winID = try WindowID(validating: "claude.5h")

        // 2024-01-02 is a Tuesday in Brisbane
        let tue0900 = makeDate(year: 2024, month: 1, day: 2, hour: 9, minute: 0)
        let tue1120 = makeDate(year: 2024, month: 1, day: 2, hour: 11, minute: 20)
        let mon2310 = makeDate(year: 2024, month: 1, day: 1, hour: 23, minute: 10)
        let tue0740 = makeDate(year: 2024, month: 1, day: 2, hour: 7, minute: 40)
        let tue1405 = makeDate(year: 2024, month: 1, day: 2, hour: 14, minute: 5)
        let tue1435 = makeDate(year: 2024, month: 1, day: 2, hour: 14, minute: 35)

        // Same-day range
        let expSameDay = HistoryExplanation.noReadings(from: tue0900, until: tue1120)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expSameDay, provider: .codex, name: "Codex", span: .day, timeZone: timeZone),
            "No readings Tue 09:00 – 11:20"
        )

        // Cross-day range
        let expCrossDay = HistoryExplanation.noReadings(from: mon2310, until: tue0740)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expCrossDay, provider: .codex, name: "Codex", span: .day, timeZone: timeZone),
            "No readings Mon 23:10 – Tue 07:40"
        )

        // Since form
        let expSince = HistoryExplanation.noReadings(from: tue0900, until: nil)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expSince, provider: .codex, name: "Codex", span: .day, timeZone: timeZone),
            "No readings since Tue 09:00"
        )

        // Single failure
        let expSingleFailure = HistoryExplanation.failures(outcome: "transport", count: 1, from: tue1405, to: tue1405)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expSingleFailure, provider: .codex, name: "Codex", span: .day, timeZone: timeZone),
            "Read failed: could not reach Codex — Tue 14:05"
        )

        // Failure run
        let expFailureRun = HistoryExplanation.failures(outcome: "transport", count: 4, from: tue1405, to: tue1435)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expFailureRun, provider: .codex, name: "Codex", span: .day, timeZone: timeZone),
            "Read failed: could not reach Codex — 4 reads, Tue 14:05 – 14:35"
        )

        // Single cancelled
        let expSingleCancel = HistoryExplanation.cancelled(count: 1, from: tue1405, to: tue1405)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expSingleCancel, provider: .codex, name: "Codex", span: .day, timeZone: timeZone),
            "Read cancelled — Tue 14:05"
        )

        // Cancelled run
        let expCancelRun = HistoryExplanation.cancelled(count: 3, from: tue1405, to: tue1435)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expCancelRun, provider: .codex, name: "Codex", span: .day, timeZone: timeZone),
            "Read cancelled — 3 reads, Tue 14:05 – 14:35"
        )

        // No active session
        let expNoActive = HistoryExplanation.noActiveSession(from: tue0900, to: tue1120)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expNoActive, provider: .claude, name: "Claude", span: .day, timeZone: timeZone),
            "No active session — Tue 09:00 – 11:20"
        )

        // Window absent: missing
        let expMissing = HistoryExplanation.windowAbsent(window: winID, label: "5h", period: .session, reason: .missing, from: tue0900, to: tue1120)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expMissing, provider: .claude, name: "Claude", span: .day, timeZone: timeZone),
            "5h not reported — Tue 09:00 – 11:20"
        )

        // Window absent: pastReset
        let expPastReset = HistoryExplanation.windowAbsent(window: winID, label: "5h", period: .session, reason: .pastReset, from: tue0900, to: tue1120)
        XCTAssertEqual(
            HistoryWindowPresentation.explanationText(expPastReset, provider: .claude, name: "Claude", span: .day, timeZone: timeZone),
            "5h resetting — Tue 09:00 – 11:20"
        )
    }

    // 5. testReadoutNearestTieAndLatest (focus 4)
    func testReadoutNearestTieAndLatest() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(86400)

        let base = now.addingTimeInterval(-2000)
        let s0 = try makeSample(t: base, provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        ])
        let s1 = try makeSample(t: base.addingTimeInterval(600), provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 20), resetsAt: reset)
        ])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [s0, s1],
            span: .day,
            now: now,
            registered: [input],
            known: [input],
            recordingStartedAt: base,
            someHistoryUnreadable: false
        )
        let prov = try XCTUnwrap(history.providers.first)

        // Hover at 290 -> 0s reading
        let event290 = HistoryWindowPresentation.readoutEvent(for: prov, hover: base.addingTimeInterval(290))
        XCTAssertEqual(event290?.t, base)

        // Hover at 300 -> 600s reading (tie goes to later)
        let event300 = HistoryWindowPresentation.readoutEvent(for: prov, hover: base.addingTimeInterval(300))
        XCTAssertEqual(event300?.t, base.addingTimeInterval(600))

        // Hover nil -> 600s reading (latest)
        let eventNil = HistoryWindowPresentation.readoutEvent(for: prov, hover: nil)
        XCTAssertEqual(eventNil?.t, base.addingTimeInterval(600))
    }

    // 6. testReadoutNeverMixesEqualTimeReads (Codex F1; focus 4)
    func testReadoutNeverMixesEqualTimeReads() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")
        let winWeekly = try WindowID(validating: "claude.7d")
        let t = makeDate(year: 2024, month: 1, day: 2, hour: 14, minute: 0) // Tue 14:00
        let reset = t.addingTimeInterval(86400)

        // Read A: session used 20, weekly used 40
        let sA = try makeSample(t: t, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 20), resetsAt: reset),
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 40), resetsAt: reset)
        ])
        // Read B: weekly used 60, no session
        let sB = try makeSample(t: t, provider: provider, windows: [
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 60), resetsAt: reset)
        ])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [sA, sB],
            span: .day,
            now: t.addingTimeInterval(300),
            registered: [input],
            known: [input],
            recordingStartedAt: t,
            someHistoryUnreadable: false
        )
        let prov = try XCTUnwrap(history.providers.first)

        let readout = HistoryWindowPresentation.readout(for: prov, name: "Claude", span: .day, hover: t, timeZone: timeZone)
        XCTAssertEqual(readout, "Tue 14:00 · 7d 40% left")
    }

    // 7. testReadoutPicksTheLastEventAtATime (Codex F1)
    func testReadoutPicksTheLastEventAtATime() throws {
        let provider = ProviderID.codex
        let pool = try QuotaPool(validating: "codex.primary")
        let winID = try WindowID(validating: "codex.requests")
        let reset = now.addingTimeInterval(86400)
        let t = now.addingTimeInterval(-1000)

        let liveSample = try makeSample(t: t, provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 10), resetsAt: reset)
        ])
        let transportSample = try makeSample(t: t, provider: provider, outcome: "transport")
        let timedOutSample = try makeSample(t: t, provider: provider, outcome: "timedOut")

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)

        // Case 1: live then transport -> failure event
        let h1 = UsageHistoryBuilder.build(samples: [liveSample, transportSample], span: .day, now: now, registered: [input], known: [input], recordingStartedAt: t, someHistoryUnreadable: false)
        let p1 = try XCTUnwrap(h1.providers.first)
        let e1 = HistoryWindowPresentation.readoutEvent(for: p1, hover: t)
        XCTAssertEqual(e1?.kind, .failure(outcome: "transport"))

        // Case 2: transport then live -> reading event
        let h2 = UsageHistoryBuilder.build(samples: [transportSample, liveSample], span: .day, now: now, registered: [input], known: [input], recordingStartedAt: t, someHistoryUnreadable: false)
        let p2 = try XCTUnwrap(h2.providers.first)
        let e2 = HistoryWindowPresentation.readoutEvent(for: p2, hover: t)
        if case .reading = e2?.kind {
            // expected reading
        } else {
            XCTFail("Expected reading, got \(String(describing: e2?.kind))")
        }

        // Case 3: transport then timedOut -> timedOut failure event
        let h3 = UsageHistoryBuilder.build(samples: [transportSample, timedOutSample], span: .day, now: now, registered: [input], known: [input], recordingStartedAt: t, someHistoryUnreadable: false)
        let p3 = try XCTUnwrap(h3.providers.first)
        let e3 = HistoryWindowPresentation.readoutEvent(for: p3, hover: t)
        XCTAssertEqual(e3?.kind, .failure(outcome: "timedOut"))
    }

    // 8. testReadoutOverAFailureAndACancel
    func testReadoutOverAFailureAndACancel() throws {
        let provider = ProviderID.codex
        let pool = try QuotaPool(validating: "codex.primary")

        let t1410 = makeDate(year: 2024, month: 1, day: 2, hour: 14, minute: 10)
        let t1415 = makeDate(year: 2024, month: 1, day: 2, hour: 14, minute: 15)

        let sFail = try makeSample(t: t1410, provider: provider, outcome: "transport")
        let sCancel = try makeSample(t: t1415, provider: provider, outcome: "cancelled")

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [sFail, sCancel],
            span: .day,
            now: t1415.addingTimeInterval(300),
            registered: [input],
            known: [input],
            recordingStartedAt: t1410,
            someHistoryUnreadable: false
        )
        let prov = try XCTUnwrap(history.providers.first)

        let rFail = HistoryWindowPresentation.readout(for: prov, name: "Codex", span: .day, hover: t1410, timeZone: timeZone)
        XCTAssertEqual(rFail, "Tue 14:10 · Read failed: could not reach Codex")

        let rCancel = HistoryWindowPresentation.readout(for: prov, name: "Codex", span: .day, hover: t1415, timeZone: timeZone)
        XCTAssertEqual(rCancel, "Tue 14:15 · Read cancelled")
    }

    // 9. testReadoutFormatsThroughTheQuotaFormatter
    func testReadoutFormatsThroughTheQuotaFormatter() throws {
        let provider = ProviderID.codex
        let pool = try QuotaPool(validating: "codex.primary")
        let winID = try WindowID(validating: "codex.requests")
        let t = makeDate(year: 2024, month: 1, day: 2, hour: 10, minute: 0)
        let reset = t.addingTimeInterval(86400)

        // 59.99 used -> formatRemainingPercentage gives ">40% left"
        let sample = try makeSample(t: t, provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 59.99), resetsAt: reset)
        ])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let history = UsageHistoryBuilder.build(
            samples: [sample],
            span: .day,
            now: t.addingTimeInterval(300),
            registered: [input],
            known: [input],
            recordingStartedAt: t,
            someHistoryUnreadable: false
        )
        let prov = try XCTUnwrap(history.providers.first)

        let readout = HistoryWindowPresentation.readout(for: prov, name: "Codex", span: .day, hover: t, timeZone: timeZone)
        XCTAssertTrue(readout.contains(">40% left"), "Readout was \(readout)")
    }

    // 10. testReadoutWhenThereIsNothing
    func testReadoutWhenThereIsNothing() throws {
        let zeta = try ProviderID(validating: "zeta")
        let provUnknown = ProviderHistory(
            provider: zeta,
            isRegistered: false,
            canChart: false,
            lines: [],
            failures: [],
            explanations: [],
            events: []
        )
        XCTAssertFalse(provUnknown.canChart)
        let rUnknown = HistoryWindowPresentation.readout(for: provUnknown, name: "Zeta", span: .day, hover: nil, timeZone: timeZone)
        XCTAssertEqual(rUnknown, "This version of Quota Finch cannot chart this provider.")

        let inputKnown = HistoryProviderInput(provider: .claude, corePool: try QuotaPool(validating: "claude.subscription"), pollInterval: 300)
        let hKnown = UsageHistoryBuilder.build(
            samples: [],
            span: .day,
            now: now,
            registered: [inputKnown],
            known: [inputKnown],
            recordingStartedAt: nil,
            someHistoryUnreadable: false
        )
        let provKnown = try XCTUnwrap(hKnown.providers.first)
        XCTAssertTrue(provKnown.canChart)
        let rKnown = HistoryWindowPresentation.readout(for: provKnown, name: "Claude", span: .day, hover: nil, timeZone: timeZone)
        XCTAssertEqual(rKnown, "No readings in the last 24 hours")
    }

    // 11. testEmptyListNeverClaimsCompleteness (Codex F5)
    func testEmptyListNeverClaimsCompleteness() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winID = try WindowID(validating: "claude.5h")
        let reset = now.addingTimeInterval(86400)

        let log = FileUsageSampleLog(directory: tmp)
        let t0 = now.addingTimeInterval(-600)
        let t1 = now

        let s0 = try makeSample(t: t0, provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: reset)
        ])
        let s1 = try makeSample(t: t1, provider: provider, windows: [
            try UsageWindow(id: winID, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 20), resetsAt: reset)
        ])

        try log.append(s0)
        // Corrupt line between them
        let dayString = FileUsageSampleLog.dayFormatter.string(from: t0)
        let fileURL = tmp.appendingPathComponent("samples-\(dayString).jsonl")
        let handle = try FileHandle(forWritingTo: fileURL)
        handle.seekToEndOfFile()
        handle.write(Data("{\"invalid\": json}\n".utf8))
        handle.closeFile()
        try log.append(s1)

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300)
        let reader = FileUsageHistoryReader(directory: tmp)
        let readResult = reader.read(span: .day, now: now)
        let state = UsageHistoryBuilder.state(
            read: readResult,
            span: .day,
            now: now,
            registered: [input],
            known: [input]
        )
        guard case let .loaded(history) = state else {
            XCTFail("Expected .loaded")
            return
        }

        let prov = try XCTUnwrap(history.providers.first)
        XCTAssertTrue(history.someHistoryUnreadable)
        XCTAssertEqual(
            HistoryWindowPresentation.emptyExplanationsText(for: history, provider: prov),
            "No gaps or failures in the history that could be read"
        )

        // Recording began inside span
        let hSinceRecording = UsageHistory(
            span: .day,
            start: now.addingTimeInterval(-86400),
            end: now,
            providers: [prov],
            recordingStartedAt: now.addingTimeInterval(-3600),
            someHistoryUnreadable: false
        )
        XCTAssertEqual(
            HistoryWindowPresentation.emptyExplanationsText(for: hSinceRecording, provider: prov),
            "No gaps or failures since recording began"
        )

        // Plain span phrase
        let hPlain = UsageHistory(
            span: .day,
            start: now.addingTimeInterval(-86400),
            end: now,
            providers: [prov],
            recordingStartedAt: now.addingTimeInterval(-100000),
            someHistoryUnreadable: false
        )
        XCTAssertEqual(
            HistoryWindowPresentation.emptyExplanationsText(for: hPlain, provider: prov),
            "No gaps or failures in the last 24 hours"
        )
    }

    // 12. testSidebarListsRegisteredThenRetained
    func testSidebarListsRegisteredThenRetained() {
        let provClaude = ProviderHistory(provider: .claude, isRegistered: true, canChart: true, lines: [], failures: [], explanations: [], events: [])
        let provCodex = ProviderHistory(provider: .codex, isRegistered: true, canChart: true, lines: [], failures: [], explanations: [], events: [])
        let provRetained = ProviderHistory(provider: .antigravity, isRegistered: false, canChart: true, lines: [], failures: [], explanations: [], events: [])

        let h = UsageHistory(span: .day, start: now.addingTimeInterval(-86400), end: now, providers: [provClaude, provCodex, provRetained], recordingStartedAt: nil, someHistoryUnreadable: false)

        let loadedState = HistoryState.loaded(h)
        let sidebarLoaded = HistoryWindowPresentation.sidebar(registered: [.claude, .codex], state: loadedState)
        XCTAssertEqual(sidebarLoaded, [.claude, .codex, .antigravity])

        let loadingState = HistoryState.loading
        let sidebarLoading = HistoryWindowPresentation.sidebar(registered: [.claude, .codex], state: loadingState)
        XCTAssertEqual(sidebarLoading, [.claude, .codex])
    }

    // 13. testSelectionFallsBackToTheFirstEntry (focus 1)
    func testSelectionFallsBackToTheFirstEntry() {
        let sidebar: [ProviderID] = [.claude, .codex]

        XCTAssertEqual(HistoryWindowPresentation.effectiveSelection(.antigravity, in: sidebar), .claude)
        XCTAssertEqual(HistoryWindowPresentation.effectiveSelection(.codex, in: sidebar), .codex)
        XCTAssertEqual(HistoryWindowPresentation.effectiveSelection(nil, in: sidebar), .claude)

        XCTAssertNil(HistoryWindowPresentation.effectiveSelection(.claude, in: []))
        XCTAssertNil(HistoryWindowPresentation.effectiveSelection(nil, in: []))
    }

    // Shared setup for tests 14, 15, 16:
    // samples 300 s apart except where a test makes a gap, recordingStartedAt 60 s before the first sample,
    // and the last sample 60 s before now.
    // 14. testListFollowsTheChartAtEachSpan (window spec decision 7)
    func testListFollowsTheChartAtEachSpan() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")
        let winWeekly = try WindowID(validating: "claude.7d")
        let resetFuture = now.addingTimeInterval(86400)

        // 7 samples over ~2000s inside the last 24h:
        // t0: live (session + weekly)
        // t1: live (session + weekly, 601s later -> noReadings gap)
        // t2: transport failure (300s later)
        // t3: cancelled (300s later)
        // t4: live with weekly only (300s later -> noActiveSession)
        // t5: live with session past reset (resetsAt < t5)
        // t6: live with weekly past reset (resetsAt < t6) - 60s before now

        let t6 = now.addingTimeInterval(-60)
        let t5 = t6.addingTimeInterval(-300)
        let t4 = t5.addingTimeInterval(-300)
        let t3 = t4.addingTimeInterval(-300)
        let t2 = t3.addingTimeInterval(-300)
        let t1 = t2.addingTimeInterval(-300)
        let t0 = t1.addingTimeInterval(-601) // 601s gap between t0 and t1
        let recordingStart = t0.addingTimeInterval(-60)

        let s0 = try makeSample(t: t0, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: resetFuture),
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])
        let s1 = try makeSample(t: t1, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: resetFuture),
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])
        let s2 = try makeSample(t: t2, provider: provider, outcome: "transport")
        let s3 = try makeSample(t: t3, provider: provider, outcome: "cancelled")
        let s4 = try makeSample(t: t4, provider: provider, windows: [
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])
        let s5 = try makeSample(t: t5, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: t5.addingTimeInterval(-10)),
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])
        let s6 = try makeSample(t: t6, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: resetFuture),
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: t6.addingTimeInterval(-10))
        ])

        let samples = [s0, s1, s2, s3, s4, s5, s6]
        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: true)

        // At .day: all six kinds are present
        let hDay = UsageHistoryBuilder.build(samples: samples, span: .day, now: now, registered: [input], known: [input], recordingStartedAt: recordingStart, someHistoryUnreadable: false)
        let pDay = try XCTUnwrap(hDay.providers.first)
        let visDay = HistoryWindowPresentation.visibleExplanations(for: pDay, span: .day)
        XCTAssertEqual(visDay.count, 6)

        // At .week: session items (.noActiveSession and session windowAbsent) filtered out
        let hWeek = UsageHistoryBuilder.build(samples: samples, span: .week, now: now, registered: [input], known: [input], recordingStartedAt: recordingStart, someHistoryUnreadable: false)
        let pWeek = try XCTUnwrap(hWeek.providers.first)
        let visWeek = HistoryWindowPresentation.visibleExplanations(for: pWeek, span: .week)
        XCTAssertEqual(visWeek.count, 4)
        XCTAssertFalse(visWeek.contains { if case .noActiveSession = $0 { return true }; return false })
        XCTAssertFalse(visWeek.contains { if case let .windowAbsent(_, _, period, _, _, _) = $0, period == .session { return true }; return false })
        XCTAssertTrue(visWeek.contains { if case .noReadings = $0 { return true }; return false })
        XCTAssertTrue(visWeek.contains { if case .failures = $0 { return true }; return false })
        XCTAssertTrue(visWeek.contains { if case .cancelled = $0 { return true }; return false })
        XCTAssertTrue(visWeek.contains { if case let .windowAbsent(_, _, period, _, _, _) = $0, period == .weekly { return true }; return false })

        // At .month: same 4 items
        let hMonth = UsageHistoryBuilder.build(samples: samples, span: .month, now: now, registered: [input], known: [input], recordingStartedAt: recordingStart, someHistoryUnreadable: false)
        let pMonth = try XCTUnwrap(hMonth.providers.first)
        let visMonth = HistoryWindowPresentation.visibleExplanations(for: pMonth, span: .month)
        XCTAssertEqual(visMonth, visWeek)
    }

    // 15. testHidingDependsOnTheSpanNotOnTheLines (focus 6; Codex consult, Q2)
    func testHidingDependsOnTheSpanNotOnTheLines() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winWeekly = try WindowID(validating: "claude.7d")
        let resetFuture = now.addingTimeInterval(86400)

        let t1 = now.addingTimeInterval(-60)
        let t0 = t1.addingTimeInterval(-300)
        let recStart = t0.addingTimeInterval(-60)

        // Every Claude read has ONLY the weekly window
        let s0 = try makeSample(t: t0, provider: provider, windows: [
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])
        let s1 = try makeSample(t: t1, provider: provider, windows: [
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: true)

        let hWeek = UsageHistoryBuilder.build(samples: [s0, s1], span: .week, now: now, registered: [input], known: [input], recordingStartedAt: recStart, someHistoryUnreadable: false)
        let pWeek = try XCTUnwrap(hWeek.providers.first)
        let chartLines = HistoryPresentation.chartLines(for: pWeek, span: .week)
        XCTAssertFalse(chartLines.sessionHidden, "sessionHidden should be false because no session line exists")

        let visWeek = HistoryWindowPresentation.visibleExplanations(for: pWeek, span: .week)
        XCTAssertFalse(visWeek.contains { if case .noActiveSession = $0 { return true }; return false })

        let hDay = UsageHistoryBuilder.build(samples: [s0, s1], span: .day, now: now, registered: [input], known: [input], recordingStartedAt: recStart, someHistoryUnreadable: false)
        let pDay = try XCTUnwrap(hDay.providers.first)
        let visDay = HistoryWindowPresentation.visibleExplanations(for: pDay, span: .day)
        XCTAssertTrue(visDay.contains { if case .noActiveSession = $0 { return true }; return false })
    }

    // 16. testEmptyListSaysWhatItLeftOut (window spec decision 7)
    func testEmptyListSaysWhatItLeftOut() throws {
        let provider = ProviderID.claude
        let pool = try QuotaPool(validating: "claude.subscription")
        let winSession = try WindowID(validating: "claude.5h")
        let winWeekly = try WindowID(validating: "claude.7d")
        let resetFuture = now.addingTimeInterval(86400)

        let t1 = now.addingTimeInterval(-60)
        let t0 = t1.addingTimeInterval(-300)
        let recStart = t0.addingTimeInterval(-60)

        // Input 1: only weekly window (test 15 input)
        let s0 = try makeSample(t: t0, provider: provider, windows: [
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])
        let s1 = try makeSample(t: t1, provider: provider, windows: [
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])

        let input = HistoryProviderInput(provider: provider, corePool: pool, pollInterval: 300, sessionAbsentMeansInactive: true)
        let hWeek = UsageHistoryBuilder.build(samples: [s0, s1], span: .week, now: now, registered: [input], known: [input], recordingStartedAt: recStart, someHistoryUnreadable: false)
        let pWeek = try XCTUnwrap(hWeek.providers.first)

        XCTAssertEqual(
            HistoryWindowPresentation.emptyExplanationsText(for: hWeek, provider: pWeek),
            "No gaps or failures since recording began. 5-hour detail is shown for 24 hours."
        )

        // At .day its .noActiveSession item is listed
        let hDay = UsageHistoryBuilder.build(samples: [s0, s1], span: .day, now: now, registered: [input], known: [input], recordingStartedAt: recStart, someHistoryUnreadable: false)
        let pDay = try XCTUnwrap(hDay.providers.first)
        XCTAssertFalse(HistoryWindowPresentation.visibleExplanations(for: pDay, span: .day).isEmpty)

        // Input 2: both session and weekly drawable in every read (nothing left out)
        let sBoth0 = try makeSample(t: t0, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: resetFuture),
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])
        let sBoth1 = try makeSample(t: t1, provider: provider, windows: [
            try UsageWindow(id: winSession, pool: pool, period: .session, displayLabel: "5h", used: try Percentage(used: 10), resetsAt: resetFuture),
            try UsageWindow(id: winWeekly, pool: pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 20), resetsAt: resetFuture)
        ])
        let hBothWeek = UsageHistoryBuilder.build(samples: [sBoth0, sBoth1], span: .week, now: now, registered: [input], known: [input], recordingStartedAt: recStart, someHistoryUnreadable: false)
        let pBothWeek = try XCTUnwrap(hBothWeek.providers.first)
        XCTAssertEqual(
            HistoryWindowPresentation.emptyExplanationsText(for: hBothWeek, provider: pBothWeek),
            "No gaps or failures since recording began"
        )

        // Input 3: test 15 input through real reader with corrupt line in folder
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let log = FileUsageSampleLog(directory: tmp)
        try log.append(s0)
        let dayString = FileUsageSampleLog.dayFormatter.string(from: t0)
        let fileURL = tmp.appendingPathComponent("samples-\(dayString).jsonl")
        let handle = try FileHandle(forWritingTo: fileURL)
        handle.seekToEndOfFile()
        handle.write(Data("corrupt line\n".utf8))
        handle.closeFile()
        try log.append(s1)

        let reader = FileUsageHistoryReader(directory: tmp)
        let readResult = reader.read(span: .week, now: now)
        let state = UsageHistoryBuilder.state(
            read: readResult,
            span: .week,
            now: now,
            registered: [input],
            known: [input]
        )
        guard case let .loaded(hCorruptWeek) = state else {
            XCTFail("Expected .loaded")
            return
        }
        let pCorruptWeek = try XCTUnwrap(hCorruptWeek.providers.first)
        XCTAssertTrue(hCorruptWeek.someHistoryUnreadable)
        XCTAssertEqual(
            HistoryWindowPresentation.emptyExplanationsText(for: hCorruptWeek, provider: pCorruptWeek),
            "No gaps or failures in the history that could be read. 5-hour detail is shown for 24 hours."
        )
    }

    // 17. testSessionPeriodsShowOnlyAtADay
    func testSessionPeriodsShowOnlyAtADay() {
        XCTAssertTrue(HistoryPresentation.showsSessionPeriods(at: .day))
        XCTAssertFalse(HistoryPresentation.showsSessionPeriods(at: .week))
        XCTAssertFalse(HistoryPresentation.showsSessionPeriods(at: .month))
    }

    // 18. D2: At 7d, a same-day failure run: "… — 3 reads, Sun 31 Aug 04:55 – 17:00"
    func testDatesBeyond24HoursSameDayAt7d() {
        let aug31_0455 = makeDate(year: 2025, month: 8, day: 31, hour: 4, minute: 55)
        let aug31_1700 = makeDate(year: 2025, month: 8, day: 31, hour: 17, minute: 0)
        let exp = HistoryExplanation.failures(outcome: "transport", count: 3, from: aug31_0455, to: aug31_1700)
        let actual = HistoryWindowPresentation.explanationText(exp, provider: .codex, name: "Codex", span: .week, timeZone: timeZone)
        XCTAssertEqual(actual, "Read failed: could not reach Codex — 3 reads, Sun 31 Aug 04:55 – 17:00")
    }

    // 19. D2: At 7d, a range across midnight: date at both ends
    func testDatesBeyond24HoursRangeAcrossMidnightAt7d() {
        let sep01_2210 = makeDate(year: 2025, month: 9, day: 1, hour: 22, minute: 10)
        let sep02_0640 = makeDate(year: 2025, month: 9, day: 2, hour: 6, minute: 40)
        let exp = HistoryExplanation.noReadings(from: sep01_2210, until: sep02_0640)
        let actual = HistoryWindowPresentation.explanationText(exp, provider: .codex, name: "Codex", span: .week, timeZone: timeZone)
        XCTAssertEqual(actual, "No readings Mon 1 Sep 22:10 – Tue 2 Sep 06:40")
    }

    // 20. D2: At 30d, a range across a month end (31 Aug to 1 Sep): date at both ends
    func testDatesBeyond24HoursRangeAcrossMonthEndAt30d() {
        let aug31_2210 = makeDate(year: 2025, month: 8, day: 31, hour: 22, minute: 10)
        let sep01_0640 = makeDate(year: 2025, month: 9, day: 1, hour: 6, minute: 40)
        let exp = HistoryExplanation.noReadings(from: aug31_2210, until: sep01_0640)
        let actual = HistoryWindowPresentation.explanationText(exp, provider: .codex, name: "Codex", span: .month, timeZone: timeZone)
        XCTAssertEqual(actual, "No readings Sun 31 Aug 22:10 – Mon 1 Sep 06:40")
    }

    // 21. D2: At 7d, a single event and an open gap: one dated timestamp each
    func testDatesBeyond24HoursSingleEventAndOpenGapAt7d() {
        let aug31_0455 = makeDate(year: 2025, month: 8, day: 31, hour: 4, minute: 55)

        let singleFailure = HistoryExplanation.failures(outcome: "transport", count: 1, from: aug31_0455, to: aug31_0455)
        let failureText = HistoryWindowPresentation.explanationText(singleFailure, provider: .codex, name: "Codex", span: .week, timeZone: timeZone)
        XCTAssertEqual(failureText, "Read failed: could not reach Codex — Sun 31 Aug 04:55")

        let singleCancel = HistoryExplanation.cancelled(count: 1, from: aug31_0455, to: aug31_0455)
        let cancelText = HistoryWindowPresentation.explanationText(singleCancel, provider: .codex, name: "Codex", span: .week, timeZone: timeZone)
        XCTAssertEqual(cancelText, "Read cancelled — Sun 31 Aug 04:55")

        let openGap = HistoryExplanation.noReadings(from: aug31_0455, until: nil)
        let gapText = HistoryWindowPresentation.explanationText(openGap, provider: .codex, name: "Codex", span: .week, timeZone: timeZone)
        XCTAssertEqual(gapText, "No readings since Sun 31 Aug 04:55")
    }

    // 22. D2: The readout at 7d and at 30d: one dated timestamp
    func testDatesBeyond24HoursReadoutAt7dAnd30d() {
        let aug31_0455 = makeDate(year: 2025, month: 8, day: 31, hour: 4, minute: 55)
        let event = HistoryEvent(t: aug31_0455, kind: .failure(outcome: "transport"))
        let provider = ProviderHistory(
            provider: .codex,
            isRegistered: true,
            canChart: true,
            lines: [],
            failures: [],
            events: [event]
        )

        let readout7d = HistoryWindowPresentation.readout(for: provider, name: "Codex", span: .week, hover: nil, timeZone: timeZone)
        XCTAssertEqual(readout7d, "Sun 31 Aug 04:55 · Read failed: could not reach Codex")

        let readout30d = HistoryWindowPresentation.readout(for: provider, name: "Codex", span: .month, hover: nil, timeZone: timeZone)
        XCTAssertEqual(readout30d, "Sun 31 Aug 04:55 · Read failed: could not reach Codex")
    }

    // 23. D2: 24h unchanged: the same three range shapes and a readout at .day give exactly today's strings
    func testDatesBeyond24Hours24hUnchanged() {
        let aug31_0455 = makeDate(year: 2025, month: 8, day: 31, hour: 4, minute: 55)
        let aug31_1700 = makeDate(year: 2025, month: 8, day: 31, hour: 17, minute: 0)
        let aug31_2210 = makeDate(year: 2025, month: 8, day: 31, hour: 22, minute: 10)
        let sep01_0640 = makeDate(year: 2025, month: 9, day: 1, hour: 6, minute: 40)
        let sep02_0640 = makeDate(year: 2025, month: 9, day: 2, hour: 6, minute: 40)

        // Same-day range at .day: "Sun 04:55 – 17:00"
        let sameDay = HistoryExplanation.failures(outcome: "transport", count: 3, from: aug31_0455, to: aug31_1700)
        let sameDayText = HistoryWindowPresentation.explanationText(sameDay, provider: .codex, name: "Codex", span: .day, timeZone: timeZone)
        XCTAssertEqual(sameDayText, "Read failed: could not reach Codex — 3 reads, Sun 04:55 – 17:00")

        // Range across midnight at .day: "Mon 22:10 – Tue 06:40"
        let sep01_2210 = makeDate(year: 2025, month: 9, day: 1, hour: 22, minute: 10)
        let crossMidnight = HistoryExplanation.noReadings(from: sep01_2210, until: sep02_0640)
        let crossMidnightText = HistoryWindowPresentation.explanationText(crossMidnight, provider: .codex, name: "Codex", span: .day, timeZone: timeZone)
        XCTAssertEqual(crossMidnightText, "No readings Mon 22:10 – Tue 06:40")

        // Range across month end at .day: "Sun 22:10 – Mon 06:40"
        let crossMonth = HistoryExplanation.noReadings(from: aug31_2210, until: sep01_0640)
        let crossMonthText = HistoryWindowPresentation.explanationText(crossMonth, provider: .codex, name: "Codex", span: .day, timeZone: timeZone)
        XCTAssertEqual(crossMonthText, "No readings Sun 22:10 – Mon 06:40")

        // Readout at .day: "Sun 04:55 · Read failed: could not reach Codex"
        let event = HistoryEvent(t: aug31_0455, kind: .failure(outcome: "transport"))
        let provider = ProviderHistory(
            provider: .codex,
            isRegistered: true,
            canChart: true,
            lines: [],
            failures: [],
            events: [event]
        )
        let readoutDay = HistoryWindowPresentation.readout(for: provider, name: "Codex", span: .day, hover: nil, timeZone: timeZone)
        XCTAssertEqual(readoutDay, "Sun 04:55 · Read failed: could not reach Codex")
    }

    // 24. D2: The zone is honoured for the new format: differing between Australia/Brisbane and UTC
    func testDatesBeyond24HoursHonoursTimeZone() {
        // 2025-08-31 18:00:00 UTC = 2025-09-01 04:00:00 in Australia/Brisbane (UTC+10)
        let utcZone = TimeZone(identifier: "UTC")!
        let brisbaneZone = TimeZone(identifier: "Australia/Brisbane")!

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utcZone
        var components = DateComponents()
        components.year = 2025
        components.month = 8
        components.day = 31
        components.hour = 18
        components.minute = 0
        components.second = 0
        let date = calendar.date(from: components)!

        let exp = HistoryExplanation.noReadings(from: date, until: nil)

        let utcText = HistoryWindowPresentation.explanationText(exp, provider: .codex, name: "Codex", span: .week, timeZone: utcZone)
        XCTAssertEqual(utcText, "No readings since Sun 31 Aug 18:00")

        let brisbaneText = HistoryWindowPresentation.explanationText(exp, provider: .codex, name: "Codex", span: .week, timeZone: brisbaneZone)
        XCTAssertEqual(brisbaneText, "No readings since Mon 1 Sep 04:00")
    }

    func testWindowTitleNamesTheProvider() {
        XCTAssertEqual(HistoryWindowPresentation.windowTitle(providerName: "Claude"), "History — Claude")
        XCTAssertEqual(HistoryWindowPresentation.windowTitle(providerName: nil), "History")
    }
}
