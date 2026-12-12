import XCTest
@testable import UsageBarCore

/// The acceptance tests from the second review. Each one corresponds to a defect
/// that survived the first "fix" — every one of them a case where the app could
/// still replay a refresh token it had reason to believe was spent, or silently lose
/// the protection that stops it doing so repeatedly.
final class SafetyRegressionTests: XCTestCase {
    private var clock: TestClock!
    private var storage: FakeCredentialStorage!
    private var tokenTransport: FakeTransport!
    private var usageTransport: FakeTransport!
    private var safety: InMemorySafetyStateStore!
    private var authority: CredentialAuthority!

    private static let usageBody = Data("{\"five_hour\":{\"utilization\":10},\"seven_day\":{\"utilization\":20}}".utf8)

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

    private func boot(expiry: Date) {
        storage = FakeCredentialStorage(stored: Fixture.blob(access: "A1", refresh: "R1", expiresAt: expiry))
        authority = CredentialAuthority(storage: storage)
    }

    private func makeRefresher(store: SafetyStateStore? = nil) -> TokenRefresher {
        TokenRefresher(
            authority: authority,
            transport: tokenTransport,
            clock: clock,
            safety: store ?? safety,
            minimumInterval: 600,
            failureLimit: 3,
            halfOpenAfter: 1800
        )
    }

    private func fetch(refresher: TokenRefresher? = nil) -> FetchOutcome {
        let refresher = refresher ?? makeRefresher()
        var captured: FetchOutcome!
        UsageFetcher(authority: authority, refresher: refresher, transport: usageTransport, clock: clock)
            .fetch { captured = $0 }
        return captured
    }

    // MARK: - 1. Rejected credential must not be refreshed

    /// A 401 on a credential we hold means somebody replaced it. If storage cannot
    /// show us something demonstrably newer, the held refresh token may already have
    /// been consumed — and replaying a consumed refresh token is what a server reads
    /// as theft. It must become a terminal state, not another refresh.
    func testRejectedTokenWithUnchangedStorageDoesNotRefresh() {
        boot(expiry: live)
        XCTAssertEqual(try? authority.current().credentials.accessToken, "A1")

        usageTransport.handler = { _ in .success(HTTPReply(status: 401, body: Data())) }

        guard case .auth(let problem) = fetch() else { return XCTFail("expected an auth problem") }

        XCTAssertEqual(problem, .supersededExternally)
        XCTAssertTrue(tokenTransport.requests.isEmpty,
                      "a rejected credential must never be sent to the token endpoint")
    }

    /// Same requirement when the keychain hands back a stale cached copy — the read
    /// looks identical, which is exactly the case that must not be mistaken for
    /// "nothing changed, so refreshing is safe".
    func testRejectedTokenWithStaleKeychainReadDoesNotRefresh() {
        boot(expiry: live)
        let original = storage.stored
        XCTAssertEqual(try? authority.current().credentials.accessToken, "A1")

        // The CLI rotated externally, but the keychain serves us its cached copy.
        storage.stored = Fixture.blob(access: "CLI-A", refresh: "CLI-R", expiresAt: live)
        storage.staleRead = original

        usageTransport.handler = { _ in .success(HTTPReply(status: 401, body: Data())) }

        guard case .auth(let problem) = fetch() else { return XCTFail("expected an auth problem") }
        XCTAssertEqual(problem, .supersededExternally)
        XCTAssertTrue(tokenTransport.requests.isEmpty)
    }

    func testRejectedTokenStillAdoptsAGenuinelyNewerCredential() {
        boot(expiry: live)
        XCTAssertEqual(try? authority.current().credentials.accessToken, "A1")
        storage.stored = Fixture.blob(access: "CLI-A", refresh: "CLI-R", expiresAt: live)

        usageTransport.handler = { request in
            request.value(forHTTPHeaderField: "Authorization") == "Bearer CLI-A"
                ? .success(HTTPReply(status: 200, body: Data("{\"seven_day\":{\"utilization\":10}}".utf8)))
                : .success(HTTPReply(status: 401, body: Data()))
        }

        guard case .success = fetch() else { return XCTFail("a newer credential must still be adopted") }
        XCTAssertTrue(tokenTransport.requests.isEmpty, "adopting must not burn a rotation")
    }

    // MARK: - 2. Rotation that cannot be persisted is terminal

    /// The server has issued a replacement, so the old token is presumed consumed.
    /// If the write fails we must never send the old one again — not on the next
    /// poll, not after the throttle expires, not after a restart.
    func testRotationWriteFailureNeverRetriesPreviousRefreshToken() {
        boot(expiry: dead)
        tokenTransport.handler = { _ in
            .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2")))
        }
        storage.writeError = CredentialsError.writeFailed(-25299)

        let refresher = makeRefresher()
        guard case .auth(let first) = fetch(refresher: refresher) else { return XCTFail("expected auth problem") }
        guard case .rotationNotPersisted = first else {
            return XCTFail("a lost rotation must be terminal, got \(first)")
        }
        XCTAssertEqual(tokenTransport.sentRefreshTokens, ["R1"])

        // Push well past the throttle and the half-open window, repeatedly.
        for _ in 0..<5 {
            clock.advance(3600)
            _ = fetch(refresher: refresher)
        }
        XCTAssertEqual(tokenTransport.sentRefreshTokens, ["R1"],
                       "R1 was superseded by the server; it must never be sent again")

        // And it survives a restart, because the lock-out is persisted.
        clock.advance(86_400)
        _ = fetch(refresher: makeRefresher())
        XCTAssertEqual(tokenTransport.sentRefreshTokens, ["R1"])
        XCTAssertNotNil(safety.state.lockedOutReason)
    }

    /// A write failure *without* rotation is different: the old token was never
    /// replaced, so an ordinary retry is legitimate.
    func testWriteFailureWithoutRotationIsNotTerminal() {
        boot(expiry: dead)
        tokenTransport.handler = { _ in
            .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: nil)))
        }
        storage.writeError = CredentialsError.writeFailed(-25299)

        guard case .auth(let problem) = fetch() else { return XCTFail("expected auth problem") }
        guard case .keychainWriteFailed = problem else {
            return XCTFail("an unrotated write failure must stay retryable, got \(problem)")
        }
        XCTAssertNil(safety.state.lockedOutReason)
    }

    func testUserRetryCannotClearALockOut() {
        boot(expiry: dead)
        safety.state = RefreshSafetyState(lockedOutReason: "keychain write failed")
        let refresher = makeRefresher()

        refresher.resetCircuit()

        XCTAssertNotNil(safety.state.lockedOutReason, "a lock-out is not a breaker and must not be resettable")
        _ = fetch(refresher: refresher)
        XCTAssertTrue(tokenTransport.requests.isEmpty)
    }

    // MARK: - 3. Safety survives a persistence failure

    /// The production store must keep enforcing the floor and the breaker even when
    /// it cannot write to disk. The previous version reloaded from disk on every
    /// attempt, so a failed write silently erased the throttle and the failure
    /// count — a safety mechanism that failed open.
    func testSafetyPersistenceFailureStillEnforcesInProcessThrottle() {
        boot(expiry: dead)

        // A path inside a file, so every write must fail.
        let unwritable = URL(fileURLWithPath: "/dev/null/definitely-not-writable/refresh-safety.json")
        let store = FileSafetyStateStore(url: unwritable)

        tokenTransport.handler = { _ in
            .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2")))
        }

        let refresher = makeRefresher(store: store)
        _ = fetch(refresher: refresher)
        XCTAssertEqual(tokenTransport.requests.count, 1)
        XCTAssertNotNil(store.lastPersistError, "the write really should have failed for this test to mean anything")

        clock.advance(60)
        _ = fetch(refresher: refresher)
        XCTAssertEqual(tokenTransport.requests.count, 1,
                       "the ten-minute floor must hold even when it cannot be written to disk")

        XCTAssertNotNil(store.load().lastAttempt, "state must remain authoritative in memory")
    }

    func testSafetyPersistenceFailureStillCountsFailuresTowardsTheBreaker() {
        boot(expiry: dead)
        let store = FileSafetyStateStore(url: URL(fileURLWithPath: "/dev/null/nope/refresh-safety.json"))
        tokenTransport.handler = { _ in .success(HTTPReply(status: 500, body: Data())) }

        let refresher = makeRefresher(store: store)
        for _ in 0..<3 {
            _ = fetch(refresher: refresher)
            clock.advance(601)
        }
        XCTAssertEqual(store.load().consecutiveFailures, 3)

        guard case .auth(let problem) = fetch(refresher: refresher), case .circuitOpen = problem else {
            return XCTFail("breaker must open even with no working persistence")
        }
        XCTAssertEqual(tokenTransport.requests.count, 3)
    }

    // MARK: - 4. The circuit can recover

    func testCircuitStaysOpenAcrossRestartButRecoversViaHalfOpen() {
        boot(expiry: dead)
        tokenTransport.handler = { _ in .success(HTTPReply(status: 500, body: Data())) }

        for _ in 0..<3 {
            _ = fetch(refresher: makeRefresher())
            clock.advance(601)
        }
        XCTAssertEqual(tokenTransport.requests.count, 3)

        // A restart does not erase the breaker.
        authority = CredentialAuthority(storage: storage)
        guard case .auth(let stillOpen) = fetch(refresher: makeRefresher()), case .circuitOpen = stillOpen else {
            return XCTFail("restart must not clear the breaker")
        }
        XCTAssertEqual(tokenTransport.requests.count, 3)

        // After the cooldown it goes half-open and allows exactly one trial, so a
        // transient outage cannot disable renewal permanently.
        tokenTransport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2"))) }
        usageTransport.handler = { _ in .success(HTTPReply(status: 200, body: Self.usageBody)) }
        clock.advance(1801)
        guard case .success = fetch(refresher: makeRefresher()) else {
            return XCTFail("half-open must allow a trial after the cooldown")
        }
        XCTAssertEqual(tokenTransport.requests.count, 4)
        XCTAssertEqual(safety.state.consecutiveFailures, 0, "a successful trial closes the circuit")
    }

    func testExplicitUserRetryClosesTheCircuitImmediately() {
        boot(expiry: dead)
        safety.state = RefreshSafetyState(lastAttempt: nil, consecutiveFailures: 5, circuitOpenedAt: clock.now)
        tokenTransport.handler = { _ in .success(HTTPReply(status: 200, body: Fixture.tokenResponse(access: "A2", refresh: "R2"))) }
        usageTransport.handler = { _ in .success(HTTPReply(status: 200, body: Self.usageBody)) }

        let refresher = makeRefresher()
        guard case .auth = fetch(refresher: refresher) else { return XCTFail("expected the circuit to be open") }
        XCTAssertTrue(tokenTransport.requests.isEmpty)

        refresher.resetCircuit()

        guard case .success = fetch(refresher: refresher) else {
            return XCTFail("an explicit retry must be a real recovery path")
        }
    }

    func testOpenCircuitRemedyDoesNotFalselyPromiseThatRestartHelps() {
        let remedy = AuthProblem.circuitOpen(retryAt: Date(timeIntervalSince1970: 1_700_000_000)).remedy
        XCTAssertFalse(remedy.lowercased().contains("restart"),
                       "breaker state is persisted, so restarting does not clear it")
        XCTAssertTrue(remedy.contains("Refresh"), "the remedy must name the action that actually works")
    }

    // MARK: - 5. Removed diagnostic hooks must not launch the app

    func testRemovedFlagsAreRefusedRatherThanLaunchingTheAgent() {
        for flag in ["--selftest-loop", "--fetch-now", "--refresh-now"] {
            let decision = Launch.decide(arguments: ["claude-usage-bar", flag])
            guard case .refuse(let message, let code) = decision else {
                return XCTFail("\(flag) must be refused, got \(decision)")
            }
            XCTAssertEqual(code, 2)
            XCTAssertTrue(message.contains("swift test"), "the message must point at the replacement")
        }
    }

    func testRemovedEnvironmentVariableIsRefused() {
        let decision = Launch.decide(arguments: ["claude-usage-bar"], environment: ["CUB_FORCE_EXPIRED": "1"])
        guard case .refuse = decision else {
            return XCTFail("CUB_FORCE_EXPIRED must be refused, got \(decision)")
        }
    }

    func testUnknownArgumentIsRefusedRatherThanIgnored() {
        guard case .refuse = Launch.decide(arguments: ["claude-usage-bar", "--wat"]) else {
            return XCTFail("an unknown argument must not silently start the agent")
        }
    }

    func testSupportedInvocationsStillWork() {
        XCTAssertEqual(Launch.decide(arguments: ["claude-usage-bar"]), .runApp)
        XCTAssertEqual(
            Launch.decide(arguments: ["claude-usage-bar", "--render-preview", "/tmp/x.png"]),
            .renderPreview(path: "/tmp/x.png")
        )
        guard case .refuse(let message, let code) = Launch.decide(arguments: ["claude-usage-bar", "--render-icon", "/tmp/set"]) else {
            return XCTFail("--render-icon was removed on 21 Nov 2026 and must be refused, not run")
        }
        XCTAssertEqual(code, 2)
        XCTAssertTrue(message.contains("unknown argument --render-icon"))
        XCTAssertEqual(
            Launch.decide(arguments: ["claude-usage-bar", "--render-probe", "/tmp/probe"]),
            .renderProbe(directory: "/tmp/probe")
        )
        XCTAssertEqual(
            Launch.decide(arguments: ["claude-usage-bar", "--interactive-probe"]),
            .interactiveProbe
        )
        XCTAssertEqual(
            Launch.decide(arguments: ["claude-usage-bar", "--status-item-probe", "20", "low,dimmed"]),
            .statusItemProbe(seconds: 20, states: ["low", "dimmed"])
        )
        let badProbeArguments = [
            ["--status-item-probe", "20"], ["--status-item-probe", "20", "badge"], ["--status-item-probe", "3", "low"],
            ["--status-item-probe", "600", "low"], ["--status-item-probe", "x", "low"],
            ["--status-item-probe", "20", "low,,dimmed"], ["--status-item-probe", "20", "low", "--unknown"],
            ["--unknown", "--status-item-probe", "20", "low"],
        ]
        for bad in badProbeArguments {
            guard case .refuse = Launch.decide(arguments: ["claude-usage-bar"] + bad) else {
                return XCTFail("--status-item-probe \(bad) must be refused")
            }
        }
        guard case .refuse = Launch.decide(arguments: ["claude-usage-bar", "--interactive-probe", "extra"]) else {
            return XCTFail("--interactive-probe with extra arguments must be refused")
        }
        guard case .refuse = Launch.decide(arguments: ["claude-usage-bar", "--render-preview"]) else {
            return XCTFail("a flag missing its argument must be refused")
        }
        guard case .refuse = Launch.decide(arguments: ["claude-usage-bar", "--render-probe"]) else {
            return XCTFail("a flag missing its argument must be refused")
        }
    }
}
