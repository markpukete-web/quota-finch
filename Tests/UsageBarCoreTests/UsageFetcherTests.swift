import XCTest
@testable import UsageBarCore

final class UsageFetcherTests: XCTestCase {
    private var clock: TestClock!
    private var storage: FakeCredentialStorage!
    private var tokenTransport: FakeTransport!
    private var usageTransport: FakeTransport!
    private var safety: InMemorySafetyStateStore!
    private var authority: CredentialAuthority!

    private var live: Date { clock.now.addingTimeInterval(3600) }
    private var dead: Date { clock.now.addingTimeInterval(-3600) }

    override func setUp() {
        super.setUp()
        Log.use(InMemoryLogSink())
        clock = TestClock()
        tokenTransport = FakeTransport()
        usageTransport = FakeTransport()
        safety = InMemorySafetyStateStore()
    }

    private func boot(storedExpiry: Date) {
        storage = FakeCredentialStorage(stored: Fixture.blob(access: "A1", refresh: "R1", expiresAt: storedExpiry))
        authority = CredentialAuthority(storage: storage)
    }

    private func makeFetcher() -> UsageFetcher {
        let refresher = TokenRefresher(
            authority: authority,
            transport: tokenTransport,
            clock: clock,
            safety: safety,
            minimumInterval: 600,
            failureLimit: 3
        )
        return UsageFetcher(authority: authority, refresher: refresher, transport: usageTransport, clock: clock)
    }

    private func fetch() -> FetchOutcome {
        var captured: FetchOutcome!
        makeFetcher().fetch { captured = $0 }
        return captured
    }

    private static func usageBody(fiveHour: Double, sevenDay: Double) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "five_hour": ["utilization": fiveHour, "resets_at": "2026-08-09T04:00:00.000000+00:00"],
            "seven_day": ["utilization": sevenDay, "resets_at": "2026-08-12T04:00:00.000000+00:00"],
        ])
    }

    private func bearer(of request: URLRequest) -> String? {
        request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
    }

    // MARK: - Happy paths

    func testValidTokenFetchesWithoutRenewing() {
        boot(storedExpiry: live)
        usageTransport.handler = { _ in .success(HTTPReply(status: 200, body: Self.usageBody(fiveHour: 21, sevenDay: 75))) }

        guard case .success(let usage) = fetch() else { return XCTFail("expected success") }

        XCTAssertEqual(usage.fiveHour?.utilisation, 21)
        XCTAssertEqual(usage.sevenDay?.utilisation, 75)
        XCTAssertTrue(tokenTransport.requests.isEmpty, "a valid token must not trigger a renewal")
    }

    /// **First refresh path** — the overnight case, driven by an expired stored token.
    func testExpiredTokenRenewsThenFetchesWithTheNewToken() {
        boot(storedExpiry: dead)
        tokenTransport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2"))) }
        usageTransport.handler = { _ in .success(HTTPReply(status: 200, body: Self.usageBody(fiveHour: 5, sevenDay: 60))) }

        guard case .success = fetch() else { return XCTFail("expected success") }

        XCTAssertEqual(tokenTransport.sentRefreshTokens, ["R1"])
        XCTAssertEqual(bearer(of: usageTransport.requests[0]), "A2", "must fetch with the renewed token")
    }

    // MARK: - External rotation by the CLI

    /// **External-CLI-rotation path.** The CLI rotates the credential underneath us,
    /// so our held token 401s. The fetcher reconciles with storage in-process, finds
    /// a newer credential, and retries with it — without renewing, and without
    /// spawning anything.
    func testRejectedTokenAdoptsANewerCredentialFromStorage() {
        boot(storedExpiry: live)

        // Order matters: the authority must be holding the OLD credential before the
        // CLI replaces it, otherwise the first read already picks up the new one and
        // there is no rejection to recover from.
        XCTAssertEqual(try? authority.current().credentials.accessToken, "A1")

        // The CLI now writes a newer credential underneath us.
        storage.stored = Fixture.blob(access: "CLI-A", refresh: "CLI-R", expiresAt: live)

        usageTransport.handler = { request in
            let token = request.value(forHTTPHeaderField: "Authorization")
            return token == "Bearer CLI-A"
                ? .success(HTTPReply(status: 200, body: Self.usageBody(fiveHour: 12, sevenDay: 40)))
                : .success(HTTPReply(status: 401, body: Data()))
        }

        guard case .success = fetch() else { return XCTFail("expected success after reconcile") }

        XCTAssertEqual(usageTransport.requests.count, 2)
        XCTAssertEqual(bearer(of: usageTransport.requests[1]), "CLI-A")
        XCTAssertTrue(tokenTransport.requests.isEmpty, "adopting the CLI's credential must not burn a rotation")
    }

    /// This test previously asserted the opposite — that a rejected credential with
    /// nothing newer in storage should be refreshed. It was codifying the defect: the
    /// held refresh token may already have been consumed by whoever replaced it, and
    /// replaying a consumed refresh token is what a server reads as theft.
    ///
    /// The full set of cases lives in `SafetyRegressionTests`.
    func testRejectedTokenWithNothingNewerInStorageDoesNotRefresh() {
        boot(storedExpiry: live)
        XCTAssertEqual(try? authority.current().credentials.accessToken, "A1")
        usageTransport.handler = { _ in .success(HTTPReply(status: 401, body: Data())) }

        guard case .auth(let problem) = fetch() else { return XCTFail("expected an auth problem") }
        XCTAssertEqual(problem, .supersededExternally)
        XCTAssertTrue(tokenTransport.requests.isEmpty)
    }

    // MARK: - Typed failures reach the UI intact

    func testRefreshFailuresKeepTheirOwnIdentityAndRemedy() {
        func problem(forTokenStatus status: Int) -> AuthProblem? {
            boot(storedExpiry: dead)
            safety = InMemorySafetyStateStore()
            tokenTransport = FakeTransport { _ in .success(HTTPReply(status: status, body: Data())) }
            guard case .auth(let problem) = fetch() else { return nil }
            return problem
        }

        XCTAssertEqual(problem(forTokenStatus: 401), .rejected)
        XCTAssertEqual(problem(forTokenStatus: 503), .serviceUnavailable("HTTP 503"))
    }

    func testThrottledRenewalIsNotReportedAsSignInRequired() {
        boot(storedExpiry: dead)
        safety.state = RefreshSafetyState(lastAttempt: clock.now.addingTimeInterval(-60), consecutiveFailures: 0)

        guard case .auth(let problem) = fetch() else { return XCTFail("expected auth problem") }

        guard case .refreshThrottled = problem else {
            return XCTFail("a throttle must not masquerade as a rejection, got \(problem)")
        }
        XCTAssertFalse(problem.isActionable, "a throttle resolves itself and must not take over the menu bar")
        XCTAssertNotEqual(problem.remedy, AuthProblem.rejected.remedy)
    }

    func testOpenCircuitIsNotReportedAsSignInRequired() {
        boot(storedExpiry: dead)
        safety.state = RefreshSafetyState(lastAttempt: nil, consecutiveFailures: 5)

        guard case .auth(let problem) = fetch(), case .circuitOpen = problem else {
            return XCTFail("expected circuitOpen")
        }
        XCTAssertTrue(problem.isActionable)
        XCTAssertNotEqual(problem.remedy, AuthProblem.rejected.remedy)
    }

    func testKeychainWriteFailureSurfacesAsItself() {
        boot(storedExpiry: dead)
        storage.writeError = CredentialsError.writeFailed(-25299)
        // Non-rotating: an unrotated write failure stays retryable and keeps its own
        // identity. The rotating case is terminal — see SafetyRegressionTests.
        tokenTransport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: nil))) }

        guard case .auth(let problem) = fetch(), case .keychainWriteFailed = problem else {
            return XCTFail("expected keychainWriteFailed")
        }
        XCTAssertNotEqual(problem.remedy, AuthProblem.rejected.remedy)
    }

    func testMissingCredentialsReportedDistinctly() {
        boot(storedExpiry: live)
        storage.readError = CredentialsError.notFound

        guard case .noCredentials = fetch() else { return XCTFail("expected noCredentials") }
    }

    // MARK: - Rate limiting

    func testRateLimitHonoursRetryAfterHeader() {
        boot(storedExpiry: live)
        usageTransport.handler = { _ in
            .success(HTTPReply(status: 429, body: Data(), headers: ["Retry-After": "196"]))
        }

        guard case .rateLimited(let retryAfter) = fetch() else { return XCTFail("expected rateLimited") }
        XCTAssertEqual(retryAfter, 196)
    }

    func testRateLimitWithoutHeaderFallsBackToFiveMinutes() {
        boot(storedExpiry: live)
        usageTransport.handler = { _ in .success(HTTPReply(status: 429, body: Data())) }

        guard case .rateLimited(let retryAfter) = fetch() else { return XCTFail("expected rateLimited") }
        XCTAssertEqual(retryAfter, UsageFetcher.fallbackBackoff)
    }

    // MARK: - Parsing

    func testUtilisationIsTreatedAsAPercentageNotAFraction() {
        let usage = UsageFetcher.parse(Self.usageBody(fiveHour: 63, sevenDay: 41), plan: "pro")
        XCTAssertEqual(usage?.fiveHour?.utilisation, 63)
        XCTAssertEqual(usage?.headline?.label, "5h", "the binding window is the headline")
    }

    func testAbsentWindowStaysAbsent() {
        let body = try! JSONSerialization.data(withJSONObject: ["seven_day": ["utilization": 71]])
        let usage = UsageFetcher.parse(body, plan: "pro")
        XCTAssertNil(usage?.fiveHour, "a missing window must not become zero")
        XCTAssertEqual(usage?.sevenDay?.utilisation, 71)
    }
}
