import XCTest
@testable import UsageBarCore

final class TokenRefresherTests: XCTestCase {
    private var clock: TestClock!
    private var storage: FakeCredentialStorage!
    private var transport: FakeTransport!
    private var safety: InMemorySafetyStateStore!
    private var authority: CredentialAuthority!

    private var expired: Date { clock.now.addingTimeInterval(-60) }

    override func setUp() {
        super.setUp()
        Log.use(InMemoryLogSink())
        clock = TestClock()
        storage = FakeCredentialStorage(stored: Fixture.blob(access: "A1", refresh: "R1", expiresAt: Date(timeIntervalSince1970: 1_699_999_000)))
        transport = FakeTransport()
        safety = InMemorySafetyStateStore()
        authority = CredentialAuthority(storage: storage)
    }

    private func makeRefresher(minimumInterval: TimeInterval = 600, failureLimit: Int = 3) -> TokenRefresher {
        TokenRefresher(
            authority: authority,
            transport: transport,
            clock: clock,
            safety: safety,
            minimumInterval: minimumInterval,
            failureLimit: failureLimit
        )
    }

    @discardableResult
    private func refresh(_ refresher: TokenRefresher) -> Result<CredentialSnapshot, RefreshError> {
        var captured: Result<CredentialSnapshot, RefreshError>!
        refresher.refresh { captured = $0 }
        return captured
    }

    // MARK: - The P1 regression

    /// **First refresh, then second refresh.**
    ///
    /// After the first refresh rotates R1 → R2, storage is made to return its
    /// *stale* pre-write copy — exactly what `SecItemCopyMatching` does. The second
    /// refresh must still send R2, from the in-memory snapshot.
    ///
    /// If this fails, the app is replaying an already-consumed refresh token, which
    /// a server may treat as token theft and answer by revoking the whole family.
    func testSecondRefreshUsesInMemorySnapshotNotStaleStorage() throws {
        let staleBlob = storage.stored
        transport.handler = { request in
            let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let sent = body["refresh_token"] as! String
            let next = sent == "R1" ? "R2" : "R3"
            let access = sent == "R1" ? "A2" : "A3"
            return .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: access, refresh: next)))
        }

        let refresher = makeRefresher()

        XCTAssertNoThrow(try refresh(refresher).get(), "first refresh should succeed")

        // The keychain now hands back its cached pre-write copy, still holding R1.
        storage.staleRead = staleBlob

        clock.advance(601)
        let second = try refresh(refresher).get()

        XCTAssertEqual(transport.sentRefreshTokens, ["R1", "R2"],
                       "second refresh must send the rotated token, not the stale stored one")
        XCTAssertEqual(second.credentials.accessToken, "A3")
        XCTAssertEqual(storage.readCount, 1, "storage must be read exactly once for the whole lifecycle")
    }

    func testUnknownFieldsSurviveTheMerge() throws {
        transport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2"))) }
        let snapshot = try refresh(makeRefresher()).get()
        XCTAssertEqual(Fixture.unknownField(in: snapshot.blob), "must-survive")
        XCTAssertEqual(Fixture.unknownField(in: storage.stored), "must-survive")
    }

    // MARK: - Throttle and circuit breaker

    func testSecondRefreshInsideTheWindowIsThrottledAndSendsNoRequest() {
        transport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2"))) }
        let refresher = makeRefresher()

        _ = refresh(refresher)
        clock.advance(60)
        let second = refresh(refresher)

        guard case .failure(.throttled(let retryIn)) = second else {
            return XCTFail("expected throttled, got \(second)")
        }
        XCTAssertEqual(retryIn, 540, accuracy: 0.001)
        XCTAssertEqual(transport.requests.count, 1, "throttled refresh must not reach the network")
    }

    func testCircuitOpensAfterFailureLimitAndStopsSendingRequests() {
        transport.handler = { _ in .success(HTTPReply(status: 500, body: Data())) }
        let refresher = makeRefresher(failureLimit: 3)

        for _ in 0..<3 {
            _ = refresh(refresher)
            clock.advance(601)
        }
        XCTAssertEqual(transport.requests.count, 3)

        let blocked = refresh(refresher)
        guard case .failure(.circuitOpen) = blocked else {
            return XCTFail("expected circuitOpen, got \(blocked)")
        }
        XCTAssertEqual(transport.requests.count, 3, "an open circuit must not reach the network")
    }

    func testSuccessResetsTheFailureCount() {
        var fail = true
        transport.handler = { _ in
            fail ? .success(HTTPReply(status: 500, body: Data()))
                 : .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2")))
        }
        let refresher = makeRefresher()

        _ = refresh(refresher)
        XCTAssertEqual(safety.state.consecutiveFailures, 1)

        fail = false
        clock.advance(601)
        _ = refresh(refresher)
        XCTAssertEqual(safety.state.consecutiveFailures, 0)
    }

    /// **Restart path.** Safety state is persisted, so a new refresher — which is what
    /// launchd produces after a crash — inherits the throttle instead of resetting it.
    func testSafetyStateSurvivesProcessRestart() {
        transport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2"))) }

        _ = refresh(makeRefresher())
        XCTAssertEqual(transport.requests.count, 1)

        // Simulate a restart: fresh refresher, fresh authority, same persisted state.
        authority = CredentialAuthority(storage: storage)
        clock.advance(60)
        let afterRestart = refresh(makeRefresher())

        guard case .failure(.throttled) = afterRestart else {
            return XCTFail("throttle must survive a restart, got \(afterRestart)")
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testCircuitBreakerSurvivesProcessRestart() {
        safety.state = RefreshSafetyState(lastAttempt: nil, consecutiveFailures: 3)
        let afterRestart = refresh(makeRefresher(failureLimit: 3))
        guard case .failure(.circuitOpen) = afterRestart else {
            return XCTFail("expected circuitOpen after restart, got \(afterRestart)")
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    /// **Sleep/wake.** A long clock jump clears the throttle rather than wedging it.
    func testLongClockJumpClearsTheThrottle() {
        transport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2"))) }
        let refresher = makeRefresher()

        _ = refresh(refresher)
        clock.advance(8 * 3600)
        let afterWake = refresh(refresher)

        XCTAssertNoThrow(try afterWake.get())
        XCTAssertEqual(transport.requests.count, 2)
    }

    // MARK: - Failure handling

    func testNonSuccessResponsesWriteNothing() {
        transport.handler = { _ in .success(HTTPReply(status: 400, body: Data())) }
        let before = storage.stored

        _ = refresh(makeRefresher())

        XCTAssertEqual(storage.writeCount, 0, "a failed refresh must not write")
        XCTAssertEqual(storage.stored, before)
    }

    func testRejectionAndServerErrorAreDistinguished() {
        transport.handler = { _ in .success(HTTPReply(status: 401, body: Data())) }
        guard case .failure(.rejected(let status)) = refresh(makeRefresher()) else {
            return XCTFail("401 should map to .rejected")
        }
        XCTAssertEqual(status, 401)

        transport.handler = { _ in .success(HTTPReply(status: 503, body: Data())) }
        clock.advance(601)
        guard case .failure(.server(let code)) = refresh(makeRefresher()) else {
            return XCTFail("503 should map to .server")
        }
        XCTAssertEqual(code, 503)
    }

    /// Non-rotating on purpose: the server did not replace our refresh token, so a
    /// failed write is an ordinary retryable failure. The rotating case is terminal
    /// and lives in SafetyRegressionTests.
    func testKeychainWriteFailureIsReportedAndNotAdopted() {
        transport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: nil))) }
        storage.writeError = CredentialsError.writeFailed(-25299)

        guard case .failure(.storageWriteFailed) = refresh(makeRefresher()) else {
            return XCTFail("expected storageWriteFailed")
        }
        let held = try? authority.current()
        XCTAssertEqual(held?.credentials.accessToken, "A1", "a failed write must not be adopted in memory")
    }

    func testMalformedResponseIsRejected() {
        transport.handler = { _ in .success(HTTPReply(status: 200, body: Data("{}".utf8))) }
        guard case .failure(.malformedResponse) = refresh(makeRefresher()) else {
            return XCTFail("expected malformedResponse")
        }
        XCTAssertEqual(storage.writeCount, 0)
    }

    func testNoRotationIsHandled() throws {
        transport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: nil))) }
        let snapshot = try refresh(makeRefresher()).get()
        XCTAssertEqual(snapshot.credentials.refreshToken, "R1", "an unrotated token must be preserved")
    }
}
