import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

final class ClaudeFakeCredentialSource: ReadOnlyCredentialSource, @unchecked Sendable {
    private var responses: [Result<ObservedAccessCredential, Error>]
    private(set) var observationCount = 0
    private(set) var observedIntents: [Intent] = []

    init(credentials: [ObservedAccessCredential]) {
        self.responses = credentials.map { .success($0) }
    }

    init(results: [Result<ObservedAccessCredential, Error>]) {
        self.responses = results
    }

    func currentCredential(intent: Intent) throws -> ObservedAccessCredential {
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


final class ClaudeFakeTransport: ClaudeUsageTransport, @unchecked Sendable {
    private var responses: [Result<ClaudeUsageResponse, Error>]
    private(set) var requests: [SecretString] = []

    init(responses: [ClaudeUsageResponse]) {
        self.responses = responses.map { .success($0) }
    }

    init(results: [Result<ClaudeUsageResponse, Error>]) {
        self.responses = results
    }

    func getUsage(bearer: SecretString) async throws -> ClaudeUsageResponse {
        requests.append(bearer)
        guard !responses.isEmpty else {
            return ClaudeUsageResponse(status: 500, body: Data())
        }
        let next = responses.count == 1 ? responses[0] : responses.removeFirst()
        switch next {
        case .success(let resp): return resp
        case .failure(let err): throw err
        }
    }
}

final class ClaudeUsageReaderTests: XCTestCase {
    private let validBody = """
    {
        "five_hour": {
            "utilization": 30.0,
            "resets_at": "2026-08-21T18:00:00Z"
        }
    }
    """.data(using: .utf8)!

    func testDescriptorValues() {
        let credSource = ClaudeFakeCredentialSource(credentials: [])
        let transport = ClaudeFakeTransport(responses: [])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        XCTAssertEqual(reader.descriptor.provider, .claude)
        XCTAssertEqual(reader.descriptor.source.rawValue, "claude.oauth.usage")
        XCTAssertEqual(reader.descriptor.sourceDisplayName, "Claude OAuth")
        XCTAssertEqual(reader.descriptor.cost, .free)
        XCTAssertEqual(reader.descriptor.pollInterval, 300)
        XCTAssertEqual(reader.descriptor.minimumInterval, 30)
        XCTAssertEqual(reader.descriptor.presentation.compactLabel, "CL")
        XCTAssertEqual(reader.descriptor.presentation.displayName, "Claude")
    }

    func testSuccessful200ReturnsReadingWithoutProviderIdentity() async throws {
        let token = SecretString("tok_123")
        let cred = ObservedAccessCredential(accessToken: token, expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 200, body: validBody)])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read()

        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.windows[0].used.used, 30.0)
        XCTAssertEqual(reading.pools.count, 1)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests[0].reveal(), "tok_123")
    }

    func test429WithExplicitRetryAfterHeader() async throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let clock = TestWallClock(now)
        let retryDate = now.addingTimeInterval(196)

        let cred = ObservedAccessCredential(accessToken: SecretString("tok"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 429, body: Data(), retryAfter: retryDate)
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport, clock: clock)

        do {
            _ = try await reader.read()
            XCTFail("Expected rateLimited failure")
        } catch let ReadFailure.rateLimited(until) {
            XCTAssertEqual(until, retryDate)
        }
    }

    func test429WithoutRetryAfterFallsBackTo300Seconds() async throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let clock = TestWallClock(now)

        let cred = ObservedAccessCredential(accessToken: SecretString("tok"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 429, body: Data(), retryAfter: nil)
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport, clock: clock)

        do {
            _ = try await reader.read()
            XCTFail("Expected rateLimited failure")
        } catch let ReadFailure.rateLimited(until) {
            XCTAssertEqual(until, now.addingTimeInterval(300))
        }
    }

    func test403ReturnsAuthenticationRequiredWithoutSecondObservationOrRetry() async throws {
        let cred = ObservedAccessCredential(accessToken: SecretString("tok"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 403, body: Data())])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired failure")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }

        XCTAssertEqual(credSource.observationCount, 1, "403 must not trigger a second credential observation")
        XCTAssertEqual(transport.requests.count, 1, "403 must not retry the HTTP request")
    }

    func testNon200StatusMapsToTransportError() async throws {
        let cred = ObservedAccessCredential(accessToken: SecretString("tok"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 502, body: Data())])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(message) {
            XCTAssertEqual(message, "HTTP 502")
        }
    }

    func test204NoContentMapsToTransportError() async throws {
        let cred = ObservedAccessCredential(accessToken: SecretString("tok"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 204, body: Data())])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(message) {
            XCTAssertEqual(message, "HTTP 204")
        }
    }

    func testMissingCredentialPropagatesUnavailable() async throws {
        let credSource = ClaudeFakeCredentialSource(credentials: [])
        let transport = ClaudeFakeTransport(responses: [])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected unavailable failure")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .credentialMissing)
        }
    }

    func testNonReadFailureFromCredentialSourceMapsToSanitizedTransportError() async throws {
        struct CustomError: Error, CustomStringConvertible {
            var description: String { "secret_key_12345" }
        }
        let credSource = ClaudeFakeCredentialSource(results: [.failure(CustomError())])
        let transport = ClaudeFakeTransport(responses: [])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected transport failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Credential source failed", "Must use sanitized constant string without interpolating error")
            XCTAssertFalse(msg.contains("secret"))
        }
    }

    // MARK: - 401 Rule Tests

    func test401WithUnchangedFingerprintMakesOneHTTPRequestAndTwoObservations() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credA])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 401, body: Data())])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired failure")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must take second observation B to check for rotation")
        XCTAssertEqual(transport.requests.count, 1, "Must NOT send second HTTP request when fingerprint is unchanged")
    }

    func test401WithChangedFingerprintRetriesAndSucceeds() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credB])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 401, body: Data()),
            ClaudeUsageResponse(status: 200, body: validBody)
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)
        let reading = try await reader.read()

        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.windows[0].used.used, 30.0)
        XCTAssertEqual(credSource.observationCount, 2)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(transport.requests[0].reveal(), "tok_A")
        XCTAssertEqual(transport.requests[1].reveal(), "tok_B")
    }

    func test401ThenChangedFingerprintSecond401DoesNotConsumeThirdCredential() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)
        let credC = ObservedAccessCredential(accessToken: SecretString("tok_C"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credB, credC])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 401, body: Data()),
            ClaudeUsageResponse(status: 401, body: Data())
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired failure")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must not observe third credential C")
        XCTAssertEqual(transport.requests.count, 2, "Must not send more than two HTTP requests")
    }

    func test401ThenChangedFingerprintRetryYields429() async throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let clock = TestWallClock(now)
        let retryDate = now.addingTimeInterval(120)

        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credB])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 401, body: Data()),
            ClaudeUsageResponse(status: 429, body: Data(), retryAfter: retryDate)
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport, clock: clock)

        do {
            _ = try await reader.read()
            XCTFail("Expected rateLimited failure")
        } catch let ReadFailure.rateLimited(until) {
            XCTAssertEqual(until, retryDate)
        }

        XCTAssertEqual(credSource.observationCount, 2)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func test401ThenChangedFingerprintRetryYieldsThrownTransportError() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credB])
        let transport = ClaudeFakeTransport(results: [
            .success(ClaudeUsageResponse(status: 401, body: Data())),
            .failure(ReadFailure.transport("Connection reset"))
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected transport failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Connection reset")
        }

        XCTAssertEqual(credSource.observationCount, 2)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func test401ThenChangedFingerprintRetryYieldsInvalidPayload() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credB])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 401, body: Data()),
            ClaudeUsageResponse(status: 200, body: "{}".data(using: .utf8)!)
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected invalidPayload failure")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertTrue(msg.contains("Neither five_hour nor seven_day"))
        }

        XCTAssertEqual(credSource.observationCount, 2)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func test401ThenChangedFingerprintRetryYields503() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credB])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 401, body: Data()),
            ClaudeUsageResponse(status: 503, body: Data())
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected transport failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "HTTP 503", "Second failure must propagate as transport, not collapse to authRequired")
        }

        XCTAssertEqual(credSource.observationCount, 2)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func test401WhenSecondObservationThrowsReturnsAuthenticationRequired() async throws {
        struct TestError: Error {}
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(results: [
            .success(credA),
            .failure(TestError())
        ])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 401, body: Data())])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired failure")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must attempt observation B")
        XCTAssertEqual(transport.requests.count, 1, "Must not retry HTTP when observation B throws")
    }

    func testIntentIsThreadedToCredentialSource() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 200, body: validBody)])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        _ = try await reader.read(intent: .userInitiated)
        XCTAssertEqual(credSource.observedIntents, [.userInitiated])

        _ = try await reader.read(intent: .wake)
        XCTAssertEqual(credSource.observedIntents, [.userInitiated, .wake])

        _ = try await reader.read(intent: .scheduled)
        XCTAssertEqual(credSource.observedIntents, [.userInitiated, .wake, .scheduled])
    }

    func testAuthorizationNeededNotAskedPropagatesWithoutCollapsingToTransport() async throws {
        let credSource = ClaudeFakeCredentialSource(results: [
            .failure(ReadFailure.unavailable(.authorizationNeededNotAsked))
        ])
        let transport = ClaudeFakeTransport(responses: [])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected failure")
        } catch let ReadFailure.unavailable(unavail) {
            XCTAssertEqual(unavail, .authorizationNeededNotAsked)
        } catch {
            XCTFail("Expected ReadFailure.unavailable(.authorizationNeededNotAsked), got \(error)")
        }
    }

    func test401WhenSecondObservationThrowsAuthorizationNeededNotAskedPreservesState() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(results: [
            .success(credA),
            .failure(ReadFailure.unavailable(.authorizationNeededNotAsked))
        ])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 401, body: Data())])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected failure")
        } catch let ReadFailure.unavailable(unavail) {
            XCTAssertEqual(unavail, .authorizationNeededNotAsked, "Observation B ACL denial must remain authorizationNeededNotAsked, not collapse to authenticationRequired")
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must attempt observation B")
        XCTAssertEqual(transport.requests.count, 1, "Must not retry HTTP when observation B fails")
    }

    func test401WhenSecondObservationThrowsCredentialUnreadablePreservesState() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(results: [
            .success(credA),
            .failure(ReadFailure.unavailable(.credentialUnreadable))
        ])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 401, body: Data())])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected failure")
        } catch let ReadFailure.unavailable(unavail) {
            XCTAssertEqual(unavail, .credentialUnreadable, "Observation B unreadable failure must remain credentialUnreadable, not collapse to authenticationRequired")
        } catch {
            XCTFail("Expected ReadFailure.unavailable(.credentialUnreadable), got \(error)")
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must attempt observation B")
        XCTAssertEqual(transport.requests.count, 1, "Must not retry HTTP when observation B fails")
    }

    func test401WhenSecondObservationThrowsAuthorizationDeclinedPreservesState() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(results: [
            .success(credA),
            .failure(ReadFailure.unavailable(.authorizationDeclined))
        ])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 401, body: Data())])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected failure")
        } catch let ReadFailure.unavailable(unavail) {
            XCTAssertEqual(unavail, .authorizationDeclined, "Observation B decline must remain authorizationDeclined, not collapse to authenticationRequired")
        } catch {
            XCTFail("Expected ReadFailure.unavailable(.authorizationDeclined), got \(error)")
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must attempt observation B")
        XCTAssertEqual(transport.requests.count, 1, "Must not retry HTTP when observation B fails")
    }

    func test401WhenSecondObservationThrowsProviderBinaryMissingPreservesState() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(results: [
            .success(credA),
            .failure(ReadFailure.unavailable(.providerBinaryMissing))
        ])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 401, body: Data())])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected failure")
        } catch let ReadFailure.unavailable(unavail) {
            XCTAssertEqual(unavail, .providerBinaryMissing, "Observation B missing binary must remain providerBinaryMissing")
        } catch {
            XCTFail("Expected ReadFailure.unavailable(.providerBinaryMissing), got \(error)")
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must attempt observation B")
        XCTAssertEqual(transport.requests.count, 1, "Must not retry HTTP when observation B fails")
    }

    func test401WhenSecondObservationThrowsProviderSpawnFailedPreservesState() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(results: [
            .success(credA),
            .failure(ReadFailure.unavailable(.providerSpawnFailed("spawn failed with errno 13")))
        ])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 401, body: Data())])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected failure")
        } catch let ReadFailure.unavailable(unavail) {
            XCTAssertEqual(unavail, .providerSpawnFailed("spawn failed with errno 13"), "Observation B spawn failure must remain providerSpawnFailed")
        } catch {
            XCTFail("Expected ReadFailure.unavailable(.providerSpawnFailed), got \(error)")
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must attempt observation B")
        XCTAssertEqual(transport.requests.count, 1, "Must not retry HTTP when observation B fails")
    }

    func test401WhenSecondObservationThrowsTransportPreservesState() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(results: [
            .success(credA),
            .failure(ReadFailure.transport("CLI timeout after 3.0s"))
        ])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 401, body: Data())])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "CLI timeout after 3.0s", "Observation B transport failure must remain transport")
        } catch {
            XCTFail("Expected ReadFailure.transport, got \(error)")
        }

        XCTAssertEqual(credSource.observationCount, 2, "Must attempt observation B")
        XCTAssertEqual(transport.requests.count, 1, "Must not retry HTTP when observation B fails")
    }

    func testStaleTokenRejectedBy401IsNotResentOnSubsequentReadUntilFingerprintChanges() async throws {
        let credStale = ObservedAccessCredential(accessToken: SecretString("tok_stale"), expiresAt: nil)
        let credFresh = ObservedAccessCredential(accessToken: SecretString("tok_fresh"), expiresAt: nil)

        // Attempt 1: Observation A gets credStale, transport returns 401, Observation B gets credStale.
        // Attempt 2: Observation A gets credStale -> must throw authenticationRequired WITHOUT calling transport.
        // Attempt 3: Observation A gets credFresh -> must call transport with tok_fresh and succeed.
        let credSource = ClaudeFakeCredentialSource(credentials: [
            credStale, // Read 1: obsA
            credStale, // Read 1: obsB (same fingerprint -> 401 failure)
            credStale, // Read 2: obsA (stale fingerprint)
            credFresh  // Read 3: obsA (fresh fingerprint)
        ])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 401, body: Data()), // for Read 1
            ClaudeUsageResponse(status: 200, body: validBody) // for Read 3
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        // 1. First read sends stale token and gets rejected with 401
        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired failure")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 1, "First attempt makes 1 HTTP call")
        XCTAssertEqual(transport.requests[0].reveal(), "tok_stale")

        // 2. Second read has same rejected token -> must throw authenticationRequired with ZERO network calls
        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired failure on rejected fingerprint")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 1, "Second read with rejected fingerprint must make NO network call")

        // 3. Third read has new fingerprint -> attempts network call and succeeds
        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(transport.requests.count, 2, "Third read with new fingerprint must make network call")
        XCTAssertEqual(transport.requests[1].reveal(), "tok_fresh")
    }

    func testStaleTokenRejectedBy403IsNotResentOnSubsequentReadUntilFingerprintChanges() async throws {
        let credStale = ObservedAccessCredential(accessToken: SecretString("tok_403"), expiresAt: nil)
        let credFresh = ObservedAccessCredential(accessToken: SecretString("tok_fresh"), expiresAt: nil)

        let credSource = ClaudeFakeCredentialSource(credentials: [
            credStale, // Read 1: obsA (403 has no obsB)
            credStale, // Read 2: obsA (stale fingerprint)
            credFresh  // Read 3: obsA (fresh fingerprint)
        ])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 403, body: Data()), // for Read 1
            ClaudeUsageResponse(status: 200, body: validBody) // for Read 3
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        // 1. First read gets 403
        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired failure")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 1)

        // 2. Second read with same token must not make network call
        do {
            _ = try await reader.read()
            XCTFail("Expected authenticationRequired failure on rejected fingerprint")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 1, "Second read with rejected fingerprint must make NO network call")

        // 3. Third read with fresh token succeeds
        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(transport.requests[1].reveal(), "tok_fresh")
    }

    func testUserInitiatedReadBypassesRejectedFingerprintGateExactlyOncePerAuthenticationEpisode() async throws {
        let credStale = ObservedAccessCredential(accessToken: SecretString("tok_stale"), expiresAt: nil)
        let credFresh = ObservedAccessCredential(accessToken: SecretString("tok_fresh"), expiresAt: nil)

        let credSource = ClaudeFakeCredentialSource(credentials: [
            credStale, // Read 1 (scheduled): obsA
            credStale, // Read 1 (scheduled): obsB (same fingerprint -> 401 failure)
            credStale, // Read 2 (scheduled): obsA (suppressed)
            credStale, // Read 3 (userInitiated): obsA (bypasses gate!)
            credStale, // Read 3 (userInitiated): obsB (same fingerprint -> 401 failure)
            credStale, // Read 4 (userInitiated): obsA (bypass already spent -> suppressed!)
            credStale, // Read 5 (scheduled): obsA (suppressed)
            credFresh  // Read 6 (scheduled): obsA (fresh token -> succeeds)
        ])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 401, body: Data()), // Read 1
            ClaudeUsageResponse(status: 401, body: Data()), // Read 3 (user-initiated bypass)
            ClaudeUsageResponse(status: 200, body: validBody) // Read 6
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        // 1. Initial scheduled read fails with 401
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected authenticationRequired failure")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 1, "Initial read makes 1 network call")

        // 2. Subsequent scheduled read is suppressed by fingerprint gate
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected authenticationRequired failure on rejected fingerprint")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 1, "Scheduled read makes zero network calls")

        // 3. User-initiated read bypasses fingerprint gate and makes network call
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected authenticationRequired failure after 401 response")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 2, "First user-initiated read must bypass fingerprint gate and make network call")

        // 4. Second user-initiated read on same rejected fingerprint is suppressed (bypass already spent)
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected authenticationRequired failure on spent bypass")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 2, "Second user-initiated read makes zero network calls")

        // 5. Subsequent scheduled read is still suppressed
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected authenticationRequired failure on rejected fingerprint")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 2, "Scheduled read makes zero network calls")

        // 6. Token rotates to fresh token; read succeeds and clears rejection
        let reading = try await reader.read(intent: .scheduled)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(transport.requests.count, 3, "Fresh token read makes network call")
        XCTAssertEqual(transport.requests[2].reveal(), "tok_fresh")
    }

    func testWhenCredentialARejectedAndChangedCredentialBAlsoRejectedNextScheduledReadMakesZeroNetworkCalls() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)

        let credSource = ClaudeFakeCredentialSource(credentials: [
            credA, // Read 1: obsA
            credB, // Read 1: obsB (changed fingerprint -> retries with tok_B)
            credB  // Read 2: obsA (should be suppressed because B was the last rejected fingerprint!)
        ])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 401, body: Data()), // for tok_A
            ClaudeUsageResponse(status: 401, body: Data())  // for tok_B
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        // Read 1: Credential A rejected with 401, reader takes obsB (credB), retries tok_B, gets 401
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected authenticationRequired failure")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 2, "Read 1 attempts tok_A then retries tok_B")
        XCTAssertEqual(transport.requests[0].reveal(), "tok_A")
        XCTAssertEqual(transport.requests[1].reveal(), "tok_B")

        // Read 2 (scheduled): credB is read. It must match the LAST rejected fingerprint (B) and make ZERO network calls
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected authenticationRequired failure on rejected fingerprint B")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 2, "Next scheduled read with credential B must make ZERO network calls")
    }

    func testP1TransportThrowDuringUserBypassDoesNotWedgeNextUserRead() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)

        // 1. Scheduled A -> 403 (records rejection of A, bypass unspent)
        // 2. User A -> transport throw (non-auth error: must leave bypass unspent!)
        // 3. Scheduled A -> locally suppressed (0 network calls)
        // 4. User A -> MUST make network call (bypass still available!), succeeds with 200
        let credSource = ClaudeFakeCredentialSource(credentials: [
            credA, // Read 1: scheduled obsA
            credA, // Read 2: user obsA
            credA, // Read 3: scheduled obsA (suppressed)
            credA  // Read 4: user obsA (allowed!)
        ])
        let transport = ClaudeFakeTransport(results: [
            .success(ClaudeUsageResponse(status: 403, body: Data())), // Read 1
            .failure(ReadFailure.transport("Mock transport failure")), // Read 2
            .success(ClaudeUsageResponse(status: 200, body: validBody)) // Read 4
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        // 1. Scheduled A -> 403
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected 403 auth required")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 1)

        // 2. User A -> transport throws
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Mock transport failure")
        }
        XCTAssertEqual(transport.requests.count, 2)

        // 3. Scheduled A -> suppressed without network call
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected auth required on rejected fingerprint")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 2, "Scheduled read must make ZERO network calls")

        // 4. User A -> must NOT be suppressed by P1 wedge! Must reach network!
        let reading = try await reader.read(intent: .userInitiated)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(transport.requests.count, 3, "User read after transport throw must make network call")
    }

    func testP1HTTP429DuringUserBypassDoesNotWedgeNextUserRead() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)

        // 1. Scheduled A -> 403
        // 2. User A -> 429 rate limited (non-auth: must leave bypass unspent!)
        // 3. Scheduled A -> suppressed
        // 4. User A -> must make network call
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credA, credA, credA])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 403, body: Data()), // Read 1
            ClaudeUsageResponse(status: 429, body: Data()), // Read 2
            ClaudeUsageResponse(status: 200, body: validBody) // Read 4
        ])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        // 1. Scheduled A -> 403
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected auth required")
        } catch is ReadFailure {}
        XCTAssertEqual(transport.requests.count, 1)

        // 2. User A -> 429
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected rate limited")
        } catch is ReadFailure {}
        XCTAssertEqual(transport.requests.count, 2)

        // 3. Scheduled A -> suppressed
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected auth required")
        } catch is ReadFailure {}
        XCTAssertEqual(transport.requests.count, 2)

        // 4. User A -> allowed!
        let reading = try await reader.read(intent: .userInitiated)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(transport.requests.count, 3)
    }

    func testP1HTTP500DuringUserBypassDoesNotWedgeNextUserRead() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)

        // 1. Scheduled A -> 403
        // 2. User A -> 500 server error (non-auth: must leave bypass unspent!)
        // 3. Scheduled A -> suppressed
        // 4. User A -> must make network call
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credA, credA, credA])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 403, body: Data()), // Read 1
            ClaudeUsageResponse(status: 500, body: Data()), // Read 2
            ClaudeUsageResponse(status: 200, body: validBody) // Read 4
        ])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        // 1. Scheduled A -> 403
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected auth required")
        } catch is ReadFailure {}
        XCTAssertEqual(transport.requests.count, 1)

        // 2. User A -> 500
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected transport failure")
        } catch is ReadFailure {}
        XCTAssertEqual(transport.requests.count, 2)

        // 3. Scheduled A -> suppressed
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected auth required")
        } catch is ReadFailure {}
        XCTAssertEqual(transport.requests.count, 2)

        // 4. User A -> allowed!
        let reading = try await reader.read(intent: .userInitiated)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(transport.requests.count, 3)
    }

    func testP2UserReadARejectedThenBRejectedMarksBypassSpentForSubsequentUserRead() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)

        // Read 1: Scheduled A -> 403
        // Read 2: User A -> 401, changed obsB -> 401 (ends user attempt with B rejected; bypass MUST be spent!)
        // Read 3: Later User read with credB -> MUST make ZERO network calls (bypass already spent)
        let credSource = ClaudeFakeCredentialSource(credentials: [
            credA, // Read 1 (scheduled): obsA
            credA, // Read 2 (userInitiated): obsA -> 401
            credB, // Read 2 (userInitiated): obsB -> 401 retry
            credB  // Read 3 (userInitiated): obsA (should be suppressed, 0 network calls!)
        ])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 403, body: Data()), // Read 1 (tok_A)
            ClaudeUsageResponse(status: 401, body: Data()), // Read 2 (tok_A)
            ClaudeUsageResponse(status: 401, body: Data())  // Read 2 retry (tok_B)
        ])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        // 1. Scheduled A -> 403
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected auth failure")
        } catch is ReadFailure {}
        XCTAssertEqual(transport.requests.count, 1)

        // 2. User A -> 401 -> retry B -> 401
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected auth failure")
        } catch is ReadFailure {}
        XCTAssertEqual(transport.requests.count, 3, "User read tried tok_A then tok_B")

        // 3. Later User read with credB -> must be suppressed!
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected auth failure on spent bypass")
        } catch let ReadFailure.authenticationRequired(remedy) {
            XCTAssertEqual(remedy, "Sign in with Claude Code")
        }
        XCTAssertEqual(transport.requests.count, 3, "Subsequent user read on B must make ZERO network calls")
    }

    func testSequence3ARejectedThenBRejectedThenCredentialRotatesToCMakesNetworkCall() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)
        let credC = ObservedAccessCredential(accessToken: SecretString("tok_C"), expiresAt: nil)

        // Read 1: Scheduled A -> 403
        // Read 2: User A -> 401 -> retry B -> 401
        // Read 3: Scheduled C -> rotates to C -> MUST make network call
        let credSource = ClaudeFakeCredentialSource(credentials: [
            credA, // Read 1
            credA, // Read 2: obsA
            credB, // Read 2: obsB
            credC  // Read 3: obsA (fresh token C)
        ])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 403, body: Data()), // Read 1
            ClaudeUsageResponse(status: 401, body: Data()), // Read 2
            ClaudeUsageResponse(status: 401, body: Data()), // Read 2 retry
            ClaudeUsageResponse(status: 200, body: validBody) // Read 3
        ])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        _ = try? await reader.read(intent: .scheduled)
        _ = try? await reader.read(intent: .userInitiated)
        XCTAssertEqual(transport.requests.count, 3)

        // Read 3: Credential C succeeds
        let reading = try await reader.read(intent: .scheduled)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(transport.requests.count, 4, "Credential C must make network call")
        XCTAssertEqual(transport.requests[3].reveal(), "tok_C")
    }

    func testSequence4DifferentFingerprintClearsRecordSoReturningToPreviousCredentialIsNotSuppressed() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credC = ObservedAccessCredential(accessToken: SecretString("tok_C"), expiresAt: nil)

        // 1. A recorded and spent: Scheduled A -> 403, User A -> 403 (bypass spent)
        // 2. Credential rotates to C: Scheduled C -> gate sees C != A, CLEARS record for A!
        //    Transport returns 429 so rejectedStore.clear() is NOT called.
        // 3. Credentials return to A: Scheduled A -> must NOT be suppressed by the old dead record A!
        let credSource = ClaudeFakeCredentialSource(credentials: [
            credA, // Read 1: scheduled A
            credA, // Read 2: user A
            credC, // Read 3: scheduled C (clears old record A at gate)
            credA  // Read 4: scheduled A (makes network call because old record A was cleared at gate)
        ])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 403, body: Data()), // Read 1
            ClaudeUsageResponse(status: 403, body: Data()), // Read 2
            ClaudeUsageResponse(status: 429, body: Data()), // Read 3 (C returns 429, does NOT call clear())
            ClaudeUsageResponse(status: 200, body: validBody)  // Read 4 (A makes network call!)
        ])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        _ = try? await reader.read(intent: .scheduled)
        _ = try? await reader.read(intent: .userInitiated)
        XCTAssertEqual(transport.requests.count, 2)

        // Read 3 with C returns 429
        do {
            _ = try await reader.read(intent: .scheduled)
            XCTFail("Expected rate limited")
        } catch is ReadFailure {}
        XCTAssertEqual(transport.requests.count, 3)

        // Read 4 with A returning: must make network call!
        _ = try await reader.read(intent: .scheduled)
        XCTAssertEqual(transport.requests.count, 4, "Returning to A must make network call because record A was cleared")
        XCTAssertEqual(transport.requests[3].reveal(), "tok_A")
    }

    // MARK: - Native Field Notes Transitions & Characterization

    @MainActor
    func testClaudeTransitionThroughCoordinatorIntoProjectionWithInactiveSession() async throws {
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let bodySessionAndWeekly = """
        {
            "five_hour": {
                "utilization": 0.0,
                "resets_at": "2026-08-21T18:00:00Z"
            },
            "seven_day": {
                "utilization": 45.0,
                "resets_at": "2026-08-28T18:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let bodyWeeklyOnly = """
        {
            "seven_day": {
                "utilization": 50.0,
                "resets_at": "2026-08-28T18:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let cred = ObservedAccessCredential(accessToken: SecretString("tok_claude"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 200, body: bodySessionAndWeekly),
            ClaudeUsageResponse(status: 200, body: bodyWeeklyOnly),
            ClaudeUsageResponse(status: 401, body: Data())
        ])

        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: wallClock,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )

        // -------------------------------------------------------------
        // Step 1: Active 0% session + 45% weekly
        // -------------------------------------------------------------
        await coordinator.refresh(.claude, intent: .userInitiated)
        let states1 = await coordinator.states()
        statusItem.updateUI(states: states1)

        let providers1 = statusItem.popoverProviders()
        XCTAssertEqual(providers1.count, 1)
        let p1 = providers1[0]
        XCTAssertEqual(p1.provider, ProviderID.claude)
        XCTAssertEqual(p1.coreWindows.count, 2)
        guard case .active(let winSession) = p1.coreWindows[0] else {
            return XCTFail("Expected active session window row")
        }
        XCTAssertEqual(winSession.used.used, 0.0, "0% session must be preserved as active zero")
        XCTAssertNil(UsageColorBand.severityBadgeText(for: winSession.used.used))
        XCTAssertTrue(p1.secondaryPools.isEmpty)
        XCTAssertEqual(p1.headerAgeText, "Updated less than 1m ago")

        // -------------------------------------------------------------
        // Step 2: Weekly-only -> showsInactiveSessionWhenAbsent emits inactive session
        // -------------------------------------------------------------
        wallClock.advance(by: 35)
        await coordinator.refresh(.claude, intent: .userInitiated)
        let states2 = await coordinator.states()
        statusItem.updateUI(states: states2)

        let providers2 = statusItem.popoverProviders()
        let p2 = providers2[0]
        XCTAssertEqual(p2.coreWindows.count, 2)
        guard case .inactiveSession(let inactivePool) = p2.coreWindows[0] else {
            return XCTFail("Expected inactive session row for absent five_hour limit on Claude")
        }
        XCTAssertEqual(inactivePool.rawValue, "claude.subscription")
        guard case .active(let winWeekly) = p2.coreWindows[1] else {
            return XCTFail("Expected active weekly window row")
        }
        XCTAssertEqual(winWeekly.used.used, 50.0)

        // -------------------------------------------------------------
        // Step 3: Terminal failure (401 auth required) -> withdraw numbers
        // -------------------------------------------------------------
        wallClock.advance(by: 65)
        await coordinator.refresh(.claude, intent: .userInitiated)
        let states3 = await coordinator.states()
        statusItem.updateUI(states: states3)

        let providers3 = statusItem.popoverProviders()
        let p3 = providers3[0]
        XCTAssertNotNil(p3.statusBlock)
        XCTAssertTrue(p3.coreWindows.isEmpty, "Core windows must be withdrawn on terminal failure")
        XCTAssertEqual(p3.headerAgeText, "Last successful read 1m ago")
    }

    /// Characterization test (outside acceptance regression suite, documenting defect boundary):
    /// Claude decoder ignores unrecognized limits in JSON payload rather than rejecting the payload.
    /// This documents the existing boundary; a future scoped-limit fix must replace it with a
    /// failing-before/green-after production regression.
    func testCharacterizationClaudeReaderIgnoresUnknownExtraLimitFieldDefectBoundary() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QF_CHARACTERIZATION"] == "1", "Known-gap characterisation, not acceptance")
        let payloadWithExtraLimit = """
        {
            "five_hour": {
                "utilization": 20.0,
                "resets_at": "2026-08-21T18:00:00Z"
            },
            "unrecognized_ten_hour": {
                "utilization": 80.0,
                "resets_at": "2026-08-22T04:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let cred = ObservedAccessCredential(accessToken: SecretString("tok_char"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 200, body: payloadWithExtraLimit)
        ])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        let reading = try await reader.read(intent: .userInitiated)
        // Defect boundary: reader succeeds and returns only the recognized five_hour window, silently ignoring unrecognized_ten_hour
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.windows[0].period, .session)
    }

    func testMalformedExtraUsageThrowsDecoderDetail() async {
        let token = SecretString("tok_123")
        let cred = ObservedAccessCredential(accessToken: token, expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let malformedBody = """
        {
            "five_hour": { "utilization": 30.0, "resets_at": "2026-08-21T18:00:00Z" },
            "extra_usage": { "is_enabled": "not_a_bool" }
        }
        """.data(using: .utf8)!
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 200, body: malformedBody)])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected reader to throw")
        } catch let ReadFailure.invalidPayload(detail) {
            XCTAssertEqual(detail, ClaudeUsageDecoder.extraUsageInvalidEnabledDetail)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDuplicateKeyThrowsDecoderDetail() async {
        let token = SecretString("tok_123")
        let cred = ObservedAccessCredential(accessToken: token, expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [cred])
        let duplicateBody = """
        {
            "five_hour": { "utilization": 30.0, "resets_at": "2026-08-21T18:00:00Z" },
            "extra_usage": { "is_enabled": false, "is_enabled": true }
        }
        """.data(using: .utf8)!
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 200, body: duplicateBody)])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        do {
            _ = try await reader.read()
            XCTFail("Expected reader to throw")
        } catch let ReadFailure.invalidPayload(detail) {
            XCTAssertEqual(detail, ClaudeUsageDecoder.duplicateKeyDetail)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}

/// v1.3 Settings, slice 1, Task 3: a read cancelled by switching Claude off starts no new account work.
/// The coordinator discards the result either way; these checks stop the reader observing the credential
/// or sending a request after the cancellation (plan `2026-11-04-v1.3-settings-slice-1.md`).
extension ClaudeUsageReaderTests {
    /// Cancels the task it runs in on the first call, then answers 401, so the reader reaches its retry branch
    /// already cancelled.
    private final class CancellingTransport: ClaudeUsageTransport, @unchecked Sendable {
        private(set) var callCount = 0

        func getUsage(bearer: SecretString) async throws -> ClaudeUsageResponse {
            callCount += 1
            if callCount == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            return ClaudeUsageResponse(status: 401, body: Data())
        }
    }

    /// Cancels the task it runs in during the second observation, then returns a changed credential, so only the
    /// check before request B stands between the reader and a retry (Codex F2 on Tasks 1-3, 6 Nov 2026).
    private final class CancelsOnSecondObservation: ReadOnlyCredentialSource, @unchecked Sendable {
        private(set) var observationCount = 0

        func currentCredential(intent: Intent) throws -> ObservedAccessCredential {
            observationCount += 1
            if observationCount == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            return ObservedAccessCredential(accessToken: SecretString("tok_\(observationCount)"), expiresAt: nil)
        }
    }

    func testClaude401RetryStopsWhenCancelledDuringObservationB() async throws {
        let credSource = CancelsOnSecondObservation()
        let transport = ClaudeFakeTransport(responses: [
            ClaudeUsageResponse(status: 401, body: Data()),
            ClaudeUsageResponse(status: 200, body: validBody),
        ])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        let threwCancellation = await Task { () -> Bool in
            do { _ = try await reader.read(intent: .scheduled); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value

        XCTAssertTrue(threwCancellation)
        XCTAssertEqual(credSource.observationCount, 2)
        XCTAssertEqual(transport.requests.count, 1, "request B must not be sent after cancellation")
    }

    func testClaudeReadCancelledBeforeEntryObservesNothing() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA])
        let transport = ClaudeFakeTransport(responses: [ClaudeUsageResponse(status: 200, body: validBody)])
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        let threwCancellation = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try await reader.read(intent: .scheduled); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value

        XCTAssertTrue(threwCancellation)
        XCTAssertEqual(credSource.observationCount, 0)
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testClaude401RetryStopsWhenCancelled() async throws {
        let credA = ObservedAccessCredential(accessToken: SecretString("tok_A"), expiresAt: nil)
        let credB = ObservedAccessCredential(accessToken: SecretString("tok_B"), expiresAt: nil)
        let credSource = ClaudeFakeCredentialSource(credentials: [credA, credB])
        let transport = CancellingTransport()
        let reader = ClaudeUsageReader(credentialSource: credSource, transport: transport)

        let threwCancellation = await Task { () -> Bool in
            do { _ = try await reader.read(intent: .scheduled); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value

        XCTAssertTrue(threwCancellation)
        XCTAssertEqual(credSource.observationCount, 1, "observation B must not run after cancellation")
        XCTAssertEqual(transport.callCount, 1, "request B must not be sent after cancellation")
    }
}
