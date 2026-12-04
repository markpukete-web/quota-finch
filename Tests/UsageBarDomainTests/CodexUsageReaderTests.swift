import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

private final class FakeCodexCredentialSource: CodexCredentialSource, @unchecked Sendable {
    private var responses: [Result<CodexCredentialObservation, Error>]
    private(set) var observationCount = 0
    private(set) var observedIntents: [Intent] = []

    init(credentials: [CodexCredentialObservation]) {
        self.responses = credentials.map { .success($0) }
    }

    init(results: [Result<CodexCredentialObservation, Error>]) {
        self.responses = results
    }

    func currentCredential(intent: Intent) throws -> CodexCredentialObservation {
        observationCount += 1
        observedIntents.append(intent)
        guard !responses.isEmpty else {
            throw ReadFailure.unavailable(.credentialMissing)
        }
        let next = responses.count == 1 ? responses[0] : responses.removeFirst()
        switch next {
        case .success(let cred): return cred
        case .failure(let err): throw err
        }
    }
}

private final class FakeCodexTransport: CodexUsageTransport, @unchecked Sendable {
    private var responses: [Result<CodexUsageResponse, Error>]
    private(set) var requests: [(bearer: SecretString, accountID: SecretString)] = []
    private var resetResponses: [Result<CodexUsageResponse, Error>] = []
    private(set) var resetRequests: [(bearer: SecretString, accountID: SecretString)] = []
    var resetHandler: ((SecretString, SecretString) async throws -> CodexUsageResponse)?

    init(responses: [CodexUsageResponse], resetResponses: [CodexUsageResponse] = []) {
        self.responses = responses.map { .success($0) }
        self.resetResponses = resetResponses.map { .success($0) }
    }

    init(results: [Result<CodexUsageResponse, Error>], resetResults: [Result<CodexUsageResponse, Error>] = []) {
        self.responses = results
        self.resetResponses = resetResults
    }

    func getUsage(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse {
        requests.append((bearer, accountID))
        guard !responses.isEmpty else {
            return CodexUsageResponse(status: 500, body: Data())
        }
        let next = responses.count == 1 ? responses[0] : responses.removeFirst()
        switch next {
        case .success(let resp): return resp
        case .failure(let err): throw err
        }
    }

    func getResetCredits(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse {
        resetRequests.append((bearer, accountID))
        if let resetHandler {
            return try await resetHandler(bearer, accountID)
        }
        guard !resetResponses.isEmpty else {
            return CodexUsageResponse(status: 200, body: Data(#"{"credits":[],"available_count":0}"#.utf8))
        }
        let next = resetResponses.count == 1 ? resetResponses[0] : resetResponses.removeFirst()
        switch next {
        case .success(let resp): return resp
        case .failure(let err): throw err
        }
    }
}

final class CodexUsageReaderTests: XCTestCase {
    private var fixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-oauth-usage.json")
        return try! Data(contentsOf: url)
    }

    func testDescriptorIsFreeAndUsesCodexOAuthUsageSource() {
        let credSource = FakeCodexCredentialSource(credentials: [])
        let transport = FakeCodexTransport(responses: [])
        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)

        XCTAssertEqual(reader.descriptor.provider, .codex)
        XCTAssertEqual(reader.descriptor.source.rawValue, "codex.oauth.usage")
        XCTAssertEqual(reader.descriptor.sourceDisplayName, "Codex OAuth")
        XCTAssertEqual(reader.descriptor.cost, .free)
        XCTAssertEqual(reader.descriptor.pollInterval, 300)
        XCTAssertEqual(reader.descriptor.minimumInterval, 30)
        XCTAssertEqual(reader.descriptor.presentation.compactLabel, "CX")
        XCTAssertEqual(reader.descriptor.presentation.displayName, "Codex")
        XCTAssertEqual(reader.descriptor.presentation.accessibilityName, "Codex")
    }

    func testSuccessfulReadUsesOneCredentialObservationAndOneRequest() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [CodexUsageResponse(status: 200, body: fixtureData)])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled)

        XCTAssertEqual(credSource.observationCount, 1)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.windows[0].id.rawValue, "codex.primary")
        XCTAssertEqual(reading.windows[0].used.used, 74.0)
        XCTAssertEqual(reading.windows[1].id.rawValue, "codex.secondary")
        XCTAssertEqual(reading.windows[1].used.used, 13.0)
        XCTAssertEqual(reading.pools.count, 1)
    }

    func testReaderReturnsExactlyTheTwoDecodedWindowsAndStampsNothing() async throws {
        let cred = CodexCredentialObservation(
            accessToken: SecretString("tok"),
            accountID: SecretString("acc_synthetic_test_account_0001"),
            authMode: "chatgpt"
        )
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [CodexUsageResponse(status: 200, body: fixtureData)])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read()

        XCTAssertEqual(reading.windows.count, 2)
        let windowIDs = Set(reading.windows.map(\.id.rawValue))
        XCTAssertEqual(windowIDs, ["codex.primary", "codex.secondary"])
    }

    func test401ReobservesAndRetriesOnceOnlyWhenAccessFingerprintChanges() async throws {
        let credA = CodexCredentialObservation(accessToken: SecretString("token-A"), accountID: SecretString("acc_synthetic_test_account_0001"), authMode: "chatgpt")
        let credB = CodexCredentialObservation(accessToken: SecretString("token-B-rotated"), accountID: SecretString("acc_synthetic_test_account_0001"), authMode: "chatgpt")

        let credSource = FakeCodexCredentialSource(credentials: [credA, credB])
        let transport = FakeCodexTransport(responses: [
            CodexUsageResponse(status: 401, body: Data()),
            CodexUsageResponse(status: 200, body: fixtureData)
        ])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read()

        XCTAssertEqual(credSource.observationCount, 2, "Must take second observation after 401")
        XCTAssertEqual(transport.requests.count, 2, "Must retry once with fresh access token")
        XCTAssertEqual(transport.requests[0].bearer.reveal(), "token-A")
        XCTAssertEqual(transport.requests[1].bearer.reveal(), "token-B-rotated")
        XCTAssertEqual(reading.windows.count, 2)
    }

    func test403ReobservesAndRetriesOnceOnlyWhenAccessFingerprintChanges() async throws {
        let credA = CodexCredentialObservation(accessToken: SecretString("token-A"), accountID: SecretString("acc_synthetic_test_account_0001"), authMode: "chatgpt")
        let credB = CodexCredentialObservation(accessToken: SecretString("token-B-rotated"), accountID: SecretString("acc_synthetic_test_account_0001"), authMode: "chatgpt")

        let credSource = FakeCodexCredentialSource(credentials: [credA, credB])
        let transport = FakeCodexTransport(responses: [
            CodexUsageResponse(status: 403, body: Data()),
            CodexUsageResponse(status: 200, body: fixtureData)
        ])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read()

        XCTAssertEqual(credSource.observationCount, 2, "Must take second observation after 403")
        XCTAssertEqual(transport.requests.count, 2, "Must retry once with fresh access token")
        XCTAssertEqual(transport.requests[0].bearer.reveal(), "token-A")
        XCTAssertEqual(transport.requests[1].bearer.reveal(), "token-B-rotated")
        XCTAssertEqual(reading.windows.count, 2)
    }

    func testUnchangedAccessFingerprintReturnsAuthenticationRequiredWithoutRetry() async throws {
        let credA = CodexCredentialObservation(accessToken: SecretString("same-token"), accountID: SecretString("acc-1"), authMode: "chatgpt")
        let credB = CodexCredentialObservation(accessToken: SecretString("same-token"), accountID: SecretString("acc-1"), authMode: "chatgpt")

        let credSource = FakeCodexCredentialSource(credentials: [credA, credB])
        let transport = FakeCodexTransport(responses: [CodexUsageResponse(status: 401, body: Data())])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .authenticationRequired(remedy: "Open Codex to sign in, then refresh."))
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must re-observe once")
        XCTAssertEqual(transport.requests.count, 1, "Must NOT issue a second request if access token fingerprint is unchanged")
    }

    func testAccountOnlyChangeDoesNotTriggerAuthenticationRetry() async throws {
        // Access token is unchanged, only account ID changed
        let credA = CodexCredentialObservation(accessToken: SecretString("same-token"), accountID: SecretString("acc-A"), authMode: "chatgpt")
        let credB = CodexCredentialObservation(accessToken: SecretString("same-token"), accountID: SecretString("acc-B"), authMode: "chatgpt")

        let credSource = FakeCodexCredentialSource(credentials: [credA, credB])
        let transport = FakeCodexTransport(responses: [CodexUsageResponse(status: 401, body: Data())])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .authenticationRequired(remedy: "Open Codex to sign in, then refresh."))
        }

        XCTAssertEqual(credSource.observationCount, 2)
        XCTAssertEqual(transport.requests.count, 1, "Account-only change with same access token must NOT authorize retry")
    }

    func testSecondUnauthorizedResponseStopsAfterTwoRequestsAndTwoObservations() async throws {
        let credA = CodexCredentialObservation(accessToken: SecretString("token-1"), accountID: SecretString("acc-1"), authMode: "chatgpt")
        let credB = CodexCredentialObservation(accessToken: SecretString("token-2"), accountID: SecretString("acc-1"), authMode: "chatgpt")

        let credSource = FakeCodexCredentialSource(credentials: [credA, credB])
        let transport = FakeCodexTransport(responses: [
            CodexUsageResponse(status: 401, body: Data()),
            CodexUsageResponse(status: 401, body: Data())
        ])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .authenticationRequired(remedy: "Open Codex to sign in, then refresh."))
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must stop after two observations")
        XCTAssertEqual(transport.requests.count, 2, "Must stop after two requests")
    }

    func testReobservationFailureAfterUnauthorizedReturnsAuthenticationRequired() async throws {
        let credA = CodexCredentialObservation(accessToken: SecretString("token-1"), accountID: SecretString("acc-1"), authMode: "chatgpt")

        let credSource = FakeCodexCredentialSource(results: [
            .success(credA),
            .failure(ReadFailure.unavailable(.credentialMissing))
        ])
        let transport = FakeCodexTransport(responses: [CodexUsageResponse(status: 401, body: Data())])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .authenticationRequired(remedy: "Open Codex to sign in, then refresh."))
        }

        XCTAssertEqual(credSource.observationCount, 2)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testNonAuthenticationFailureNeverReobservesOrRetries() async throws {
        let cred = CodexCredentialObservation(accessToken: SecretString("tok"), accountID: SecretString("acc"), authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [CodexUsageResponse(status: 500, body: Data())])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .transport("HTTP 500"))
        }

        XCTAssertEqual(credSource.observationCount, 1)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func test429WithValidFutureRetryAfterHeaderReturnsRateLimited() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let retryDeadline = now.addingTimeInterval(120)
        let clock = TestWallClock(now)

        let cred = CodexCredentialObservation(accessToken: SecretString("tok"), accountID: SecretString("acc"), authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [
            CodexUsageResponse(status: 429, body: Data(), retryAfter: retryDeadline)
        ])
        let reader = CodexUsageReader(credentialSource: credSource, transport: transport, clock: clock)

        do {
            _ = try await reader.read()
            XCTFail("Expected rateLimited error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .rateLimited(until: retryDeadline))
        }

        XCTAssertEqual(credSource.observationCount, 1)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func test429WithMissingOrUnusableHeaderThrowsInvalidPayload() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)

        let cred = CodexCredentialObservation(accessToken: SecretString("tok"), accountID: SecretString("acc"), authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [
            CodexUsageResponse(status: 429, body: Data(), retryAfter: nil) // missing or invalid deadline
        ])
        let reader = CodexUsageReader(credentialSource: credSource, transport: transport, clock: clock)

        do {
            _ = try await reader.read()
            XCTFail("Expected invalid payload error for unusable rate limit deadline")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .invalidPayload("codex rate limit deadline unusable"))
        }

        XCTAssertEqual(credSource.observationCount, 1)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testReaderErrorsAndDescriptionsNeverContainSecretSentinels() async throws {
        let tokenSentinel = "tok_sentinel_secret_do_not_leak_999"
        let accountSentinel = "acc_sentinel_target_account_888"

        let cred = CodexCredentialObservation(
            accessToken: SecretString(tokenSentinel),
            accountID: SecretString(accountSentinel),
            authMode: "chatgpt"
        )
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [CodexUsageResponse(status: 500, body: Data())])
        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected throw")
        } catch {
            let errorDesc = String(describing: error)
            XCTAssertFalse(errorDesc.contains(tokenSentinel), "Error description must not contain access token sentinel")
            XCTAssertFalse(errorDesc.contains(accountSentinel), "Error description must not contain account sentinel")
        }
    }

    func testCancellationIsPreserved() async throws {
        let cred = CodexCredentialObservation(accessToken: SecretString("tok"), accountID: SecretString("acc"), authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(results: [.failure(CancellationError())])
        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected throw")
        } catch is CancellationError {
            // Expected
        }
    }

    func testCodex429WithoutDeadlineKeepsThirtySecondRefreshFloor() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)
        let cred = CodexCredentialObservation(accessToken: SecretString("tok"), accountID: SecretString("acc"), authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [
            CodexUsageResponse(status: 429, body: Data(), retryAfter: nil)
        ])
        let reader = CodexUsageReader(credentialSource: credSource, transport: transport, clock: clock)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: SystemSleeper(),
            diagnostics: RecordingDiagnostics()
        )

        let firstResult = await coordinator.refreshOne(.codex, intent: .scheduled)
        guard case .completed(let stateAfterFirst) = firstResult else {
            return XCTFail("Expected .completed for first read, got \(firstResult)")
        }
        XCTAssertEqual(stateAfterFirst.lastFailure?.cause, .invalidPayload)

        clock.advance(by: 6)
        let userResult = await coordinator.refreshOne(.codex, intent: .userInitiated)
        let expectedFloor = now.addingTimeInterval(30)
        guard case .denied(let reason, _) = userResult else {
            return XCTFail("Expected .denied for user-initiated read inside 30s, got \(userResult)")
        }
        XCTAssertEqual(reason, .minimumInterval(until: expectedFloor))
    }

    func testCodex429WithoutDeadlineAfterCredentialRetryKeepsThirtySecondFloor() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(now)
        let credA = CodexCredentialObservation(accessToken: SecretString("tokA"), accountID: SecretString("acc"), authMode: "chatgpt")
        let credB = CodexCredentialObservation(accessToken: SecretString("tokB"), accountID: SecretString("acc"), authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [credA, credB])
        let transport = FakeCodexTransport(responses: [
            CodexUsageResponse(status: 401, body: Data()),
            CodexUsageResponse(status: 429, body: Data(), retryAfter: nil)
        ])
        let reader = CodexUsageReader(credentialSource: credSource, transport: transport, clock: clock)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: SystemSleeper(),
            diagnostics: RecordingDiagnostics()
        )

        let firstResult = await coordinator.refreshOne(.codex, intent: .scheduled)
        guard case .completed(let stateAfterFirst) = firstResult else {
            return XCTFail("Expected .completed for first read, got \(firstResult)")
        }
        XCTAssertEqual(stateAfterFirst.lastFailure?.cause, .invalidPayload)

        clock.advance(by: 6)
        let userResult = await coordinator.refreshOne(.codex, intent: .userInitiated)
        let expectedFloor = now.addingTimeInterval(30)
        guard case .denied(let reason, _) = userResult else {
            return XCTFail("Expected .denied for user-initiated read inside 30s, got \(userResult)")
        }
        XCTAssertEqual(reason, .minimumInterval(until: expectedFloor))
    }

    // MARK: - Free rate-limit resets

    private var resetCreditsFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-rate-limit-reset-credits.json")
        return try! Data(contentsOf: url)
    }

    func testUsage200AndResets200YieldsWindowsAndAvailableResets() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            responses: [CodexUsageResponse(status: 200, body: fixtureData)],
            resetResponses: [CodexUsageResponse(status: 200, body: resetCreditsFixtureData)]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled)

        XCTAssertFalse(reading.windows.isEmpty)
        XCTAssertFalse(reading.pools.isEmpty)
        XCTAssertNotNil(reading.credits)
        XCTAssertEqual(
            reading.freeResets,
            .available(expiries: [Date(timeIntervalSince1970: 1794004382.770)])
        )
    }

    func testResets500KeepsWindowsAndRecordsHTTP500() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            responses: [CodexUsageResponse(status: 200, body: fixtureData)],
            resetResponses: [CodexUsageResponse(status: 500, body: Data())]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled)

        XCTAssertFalse(reading.windows.isEmpty)
        XCTAssertEqual(reading.freeResets, .unreadable("HTTP 500"))
    }

    func testResets401KeepsWindowsRecordsHTTP401AndTakesNoSecondCredentialObservation() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            responses: [CodexUsageResponse(status: 200, body: fixtureData)],
            resetResponses: [CodexUsageResponse(status: 401, body: Data())]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled)

        XCTAssertFalse(reading.windows.isEmpty)
        XCTAssertEqual(reading.freeResets, .unreadable("HTTP 401"))
        XCTAssertEqual(credSource.observationCount, 1)
    }

    func testResetsThrowsTransportFailureRecordsUnreadableWithString() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            results: [.success(CodexUsageResponse(status: 200, body: fixtureData))],
            resetResults: [.failure(ReadFailure.transport("Network request failed: timed out (-1001)"))]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled)

        XCTAssertFalse(reading.windows.isEmpty)
        XCTAssertEqual(reading.freeResets, .unreadable("Network request failed: timed out (-1001)"))
    }

    func testResetsThrowsAuthenticationRequiredRecordsUnexpectedErrorAndNoCredentialAction() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            results: [.success(CodexUsageResponse(status: 200, body: fixtureData))],
            resetResults: [.failure(ReadFailure.authenticationRequired(remedy: "Sign in again"))]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled)

        XCTAssertFalse(reading.windows.isEmpty)
        XCTAssertEqual(reading.freeResets, .unreadable("Unexpected error"))
        XCTAssertEqual(credSource.observationCount, 1)
    }

    func testResetsThrowsCancellationErrorWhileTaskNotCancelledThrowsCancellationError() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            results: [.success(CodexUsageResponse(status: 200, body: fixtureData))],
            resetResults: [.failure(CancellationError())]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testCancelledWhileResetsSuspendedAndFakeReturns200ThrowsCancellationError() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [CodexUsageResponse(status: 200, body: fixtureData)])

        let startedLatch = AsyncLatch()
        let proceedLatch = AsyncLatch()

        transport.resetHandler = { _, _ in
            startedLatch.signal()
            await proceedLatch.wait()
            return CodexUsageResponse(status: 200, body: self.resetCreditsFixtureData)
        }

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let task = Task {
            try await reader.read(intent: .scheduled)
        }

        guard await startedLatch.wait(timeoutSeconds: 10.0) else {
            proceedLatch.signal()
            XCTFail("Timed out waiting for resets request to start")
            return
        }
        task.cancel()
        proceedLatch.signal()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testCancelledWhileResetsSuspendedAndFakeThrowsTransportThrowsCancellationError() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [CodexUsageResponse(status: 200, body: fixtureData)])

        let startedLatch = AsyncLatch()
        let proceedLatch = AsyncLatch()

        transport.resetHandler = { _, _ in
            startedLatch.signal()
            await proceedLatch.wait()
            throw ReadFailure.transport("Network request failed")
        }

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let task = Task {
            try await reader.read(intent: .scheduled)
        }

        guard await startedLatch.wait(timeoutSeconds: 10.0) else {
            proceedLatch.signal()
            XCTFail("Timed out waiting for resets request to start")
            return
        }
        task.cancel()
        proceedLatch.signal()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testCancelledBeforeResetStepCallsReadFreeResetsDirectlyThrowsCancellationError() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(responses: [])
        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)

        let start = ContinuousClock.now - .seconds(11)
        let runTask = Task { () throws -> FreeResets in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.readFreeResets(observation: cred, startedAt: start)
        }

        do {
            _ = try await runTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertTrue(transport.resetRequests.isEmpty)
    }

    func testResetsBodyRejectedRecordsUnreadableWithDecoderMessage() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            responses: [CodexUsageResponse(status: 200, body: fixtureData)],
            resetResponses: [CodexUsageResponse(status: 200, body: Data("not json".utf8))]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled)

        XCTAssertFalse(reading.windows.isEmpty)
        XCTAssertEqual(reading.freeResets, .unreadable("Invalid JSON"))
    }

    func testUsage500MakesNoResetCall() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            responses: [CodexUsageResponse(status: 500, body: Data())]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected transport error")
        } catch is ReadFailure {
            // Expected
        }
        XCTAssertEqual(transport.resetRequests.count, 0)
    }

    func testUsage200WithRejectedBodyMakesNoResetCall() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            responses: [CodexUsageResponse(status: 200, body: Data(#"{"invalid":"payload"}"#.utf8))]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected invalidPayload error")
        } catch is ReadFailure {
            // Expected
        }
        XCTAssertEqual(transport.resetRequests.count, 0)
    }

    func testUsage401ThenRetry200SendsBsTokenAndAccountToResets() async throws {
        let credA = CodexCredentialObservation(accessToken: SecretString("tokA"), accountID: SecretString("acc_different_account_A"), authMode: "chatgpt")
        let credB = CodexCredentialObservation(accessToken: SecretString("tokB"), accountID: SecretString("acc_synthetic_test_account_0001"), authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [credA, credB])
        let transport = FakeCodexTransport(
            responses: [
                CodexUsageResponse(status: 401, body: Data()),
                CodexUsageResponse(status: 200, body: fixtureData)
            ],
            resetResponses: [
                CodexUsageResponse(status: 200, body: resetCreditsFixtureData)
            ]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled)

        XCTAssertFalse(reading.windows.isEmpty)
        XCTAssertEqual(transport.resetRequests.count, 1)
        let first = try XCTUnwrap(transport.resetRequests.first)
        XCTAssertEqual(first.bearer.reveal(), "tokB")
        XCTAssertEqual(first.accountID.reveal(), "acc_synthetic_test_account_0001")
    }

    func testReadWithStartedAt10SecondsInPastSkipsResets() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            responses: [CodexUsageResponse(status: 200, body: fixtureData)],
            resetResponses: [CodexUsageResponse(status: 200, body: resetCreditsFixtureData)]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled, startedAt: ContinuousClock.now - .seconds(10))

        XCTAssertFalse(reading.windows.isEmpty)
        XCTAssertTrue(transport.resetRequests.isEmpty)
        XCTAssertEqual(reading.freeResets, .unreadable("Skipped: usage read took 10 s or more"))
    }

    func testReadWithStartedAt5SecondsInPastPerformsResets() async throws {
        let token = SecretString("tok-secret-123")
        let account = SecretString("acc_synthetic_test_account_0001")
        let cred = CodexCredentialObservation(accessToken: token, accountID: account, authMode: "chatgpt")
        let credSource = FakeCodexCredentialSource(credentials: [cred])
        let transport = FakeCodexTransport(
            responses: [CodexUsageResponse(status: 200, body: fixtureData)],
            resetResponses: [CodexUsageResponse(status: 200, body: resetCreditsFixtureData)]
        )

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read(intent: .scheduled, startedAt: ContinuousClock.now - .seconds(5))

        XCTAssertFalse(reading.windows.isEmpty)
        XCTAssertEqual(transport.resetRequests.count, 1)
    }
}
