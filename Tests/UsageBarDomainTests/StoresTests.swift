import XCTest
@testable import UsageBarDomain

final class StoresTests: XCTestCase {
    func testPollingStateRoundTripsThroughTheCacheCoders() throws {
        let state = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: Date(timeIntervalSince1970: 1_786_000_000.123),
            notBefore: Date(timeIntervalSince1970: 1_786_000_196),
            lastAttempt: Date(timeIntervalSince1970: 1_785_999_000.5),
            consecutiveFailures: 2
        )
        let data = try CacheCoding.encoder().encode(state)
        XCTAssertEqual(try CacheCoding.decoder().decode(ProviderPollingState.self, from: data), state)
    }

    /// The later of our backoff and the provider's Retry-After. A server's
    /// deadline can never be shortened by our arithmetic.
    func testEffectiveDeadlineTakesTheLaterOfTheTwo() {
        let ours = Date(timeIntervalSince1970: 1_000)
        let theirs = Date(timeIntervalSince1970: 2_000)
        XCTAssertEqual(ProviderPollingState(provider: .claude, nextAttemptAt: ours, notBefore: theirs).effectiveDeadline, theirs)
        XCTAssertEqual(ProviderPollingState(provider: .claude, nextAttemptAt: theirs, notBefore: ours).effectiveDeadline, theirs)
        XCTAssertNil(ProviderPollingState(provider: .claude).effectiveDeadline)
    }

    /// Every persisted value that can lock or distort scheduling, not just the
    /// two deadlines.
    func testSanitizationCoversEveryHostileValue() {
        let now = Date(timeIntervalSince1970: 1_786_000_000)
        let farFuture = now.addingTimeInterval(400 * 86_400)
        let sane = ProviderPollingState(
            provider: .claude, nextAttemptAt: farFuture, notBefore: farFuture,
            lastAttempt: farFuture, consecutiveFailures: -5
        ).sanitizedForLoad(now: now)

        XCTAssertNil(sane.nextAttemptAt, "an absurd backoff deadline must be discarded")
        XCTAssertNil(sane.notBefore, "an absurd Retry-After must be discarded")
        XCTAssertEqual(sane.lastAttempt, now, "a future lastAttempt is clamped, costing one ordinary floor delay")
        XCTAssertEqual(sane.consecutiveFailures, 0, "a negative count would break exponent arithmetic")
    }

    func testSanitizationCapsAnAbsurdFailureCount() {
        let now = Date(timeIntervalSince1970: 1_786_000_000)
        let sane = ProviderPollingState(provider: .claude, consecutiveFailures: 10_000).sanitizedForLoad(now: now)
        XCTAssertEqual(sane.consecutiveFailures, ProviderPollingState.maximumFailureCount)
    }

    func testPlausibleValuesSurviveSanitization() {
        let now = Date(timeIntervalSince1970: 1_786_000_000)
        let soon = now.addingTimeInterval(196)
        let past = now.addingTimeInterval(-60)
        let sane = ProviderPollingState(provider: .claude, notBefore: soon, lastAttempt: past,
                                        consecutiveFailures: 2).sanitizedForLoad(now: now)
        XCTAssertEqual(sane.notBefore, soon)
        XCTAssertEqual(sane.lastAttempt, past)
        XCTAssertEqual(sane.consecutiveFailures, 2)
    }

    func testInMemoryStateStoreIsolatesProviders() throws {
        let store = InMemoryProviderStateStore()
        try store.save(ProviderPollingState(provider: .claude, consecutiveFailures: 3))
        XCTAssertEqual(store.load(.claude)?.consecutiveFailures, 3)
        XCTAssertNil(store.load(.codex), "one provider's state must not answer for another")
        XCTAssertEqual(store.loadAll().count, 1)
    }

    /// Plan 3's coordinator lives in Domain and cannot import Runtime, so it must
    /// reach the snapshot cache through a domain protocol. Without this it could
    /// not persist a last-good snapshot at all.
    func testInMemorySnapshotStoreSatisfiesTheDomainProtocol() throws {
        let store: ProviderSnapshotStore = InMemoryProviderSnapshotStore()
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [], pools: []),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            readAt: Date(timeIntervalSince1970: 1_786_000_000.123)
        )
        try store.save(snapshot)
        XCTAssertEqual(store.load(.claude), snapshot)
        XCTAssertNil(store.load(.codex))
        XCTAssertEqual(store.loadAll().count, 1)
    }
}
