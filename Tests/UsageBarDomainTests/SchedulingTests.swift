import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

final class SchedulingTests: XCTestCase {
    private func makeDescriptor(
        poll: TimeInterval = 300,
        floor: TimeInterval = 30
    ) throws -> ReaderDescriptor {
        try ReaderDescriptor(
            provider: .claude,
            presentation: ProviderPresentation(displayName: "Claude", compactLabel: "CL", accessibilityName: "Claude", corePool: ClaudeUsageDecoder.subscriptionPoolID),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: .free,
            pollInterval: poll,
            minimumInterval: floor
        )
    }

    func testInFlightDeniesAdmission() throws {
        let desc = try makeDescriptor()
        let now = Date(timeIntervalSince1970: 1000)
        let state = ProviderState(flight: FlightToken(id: 1))

        let decisionScheduled = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        XCTAssertEqual(decisionScheduled, .deny(.inFlight))

        let decisionUser = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        XCTAssertEqual(decisionUser, .deny(.inFlight))
    }

    func testNotBeforeDeniesBothScheduledAndUserInitiated() throws {
        let desc = try makeDescriptor()
        let now = Date(timeIntervalSince1970: 1000)
        let retryUntil = Date(timeIntervalSince1970: 1200)
        let state = ProviderState(notBefore: retryUntil)

        let decisionScheduled = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        XCTAssertEqual(decisionScheduled, .deny(.rateLimited(until: retryUntil)))

        let decisionUser = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        XCTAssertEqual(decisionUser, .deny(.rateLimited(until: retryUntil)), "User-initiated intent must never bypass provider Retry-After")
    }

    func testMinimumIntervalFloorDeniesEarlyRequest() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1010)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let state = ProviderState(lastAttempt: lastAttempt)

        let expectedFloorDeadline = Date(timeIntervalSince1970: 1030)
        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        XCTAssertEqual(decision, .deny(.minimumInterval(until: expectedFloorDeadline)))
    }

    func testAuthorisationAttemptBypassesMinimumIntervalFloor() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1010)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let state = ProviderState(
            status: .unavailable(.authorizationNeededNotAsked),
            lastAttempt: lastAttempt
        )

        // Scheduled request within 30s is denied
        let scheduledDecision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        let expectedFloorDeadline = Date(timeIntervalSince1970: 1030)
        XCTAssertEqual(scheduledDecision, .deny(.minimumInterval(until: expectedFloorDeadline)))

        // Deliberate user authorization attempt bypasses the 30s floor
        let userDecision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        XCTAssertEqual(userDecision, .allow(clearingGenericBackoff: false, resettingFailureCount: false), "User-initiated authorization attempt must bypass minimum interval floor")
    }

    func testAuthenticationRequiredBypassesMinimumIntervalFloorOnUserInitiatedRetry() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1010)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let state = ProviderState(
            status: .authenticationRequired(remedy: "Open Codex to sign in, then refresh."),
            lastAttempt: lastAttempt
        )

        // Scheduled request within 30s is denied
        let scheduledDecision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        let expectedFloorDeadline = Date(timeIntervalSince1970: 1030)
        XCTAssertEqual(scheduledDecision, .deny(.minimumInterval(until: expectedFloorDeadline)))

        // User-initiated retry after sign-in bypasses the 30s floor
        let userDecision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        XCTAssertEqual(userDecision, .allow(clearingGenericBackoff: false, resettingFailureCount: false), "User-initiated retry from authenticationRequired must bypass minimum interval floor")
    }

    func testUserRefreshUsesFiveSecondFloorDuringTransportFailure() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1006)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let failure = ProviderFailureRecord(at: lastAttempt, cause: .transport, detail: "Network offline")
        let state = ProviderState(status: .failed("Network offline"), lastAttempt: lastAttempt, lastFailure: failure)

        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        XCTAssertEqual(
            decision,
            .allow(clearingGenericBackoff: false, resettingFailureCount: false),
            "User-initiated refresh during transport failure must use 5s floor and be allowed at 6s"
        )
    }

    func testUserRefreshInsideFiveSecondsStillDeniedDuringTransportFailure() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1002)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let failure = ProviderFailureRecord(at: lastAttempt, cause: .transport, detail: "Network offline")
        let state = ProviderState(status: .failed("Network offline"), lastAttempt: lastAttempt, lastFailure: failure)

        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        let expectedFloor = lastAttempt.addingTimeInterval(5)
        XCTAssertEqual(
            decision,
            .deny(.minimumInterval(until: expectedFloor)),
            "User-initiated refresh during transport failure inside 5s must be denied until lastAttempt + 5s"
        )
    }

    func testUserRefreshInsideFloorStillDeniedWhenLive() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1006)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let state = ProviderState(status: .live, lastAttempt: lastAttempt)

        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        let expectedFloor = lastAttempt.addingTimeInterval(30)
        XCTAssertEqual(
            decision,
            .deny(.minimumInterval(until: expectedFloor)),
            "User-initiated refresh when live must remain subject to full 30s floor"
        )
    }

    func testUserRefreshInsideFloorStillDeniedForPayloadFailure() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1006)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let failure = ProviderFailureRecord(at: lastAttempt, cause: .invalidPayload, detail: "Bad JSON")
        let state = ProviderState(status: .failed("Bad JSON"), lastAttempt: lastAttempt, lastFailure: failure)

        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        let expectedFloor = lastAttempt.addingTimeInterval(30)
        XCTAssertEqual(
            decision,
            .deny(.minimumInterval(until: expectedFloor)),
            "User-initiated refresh for non-transport failure must remain subject to full 30s floor"
        )
    }

    func testAutomaticReadsInsideFloorStillDeniedDuringTransportFailure() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1006)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let failure = ProviderFailureRecord(at: lastAttempt, cause: .transport, detail: "Network offline")
        let state = ProviderState(status: .failed("Network offline"), lastAttempt: lastAttempt, lastFailure: failure)

        let scheduledDecision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        let expectedFloor = lastAttempt.addingTimeInterval(30)
        XCTAssertEqual(
            scheduledDecision,
            .deny(.minimumInterval(until: expectedFloor)),
            "Scheduled read inside 30s floor must be denied despite transport failure"
        )

        let wakeDecision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .wake, now: now)
        XCTAssertEqual(
            wakeDecision,
            .deny(.minimumInterval(until: expectedFloor)),
            "Wake read inside 30s floor must be denied despite transport failure"
        )
    }

    func testRetryAfterStillBeatsTransportRefreshFloor() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1006)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let retryUntil = Date(timeIntervalSince1970: 1060)
        let failure = ProviderFailureRecord(at: lastAttempt, cause: .transport, detail: "Network offline")
        let state = ProviderState(status: .failed("Network offline"), notBefore: retryUntil, lastAttempt: lastAttempt, lastFailure: failure)

        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        XCTAssertEqual(
            decision,
            .deny(.rateLimited(until: retryUntil)),
            "notBefore must be evaluated before floor and deny user-initiated read"
        )
    }

    func testAuthenticationRequiredDeniesSecondUserInitiatedRetryWhenBypassAlreadyConsumed() throws {
        let desc = try makeDescriptor(floor: 30)
        let lastAttempt = Date(timeIntervalSince1970: 1000)
        let now = Date(timeIntervalSince1970: 1010) // 10s later, within 30s floor

        let state = ProviderState(
            status: .authenticationRequired(remedy: "Open Codex to sign in, then refresh."),
            lastAttempt: lastAttempt,
            hasConsumedAuthRecovery: true
        )

        let userDecision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        let expectedFloorDeadline = Date(timeIntervalSince1970: 1030)
        XCTAssertEqual(userDecision, AttemptDecision.deny(.minimumInterval(until: expectedFloorDeadline)), "Second user-initiated retry when bypass already consumed must be denied by floor")
    }

    func testGenericBackoffDeniesScheduledAndAllowsUserInitiated() throws {
        let desc = try makeDescriptor()
        let now = Date(timeIntervalSince1970: 1000)
        let backoffUntil = Date(timeIntervalSince1970: 1300)
        let state = ProviderState(nextAttemptAt: backoffUntil, lastAttempt: Date(timeIntervalSince1970: 500))

        let decisionScheduled = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        XCTAssertEqual(decisionScheduled, .deny(.backoff(until: backoffUntil)))

        let decisionUser = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        XCTAssertEqual(decisionUser, .allow(clearingGenericBackoff: true, resettingFailureCount: true))
    }

    func testNormalIdleAllowsScheduledAndUserInitiated() throws {
        let desc = try makeDescriptor()
        let now = Date(timeIntervalSince1970: 1000)
        let state = ProviderState()

        let decisionScheduled = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        XCTAssertEqual(decisionScheduled, .allow(clearingGenericBackoff: false, resettingFailureCount: false))

        let decisionUser = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .userInitiated, now: now)
        XCTAssertEqual(decisionUser, .allow(clearingGenericBackoff: false, resettingFailureCount: false))
    }

    func testFailureEffects() {
        XCTAssertEqual(
            FailurePolicy.effect(for: .unavailable(.providerNotRunning)),
            .normalCadence
        )
        XCTAssertEqual(
            FailurePolicy.effect(for: .authenticationRequired(remedy: "Login")),
            .normalCadence
        )
        XCTAssertEqual(
            FailurePolicy.effect(for: .transport("Connection refused")),
            .exponentialBackoff
        )
        XCTAssertEqual(
            FailurePolicy.effect(for: .invalidPayload("Malformed JSON")),
            .exponentialBackoff
        )
        XCTAssertEqual(
            FailurePolicy.effect(for: .unsupportedPayload("Unknown version")),
            .exponentialBackoff
        )

        let until = Date(timeIntervalSince1970: 2000)
        XCTAssertEqual(
            FailurePolicy.effect(for: .rateLimited(until: until)),
            .providerDeadline(until)
        )
    }

    func testAdmissionAllowsWhenLastAttemptIsInFutureDueToClockRewind() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1000)
        // Clock jumped backwards: lastAttempt is in future (e.g. 1050)
        let lastAttempt = Date(timeIntervalSince1970: 1050)
        let state = ProviderState(lastAttempt: lastAttempt)

        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        XCTAssertEqual(decision, .allow(clearingGenericBackoff: false, resettingFailureCount: false), "Clock rewind must satisfy floor and not hold it closed forever")
    }

    /// A declined keychain dialog is a decision, not a fault. It must not earn the exponential
    /// backoff that `.transport` does — before 2026-09-02 it fell into `.transport` and a user who
    /// clicked Deny then changed their mind was put behind a growing delay for no reason.
    func testDeclinedAuthorisationKeepsNormalCadenceRatherThanBackingOff() {
        XCTAssertEqual(
            FailurePolicy.effect(for: .unavailable(.authorizationDeclined)),
            .normalCadence,
            "A declined dialog must keep normal cadence"
        )
        XCTAssertEqual(
            FailurePolicy.effect(for: .transport("anything")),
            .exponentialBackoff,
            "Guard the contrast: transport still backs off"
        )
    }

    func testExponentialBackoffCalculationsAndSaturation() {
        let now = Date(timeIntervalSince1970: 1000)
        let base: TimeInterval = 300

        let d1 = FailurePolicy.nextBackoffDeadline(baseInterval: base, consecutiveFailures: 1, now: now)
        XCTAssertEqual(d1.timeIntervalSince1970, 1300, accuracy: 1e-6)

        let d2 = FailurePolicy.nextBackoffDeadline(baseInterval: base, consecutiveFailures: 2, now: now)
        XCTAssertEqual(d2.timeIntervalSince1970, 1600, accuracy: 1e-6)

        let d3 = FailurePolicy.nextBackoffDeadline(baseInterval: base, consecutiveFailures: 3, now: now)
        XCTAssertEqual(d3.timeIntervalSince1970, 2200, accuracy: 1e-6)

        // Capped at 1800s max delay for 300s (at failures: 4 -> 300 * 8 = 2400 >= 1800 -> 1800)
        let d4 = FailurePolicy.nextBackoffDeadline(baseInterval: base, consecutiveFailures: 4, now: now)
        XCTAssertEqual(d4.timeIntervalSince1970, 2800, accuracy: 1e-6)

        // Capped for 120s (at failures: 5 -> 120 * 16 = 1920 >= 1800 -> 1800)
        let dCodex5 = FailurePolicy.nextBackoffDeadline(baseInterval: 120, consecutiveFailures: 5, now: now)
        XCTAssertEqual(dCodex5.timeIntervalSince1970, 2800, accuracy: 1e-6)

        // Capped for 60s (at failures: 6 -> 60 * 32 = 1920 >= 1800 -> 1800)
        let dAG6 = FailurePolicy.nextBackoffDeadline(baseInterval: 60, consecutiveFailures: 6, now: now)
        XCTAssertEqual(dAG6.timeIntervalSince1970, 2800, accuracy: 1e-6)

        // Failure count 32 and large failure counts do not overflow or trap
        let d32 = FailurePolicy.nextBackoffDeadline(baseInterval: base, consecutiveFailures: 32, now: now)
        XCTAssertEqual(d32.timeIntervalSince1970, 2800, accuracy: 1e-6)

        let d100 = FailurePolicy.nextBackoffDeadline(baseInterval: base, consecutiveFailures: 100, now: now)
        XCTAssertEqual(d100.timeIntervalSince1970, 2800, accuracy: 1e-6)
    }

    func testStartupTransportFailureUsesShortBoundedSchedule() {
        // Attempt 1: 5s
        let delay1 = FailurePolicy.startupTransportRetryDelay(consecutiveFailures: 1)
        XCTAssertEqual(delay1, 5.0)

        // Attempt 2: 10s
        let delay2 = FailurePolicy.startupTransportRetryDelay(consecutiveFailures: 2)
        XCTAssertEqual(delay2, 10.0)

        // Attempt 3: 20s
        let delay3 = FailurePolicy.startupTransportRetryDelay(consecutiveFailures: 3)
        XCTAssertEqual(delay3, 20.0)

        // Attempt 4+: bounded schedule exhausted -> returns nil (falls back to normal cadence/backoff)
        let delay4 = FailurePolicy.startupTransportRetryDelay(consecutiveFailures: 4)
        XCTAssertNil(delay4)
    }

    // MARK: - Wake Intent & Backoff Tests

    func testWakeIntentAdmittedThroughGenericBackoffWithoutClearingIt() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1000)
        let backoffUntil = Date(timeIntervalSince1970: 1300)
        let lastAttempt = Date(timeIntervalSince1970: 900) // 100s ago, older than 30s floor
        let state = ProviderState(nextAttemptAt: backoffUntil, lastAttempt: lastAttempt)

        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .wake, now: now)
        XCTAssertEqual(
            decision,
            .allow(clearingGenericBackoff: false, resettingFailureCount: false),
            "Wake intent must be admitted through generic backoff without clearing it or resetting failure count"
        )
    }

    func testWakeIntentDeniesWhenNotBeforeInFuture() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1000)
        let rateLimitUntil = Date(timeIntervalSince1970: 1200)
        let backoffUntil = Date(timeIntervalSince1970: 1300)
        let state = ProviderState(
            nextAttemptAt: backoffUntil,
            notBefore: rateLimitUntil,
            lastAttempt: Date(timeIntervalSince1970: 900)
        )

        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .wake, now: now)
        XCTAssertEqual(
            decision,
            .deny(.rateLimited(until: rateLimitUntil)),
            "Server Retry-After must still deny wake intent even when competing generic backoff is also present"
        )
    }

    func testWakeIntentDeniesWhenInsideMinimumIntervalFloor() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1010)
        let lastAttempt = Date(timeIntervalSince1970: 1000) // 10s ago, within 30s floor
        let backoffUntil = Date(timeIntervalSince1970: 1300)
        let state = ProviderState(nextAttemptAt: backoffUntil, lastAttempt: lastAttempt)

        let expectedFloorDeadline = Date(timeIntervalSince1970: 1030)
        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .wake, now: now)
        XCTAssertEqual(
            decision,
            .deny(.minimumInterval(until: expectedFloorDeadline)),
            "Minimum interval floor must still deny wake intent"
        )
    }

    func testWakeIntentDeniesWhenInsideCompletionFloor() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1010)
        let lastAttempt = Date(timeIntervalSince1970: 800) // 210s ago (old)
        let lastCompleted = Date(timeIntervalSince1970: 1000) // 10s ago (recent, within 30s floor)
        let backoffUntil = Date(timeIntervalSince1970: 1300)
        let state = ProviderState(
            nextAttemptAt: backoffUntil,
            lastAttempt: lastAttempt,
            lastCompleted: lastCompleted
        )

        let expectedFloorDeadline = Date(timeIntervalSince1970: 1030)
        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .wake, now: now)
        XCTAssertEqual(
            decision,
            .deny(.minimumInterval(until: expectedFloorDeadline)),
            "Wake-only completion floor must deny wake intent when lastCompleted is within floor"
        )
    }

    func testScheduledIntentDeniesWhenNextAttemptAtInFuture() throws {
        let desc = try makeDescriptor(floor: 30)
        let now = Date(timeIntervalSince1970: 1000)
        let backoffUntil = Date(timeIntervalSince1970: 1300)
        let lastAttempt = Date(timeIntervalSince1970: 900) // 100s ago, outside floor
        let state = ProviderState(nextAttemptAt: backoffUntil, lastAttempt: lastAttempt)

        let decision = AdmissionPolicy.evaluate(state: state, descriptor: desc, intent: .scheduled, now: now)
        XCTAssertEqual(
            decision,
            .deny(.backoff(until: backoffUntil)),
            "Scheduled intent must remain denied during generic backoff"
        )
    }
}
