import XCTest
@testable import UsageBarCore

/// Model-level and test-hygiene checks from the third review.
final class ModelAndIsolationTests: XCTestCase {
    private var clock: TestClock!
    private var storage: FakeCredentialStorage!
    private var tokenTransport: FakeTransport!
    private var usageTransport: FakeTransport!
    private var safety: InMemorySafetyStateStore!
    private var authority: CredentialAuthority!

    private static let usageBody = Data("{\"five_hour\":{\"utilization\":10},\"seven_day\":{\"utilization\":20}}".utf8)

    override func setUp() {
        super.setUp()
        Log.use(InMemoryLogSink())
        clock = TestClock()
        tokenTransport = FakeTransport()
        usageTransport = FakeTransport()
        safety = InMemorySafetyStateStore()
        storage = FakeCredentialStorage(
            stored: Fixture.blob(access: "A1", refresh: "R1", expiresAt: clock.now.addingTimeInterval(3600))
        )
        authority = CredentialAuthority(storage: storage)
    }

    private func makeModel() -> UsageModel {
        let refresher = TokenRefresher(
            authority: authority,
            transport: tokenTransport,
            clock: clock,
            safety: safety,
            minimumInterval: 600,
            failureLimit: 3
        )
        let fetcher = UsageFetcher(authority: authority, refresher: refresher, transport: usageTransport, clock: clock)
        // persistSnapshots: false — the model otherwise writes the production
        // last-good.json, which is the same class of leak as logging to the real log.
        return UsageModel(fetcher: fetcher, refresher: refresher, clock: clock, persistSnapshots: false)
    }

    // MARK: - Refresh must not override the usage endpoint's Retry-After

    /// The Refresh button exists to close the *renewal* circuit. It previously also
    /// cleared `notBefore` and `lastAttempt`, which belong to the usage endpoint —
    /// so clicking it during a 429 fired another request immediately, and repeated
    /// clicking hammered a metered endpoint inside the window the server had told us
    /// to stay out of.
    func testUserRefreshDuringRateLimitDoesNotSendAnotherUsageRequest() {
        usageTransport.handler = { _ in
            .success(HTTPReply(status: 429, body: Data(), headers: ["Retry-After": "196"]))
        }

        let model = makeModel()
        model.refresh()
        XCTAssertEqual(usageTransport.requests.count, 1)

        guard case .rateLimited = model.state else {
            return XCTFail("expected the model to be rate limited, got \(model.state)")
        }

        // Hammer the button inside the server's window.
        for _ in 0..<10 {
            model.refresh(.userInitiated)
        }
        XCTAssertEqual(usageTransport.requests.count, 1,
                       "no user action may override the usage endpoint's Retry-After")

        // Past the deadline, exactly one further request is allowed.
        clock.advance(197)
        model.refresh(.userInitiated)
        XCTAssertEqual(usageTransport.requests.count, 2)
    }

    func testUserRefreshStillHonoursTheThirtySecondFloor() {
        usageTransport.handler = { _ in .success(HTTPReply(status: 200, body: Self.usageBody)) }

        let model = makeModel()
        model.refresh()
        XCTAssertEqual(usageTransport.requests.count, 1)

        clock.advance(5)
        model.refresh(.userInitiated)
        XCTAssertEqual(usageTransport.requests.count, 1, "the 30s floor is not a user-overridable setting")

        clock.advance(31)
        model.refresh(.userInitiated)
        XCTAssertEqual(usageTransport.requests.count, 2)
    }

    func testUserRefreshStillClosesTheRenewalCircuit() {
        storage = FakeCredentialStorage(
            stored: Fixture.blob(access: "A1", refresh: "R1", expiresAt: clock.now.addingTimeInterval(-3600))
        )
        authority = CredentialAuthority(storage: storage)
        safety.state = RefreshSafetyState(lastAttempt: nil, consecutiveFailures: 5, circuitOpenedAt: clock.now)
        tokenTransport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2"))) }
        usageTransport.handler = { _ in .success(HTTPReply(status: 200, body: Self.usageBody)) }

        let model = makeModel()
        model.refresh(.userInitiated)

        XCTAssertEqual(safety.state.consecutiveFailures, 0, "the button must still be a real recovery path")
        XCTAssertEqual(tokenTransport.requests.count, 1)
    }

    // MARK: - The lock-out must be escapable by the remedy we print

    /// The popover tells the user to run `claude auth login`. That cannot reach into
    /// our safety file, so without comparing credentials the app stayed locked out
    /// forever after the user had done exactly what it asked.
    func testReauthenticationWithDifferentRefreshTokenClearsLostRotationLockout() {
        safety.state = RefreshSafetyState(
            lockedOutReason: "keychain write failed",
            lockedOutFingerprint: TokenRefresher.fingerprint("R1")
        )

        // The user re-authenticated: the keychain now holds a genuinely new credential.
        storage.stored = Fixture.blob(access: "NEW-A", refresh: "NEW-R", expiresAt: clock.now.addingTimeInterval(-60))
        authority = CredentialAuthority(storage: storage)   // a restart

        tokenTransport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "NEW-A2", refresh: "NEW-R2"))) }
        usageTransport.handler = { _ in .success(HTTPReply(status: 200, body: Self.usageBody)) }

        let model = makeModel()
        model.refresh()

        XCTAssertNil(safety.state.lockedOutReason, "re-authentication must clear the lock-out")
        XCTAssertEqual(tokenTransport.sentRefreshTokens, ["NEW-R"],
                       "and only the new token may ever be sent")
    }

    func testLockOutSurvivesWhenTheSameUnsafeCredentialIsStillStored() {
        safety.state = RefreshSafetyState(
            lockedOutReason: "keychain write failed",
            lockedOutFingerprint: TokenRefresher.fingerprint("R1")
        )
        storage.stored = Fixture.blob(access: "A1", refresh: "R1", expiresAt: clock.now.addingTimeInterval(-60))
        authority = CredentialAuthority(storage: storage)

        let model = makeModel()
        model.refresh()

        XCTAssertNotNil(safety.state.lockedOutReason, "the unsafe credential is still the stored one")
        XCTAssertTrue(tokenTransport.requests.isEmpty)
    }

    func testFingerprintNeverContainsTheToken() {
        let token = "super-secret-refresh-token"
        let print = TokenRefresher.fingerprint(token)
        XCTAssertEqual(print.count, 64)
        XCTAssertFalse(print.contains(token))
        XCTAssertEqual(print, TokenRefresher.fingerprint(token), "must be stable")
        XCTAssertNotEqual(print, TokenRefresher.fingerprint(token + "x"))
    }

    // MARK: - Tests must not write to production state

    /// The suite previously appended every synthetic 401, 500 and throttle to the
    /// real `agent.log`, indistinguishable from genuine incidents — corrupting the
    /// one record the post-mortem treats as authoritative.
    func testSuiteDoesNotWriteToTheProductionLog() {
        let production = FileLogSink().fileURL
        let manager = FileManager.default

        let before = try? manager.attributesOfItem(atPath: production.path)
        let beforeSize = (before?[.size] as? Int) ?? -1
        let beforeModified = before?[.modificationDate] as? Date

        // Exercise the noisiest failure paths available.
        let sink = InMemoryLogSink()
        Log.use(sink)
        storage = FakeCredentialStorage(
            stored: Fixture.blob(access: "A1", refresh: "R1", expiresAt: clock.now.addingTimeInterval(-3600))
        )
        authority = CredentialAuthority(storage: storage)
        tokenTransport.handler = { _ in .success(HTTPReply(status: 500, body: Data())) }
        let model = makeModel()
        model.refresh()

        XCTAssertFalse(sink.lines.isEmpty, "the test must actually have logged something for this to prove anything")

        let after = try? manager.attributesOfItem(atPath: production.path)
        XCTAssertEqual((after?[.size] as? Int) ?? -1, beforeSize, "production log size changed")
        XCTAssertEqual(after?[.modificationDate] as? Date, beforeModified, "production log was written to")
    }
}
