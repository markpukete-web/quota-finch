import XCTest
@testable import UsageBarDomain

final class ProviderStateTests: XCTestCase {
    func testRoundTripBetweenStateAndPollingState() {
        let next = Date(timeIntervalSince1970: 1_000)
        let notBefore = Date(timeIntervalSince1970: 2_000)
        let last = Date(timeIntervalSince1970: 500)

        let state = ProviderState(
            lastGood: nil,
            status: .idle,
            nextAttemptAt: next,
            notBefore: notBefore,
            lastAttempt: last,
            consecutiveFailures: 3,
            flight: nil
        )

        let polling = state.pollingState(for: .claude)
        XCTAssertEqual(polling.provider, .claude)
        XCTAssertEqual(polling.nextAttemptAt, next)
        XCTAssertEqual(polling.notBefore, notBefore)
        XCTAssertEqual(polling.lastAttempt, last)
        XCTAssertEqual(polling.consecutiveFailures, 3)

        let restored = ProviderState(from: polling)
        XCTAssertEqual(restored.status, .idle)
        XCTAssertNil(restored.lastGood)
        XCTAssertNil(restored.flight)
        XCTAssertEqual(restored.nextAttemptAt, next)
        XCTAssertEqual(restored.notBefore, notBefore)
        XCTAssertEqual(restored.lastAttempt, last)
        XCTAssertEqual(restored.consecutiveFailures, 3)
    }

    func testAllNilDeadlinesRoundTrip() {
        let state = ProviderState(
            lastGood: nil,
            status: .idle,
            nextAttemptAt: nil,
            notBefore: nil,
            lastAttempt: nil,
            consecutiveFailures: 0,
            flight: nil
        )

        let polling = state.pollingState(for: .codex)
        XCTAssertNil(polling.nextAttemptAt)
        XCTAssertNil(polling.notBefore)
        XCTAssertNil(polling.lastAttempt)
        XCTAssertEqual(polling.consecutiveFailures, 0)

        let restored = ProviderState(from: polling)
        XCTAssertNil(restored.nextAttemptAt)
        XCTAssertNil(restored.notBefore)
        XCTAssertNil(restored.lastAttempt)
        XCTAssertEqual(restored.consecutiveFailures, 0)
    }

    func testLiveFlightAndStatusAreNotPersisted() {
        let token = FlightToken(id: 42)
        let state = ProviderState(
            lastGood: nil,
            status: .refreshing,
            nextAttemptAt: Date(timeIntervalSince1970: 100),
            notBefore: nil,
            lastAttempt: Date(timeIntervalSince1970: 50),
            consecutiveFailures: 1,
            flight: token
        )

        XCTAssertTrue(state.isRefreshing)

        let polling = state.pollingState(for: .antigravity)
        let restored = ProviderState(from: polling)

        XCTAssertNil(restored.flight, "Flight token must not be persisted or restored")
        XCTAssertEqual(restored.status, .idle, "Restored status must always be idle")
        XCTAssertFalse(restored.isRefreshing)
    }

    func testIntentValues() {
        XCTAssertNotEqual(Intent.scheduled, Intent.userInitiated)
        XCTAssertNotEqual(Intent.scheduled, Intent.wake)
        XCTAssertNotEqual(Intent.userInitiated, Intent.wake)
    }

    func testCurrentTransportFailurePredicate() {
        let now = Date(timeIntervalSince1970: 1_000)
        let transportRecord = ProviderFailureRecord(at: now, cause: .transport, detail: "Network offline")
        let payloadRecord = ProviderFailureRecord(at: now, cause: .invalidPayload, detail: "Malformed json")

        // 1. .failed + .transport -> true
        let s1 = ProviderState(status: .failed("fail"), lastFailure: transportRecord)
        XCTAssertTrue(s1.isCurrentTransportFailure)

        // 2. .idle + .transport record -> false
        let s2 = ProviderState(status: .idle, lastFailure: transportRecord)
        XCTAssertFalse(s2.isCurrentTransportFailure)

        // 3. .failed + .invalidPayload -> false
        let s3 = ProviderState(status: .failed("fail"), lastFailure: payloadRecord)
        XCTAssertFalse(s3.isCurrentTransportFailure)

        // 4. .live + .transport record -> false
        let s4 = ProviderState(status: .live, lastFailure: transportRecord)
        XCTAssertFalse(s4.isCurrentTransportFailure)

        // 5. .failed + nil record -> false
        let s5 = ProviderState(status: .failed("fail"), lastFailure: nil)
        XCTAssertFalse(s5.isCurrentTransportFailure)
    }
}
