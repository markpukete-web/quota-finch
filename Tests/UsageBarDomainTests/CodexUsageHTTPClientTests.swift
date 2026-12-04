import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

private final class CodexMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requestHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var chunkStreamHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, [Data]))?
    nonisolated(unsafe) static var streamHoldOpenHandler: (@Sendable (URLRequest) throws -> HTTPURLResponse)?
    nonisolated(unsafe) static var bytesEmitted = 0
    nonisolated(unsafe) static var chunksEmitted = 0
    nonisolated(unsafe) static var stopLoadingCalled = false
    nonisolated(unsafe) static var isCancelled = false
    nonisolated(unsafe) static var requestReceivedExp: XCTestExpectation?

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        if let holdOpen = CodexMockURLProtocol.streamHoldOpenHandler {
            do {
                let response = try holdOpen(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                CodexMockURLProtocol.requestReceivedExp?.fulfill()
                // Do not finish loading: keep stream open to test task cancellation
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }

        if let streamHandler = CodexMockURLProtocol.chunkStreamHandler {
            do {
                let (response, chunks) = try streamHandler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

                for chunk in chunks {
                    if CodexMockURLProtocol.isCancelled { break }
                    CodexMockURLProtocol.bytesEmitted += chunk.count
                    CodexMockURLProtocol.chunksEmitted += 1
                    client?.urlProtocol(self, didLoad: chunk)
                    Thread.sleep(forTimeInterval: 0.005)
                }
                if !CodexMockURLProtocol.isCancelled {
                    client?.urlProtocolDidFinishLoading(self)
                }
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }

        guard let handler = CodexMockURLProtocol.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        CodexMockURLProtocol.stopLoadingCalled = true
        CodexMockURLProtocol.isCancelled = true
    }
}

final class CodexUsageHTTPClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        CodexMockURLProtocol.requestHandler = nil
        CodexMockURLProtocol.chunkStreamHandler = nil
        CodexMockURLProtocol.streamHoldOpenHandler = nil
        CodexMockURLProtocol.bytesEmitted = 0
        CodexMockURLProtocol.chunksEmitted = 0
        CodexMockURLProtocol.stopLoadingCalled = false
        CodexMockURLProtocol.isCancelled = false
        CodexMockURLProtocol.requestReceivedExp = nil
    }

    override func tearDown() {
        CodexMockURLProtocol.requestHandler = nil
        CodexMockURLProtocol.chunkStreamHandler = nil
        CodexMockURLProtocol.streamHoldOpenHandler = nil
        super.tearDown()
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CodexMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testSessionConfigurationIsEphemeralWithoutStorage() {
        let client = CodexUsageHTTPClient()
        let config = client.session.configuration

        XCTAssertNil(config.httpCookieStorage, "Cookie storage must be nil")
        XCTAssertNil(config.urlCache, "URL cache must be nil")
        XCTAssertNil(config.urlCredentialStorage, "Credential storage must be nil")
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertFalse(client.session === URLSession.shared, "Must not use URLSession.shared")
    }

    func testURLValidationTableTest() {
        let invalidURLs: [(String, String)] = [
            ("http://chatgpt.com/backend-api/wham/usage", "Bad scheme http"),
            ("https://chat.openai.com/backend-api/wham/usage", "Wrong host chat.openai.com"),
            ("https://evil.chatgpt.com/backend-api/wham/usage", "Subdomain evil.chatgpt.com"),
            ("https://user:pass@chatgpt.com/backend-api/wham/usage", "User info present"),
            ("https://chatgpt.com:443/backend-api/wham/usage", "Explicit port 443"),
            ("https://chatgpt.com:8443/backend-api/wham/usage", "Explicit port 8443"),
            ("https://chatgpt.com/backend-api/other", "Wrong path"),
            ("https://chatgpt.com/backend-api/wham/usage/", "Trailing slash path"),
            ("https://chatgpt.com/backend-api/wham/usage?mode=other", "Query parameter present"),
            ("https://chatgpt.com/backend-api/wham/usage#fragment", "Fragment present"),
            ("https://chatgpt.com/backend-api/wham/%75sage", "Percent-encoded path"),
        ]

        for (urlString, label) in invalidURLs {
            guard let url = URL(string: urlString) else {
                XCTFail("Failed to construct URL for \(urlString)")
                continue
            }
            XCTAssertThrowsError(try CodexUsageHTTPClient.validateURL(url), "URL validation must reject: \(label)") { error in
                guard case ReadFailure.transport = error else {
                    XCTFail("Expected transport error for \(label), got \(error)")
                    return
                }
            }
        }

        // Exact canonical URL must succeed
        let canonicalURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
        XCTAssertNoThrow(try CodexUsageHTTPClient.validateURL(canonicalURL), "Canonical URL must succeed")
    }

    func testMethodValidationRejectsNonGET() {
        XCTAssertNoThrow(try CodexUsageHTTPClient.validateMethod("GET"))
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateMethod("POST"))
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateMethod("PUT"))
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateMethod("DELETE"))
    }

    func testURLValidationNeverReflectsSensitiveSentinelInError() {
        // Path sentinel
        let pathSentinel = "account-sentinel-7831"
        let pathSentinelURL = URL(string: "https://chatgpt.com/backend-api/wham/\(pathSentinel)")!
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateURL(pathSentinelURL)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Invalid URL path")
            XCTAssertFalse(msg.contains(pathSentinel), "Error message must never reflect URL path sentinel")
        }

        // Scheme sentinel
        let schemeSentinel = "sentinel-scheme"
        let schemeSentinelURL = URL(string: "\(schemeSentinel)://chatgpt.com/backend-api/wham/usage")!
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateURL(schemeSentinelURL)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Invalid URL scheme")
            XCTAssertFalse(msg.contains(schemeSentinel), "Error message must never reflect URL scheme sentinel")
        }

        // Host sentinel
        let hostSentinel = "sentinel-host.chatgpt.com"
        let hostSentinelURL = URL(string: "https://\(hostSentinel)/backend-api/wham/usage")!
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateURL(hostSentinelURL)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Invalid URL host")
            XCTAssertFalse(msg.contains(hostSentinel), "Error message must never reflect URL host sentinel")
        }
    }

    func testMethodValidationNeverReflectsSensitiveSentinelInError() {
        let sentinel = "METHOD_SENTINEL_9942"
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateMethod(sentinel)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Invalid HTTP method")
            XCTAssertFalse(msg.contains(sentinel), "Error message must never reflect method sentinel")
        }
    }

    func testContentTypeValidation() {
        // 1. Valid application/json
        let resp200Json = HTTPURLResponse(
            url: CodexUsageHTTPClient.defaultEndpoint,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        XCTAssertNoThrow(try CodexUsageHTTPClient.validateContentType(httpResponse: resp200Json))

        // 2. Valid with parameters (charset)
        let resp200Charset = HTTPURLResponse(
            url: CodexUsageHTTPClient.defaultEndpoint,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json; charset=utf-8"]
        )!
        XCTAssertNoThrow(try CodexUsageHTTPClient.validateContentType(httpResponse: resp200Charset))

        // 3. Missing Content-Type
        let respMissing = HTTPURLResponse(
            url: CodexUsageHTTPClient.defaultEndpoint,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [:]
        )!
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateContentType(httpResponse: respMissing)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Missing Content-Type header")
        }

        // 4. Substring matches like application/jsonp must be rejected
        let respJsonp = HTTPURLResponse(
            url: CodexUsageHTTPClient.defaultEndpoint,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/jsonp"]
        )!
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateContentType(httpResponse: respJsonp)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Invalid Content-Type header")
        }

        // 5. Text/plain with note=application/json must be rejected
        let respTextPlainNote = HTTPURLResponse(
            url: CodexUsageHTTPClient.defaultEndpoint,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain; note=application/json"]
        )!
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateContentType(httpResponse: respTextPlainNote)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Invalid Content-Type header")
        }

        // 6. Header containing sensitive sentinel must NOT be reflected in the error
        let sentinelAccount = "acc_sensitive_sentinel_xyz"
        let respSensitive = HTTPURLResponse(
            url: CodexUsageHTTPClient.defaultEndpoint,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain; account=\(sentinelAccount)"]
        )!
        XCTAssertThrowsError(try CodexUsageHTTPClient.validateContentType(httpResponse: respSensitive)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Invalid Content-Type header")
            XCTAssertFalse(msg.contains(sentinelAccount), "Must never echo sensitive header value in error")
        }
    }

    func testRedirectRefusalIntegrationThroughGetUsage() async throws {
        CodexMockURLProtocol.requestHandler = { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://evil.com/leak"]
            )!
            return (resp, Data())
        }

        let client = CodexUsageHTTPClient(customSession: makeMockSession())
        let resp = try await client.getUsage(bearer: SecretString("tok"), accountID: SecretString("acc"))
        XCTAssertEqual(resp.status, 302, "Must receive 302 directly without following redirect")
    }

    func testGetUsageSuccessfulRequestAndHeaders() async throws {
        let expectedToken = "secret-access-token-999"
        let expectedAccountID = "acc-target-888"
        let responseBody = """
        {
            "rate_limit": {}
        }
        """.data(using: .utf8)!

        CodexMockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedToken)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), expectedAccountID)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Usage-bar")

            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, responseBody)
        }

        let client = CodexUsageHTTPClient(customSession: makeMockSession())
        let resp = try await client.getUsage(
            bearer: SecretString(expectedToken),
            accountID: SecretString(expectedAccountID)
        )

        XCTAssertEqual(resp.status, 200)
        XCTAssertEqual(resp.body, responseBody)
    }

    func testOversizedResponseBodyCancelledBeforeAppend() async throws {
        // Offer chunks: 40KB then 30KB. Total prospective = 70KB >= 65536 bytes.
        let chunk1 = Data(repeating: 0x41, count: 40 * 1024)
        let chunk2 = Data(repeating: 0x42, count: 30 * 1024)

        CodexMockURLProtocol.chunkStreamHandler = { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, [chunk1, chunk2])
        }

        final class ByteCountBox: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [Int] = []
            func append(_ count: Int) {
                lock.lock()
                defer { lock.unlock() }
                counts.append(count)
            }
            var values: [Int] {
                lock.lock()
                defer { lock.unlock() }
                return counts
            }
        }

        let box = ByteCountBox()
        let client = CodexUsageHTTPClient(
            customSession: makeMockSession(),
            onAccumulatedBytes: { bytes in
                box.append(bytes)
            }
        )
        do {
            _ = try await client.getUsage(bearer: SecretString("tok"), accountID: SecretString("acc"))
            XCTFail("Expected invalidPayload for oversized body")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Response body exceeded size limit")
        }

        // Chunk 1 was 40 KiB (40960 bytes). Chunk 2 was 30 KiB (30720 bytes).
        // Since Chunk 2 prospective total was 71680 >= 65536 bytes, it MUST NOT have been appended!
        XCTAssertEqual(box.values, [40 * 1024], "Second chunk must not be appended to accumulator")
    }

    func testRealTaskCancellationPropagatesAndCancelsDataTask() async throws {
        let requestReceived = expectation(description: "Request received by protocol")
        CodexMockURLProtocol.requestReceivedExp = requestReceived
        CodexMockURLProtocol.streamHoldOpenHandler = { request in
            return HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
        }

        let client = CodexUsageHTTPClient(customSession: makeMockSession())
        let task = Task {
            try await client.getUsage(bearer: SecretString("tok"), accountID: SecretString("acc"))
        }

        await fulfillment(of: [requestReceived], timeout: 2.0)

        // Cancel the Swift task while request is held open upstream
        task.cancel()

        let taskCompleted = expectation(description: "Task completed after cancellation")
        Task {
            do {
                _ = try await task.value
                XCTFail("Expected CancellationError")
            } catch is CancellationError {
                // Expected
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }
            taskCompleted.fulfill()
        }

        await fulfillment(of: [taskCompleted], timeout: 1.0)
        XCTAssertTrue(CodexMockURLProtocol.stopLoadingCalled, "Underlying URLSessionDataTask must be cancelled via task cancellation handler")
    }

    func testRetryAfterHeaderParsing() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // Helper
        func parse(_ headerValue: String?) -> Date? {
            var headers: [String: String] = [:]
            if let headerValue {
                headers["Retry-After"] = headerValue
            }
            let resp = HTTPURLResponse(
                url: CodexUsageHTTPClient.defaultEndpoint,
                statusCode: 429,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            return CodexUsageHTTPClient.parseRetryAfter(httpResponse: resp, now: now)
        }

        // 1. Finite positive delta seconds
        XCTAssertEqual(parse("60"), now.addingTimeInterval(60))

        // 2. Non-finite values (inf, nan, 1e309) must return nil
        XCTAssertNil(parse("inf"))
        XCTAssertNil(parse("+inf"))
        XCTAssertNil(parse("infinity"))
        XCTAssertNil(parse("nan"))
        XCTAssertNil(parse("1e309"))

        // 3. Negative or zero must return nil
        XCTAssertNil(parse("-1"))
        XCTAssertNil(parse("0"))

        // 4. Excessively large delta (greater than 7 days) must return nil
        XCTAssertNil(parse("999999999"))

        // 5. Missing or empty header must return nil
        XCTAssertNil(parse(nil))
        XCTAssertNil(parse(""))
        XCTAssertNil(parse("   "))

        // 6. RFC 1123 HTTP date in the future
        let futureDate = now.addingTimeInterval(120)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let futureDateStr = df.string(from: futureDate)
        XCTAssertEqual(parse(futureDateStr), futureDate)

        // 7. Date in the past must return nil
        let pastDate = now.addingTimeInterval(-60)
        let pastDateStr = df.string(from: pastDate)
        XCTAssertNil(parse(pastDateStr))

        // 8. RFC 1123 HTTP date exactly at the seven-day boundary (604,800s) must be accepted
        let exactSevenDays = now.addingTimeInterval(604_800)
        let exactSevenDaysStr = df.string(from: exactSevenDays)
        XCTAssertEqual(parse(exactSevenDaysStr), exactSevenDays, "HTTP date exactly at 7 days must be accepted")

        // 9. RFC 1123 HTTP date just beyond the seven-day boundary (604,801s) must return nil
        let beyondSevenDays = now.addingTimeInterval(604_801)
        let beyondSevenDaysStr = df.string(from: beyondSevenDays)
        XCTAssertNil(parse(beyondSevenDaysStr), "HTTP date beyond 7 days must return nil")

        // 10. RFC 1123 HTTP date far in the future must return nil
        XCTAssertNil(parse("Sun, 31 Dec 2099 23:59:59 GMT"), "Far future HTTP date must return nil")
    }

    func testSentinelsNeverAppearInAgentLog() async throws {
        let tempLogDir = FileManager.default.temporaryDirectory.appendingPathComponent("SentinelLogTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempLogDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempLogDir) }

        let logURL = tempLogDir.appendingPathComponent("agent.log")
        let clock = SystemWallClock()
        let diagnostics = RuntimeLogSink(logFileURL: logURL, clock: clock)

        let tokenSentinel = "tok_sentinel_secret_token_123"
        let accountSentinel = "acc_sentinel_target_account_456"
        let responseAccSentinel = "acc_sentinel_mismatch_789"
        let userIDSentinel = "user_sentinel_id_000"
        let emailSentinel = "sentinel_user@example.com"

        // Mock protocol returns 200 with invalid Content-Type containing account sentinel,
        // and body containing user/email sentinels
        CodexMockURLProtocol.requestHandler = { _ in
            let resp = HTTPURLResponse(
                url: CodexUsageHTTPClient.defaultEndpoint,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain; account=\(responseAccSentinel)"]
            )!
            let body = "{\"user\": \"\(userIDSentinel)\", \"email\": \"\(emailSentinel)\"}".data(using: .utf8)!
            return (resp, body)
        }

        let customSession = makeMockSession()
        let transport = CodexUsageHTTPClient(customSession: customSession)

        struct FakeCred: CodexCredentialSource, @unchecked Sendable {
            let obs: CodexCredentialObservation
            func currentCredential(intent: Intent) throws -> CodexCredentialObservation { obs }
        }

        let obs = CodexCredentialObservation(
            accessToken: SecretString(tokenSentinel),
            accountID: SecretString(accountSentinel),
            authMode: "chatgpt"
        )
        let reader = CodexUsageReader(credentialSource: FakeCred(obs: obs), transport: transport)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.codex])
        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()

        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: clock,
            sleeper: SystemSleeper(),
            diagnostics: diagnostics
        )

        await coordinator.refresh(ProviderID.codex, intent: .scheduled)

        // Read real agent.log and verify no sentinel is present
        let logContent = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        XCTAssertFalse(logContent.contains(tokenSentinel), "agent.log must not contain accessToken sentinel")
        XCTAssertFalse(logContent.contains(accountSentinel), "agent.log must not contain accountID sentinel")
        XCTAssertFalse(logContent.contains(responseAccSentinel), "agent.log must not contain response account sentinel")
        XCTAssertFalse(logContent.contains(userIDSentinel), "agent.log must not contain user ID sentinel")
        XCTAssertFalse(logContent.contains(emailSentinel), "agent.log must not contain email sentinel")
    }

    // MARK: - Free rate-limit reset credits

    func testResetCreditsURLPassesItsPolicyAndFailsUsagePolicy() {
        XCTAssertNoThrow(try UsageHTTPTransportMechanics.validateURL(CodexUsageHTTPClient.defaultResetCreditsEndpoint, against: CodexUsageHTTPClient.resetCreditsRoutePolicy))
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(CodexUsageHTTPClient.defaultResetCreditsEndpoint, against: CodexUsageHTTPClient.routePolicy))
        XCTAssertNoThrow(try UsageHTTPTransportMechanics.validateURL(CodexUsageHTTPClient.defaultEndpoint, against: CodexUsageHTTPClient.routePolicy))
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(CodexUsageHTTPClient.defaultEndpoint, against: CodexUsageHTTPClient.resetCreditsRoutePolicy))
    }

    func testResetCreditsSessionTimeoutsAreFourSecondsInProductionAndTestInit() {
        let prodClient = CodexUsageHTTPClient()
        XCTAssertEqual(prodClient.resetCreditsSession.configuration.timeoutIntervalForRequest, 4)
        XCTAssertEqual(prodClient.resetCreditsSession.configuration.timeoutIntervalForResource, 4)

        let testClient = CodexUsageHTTPClient(customSession: nil, customResetCreditsSession: nil)
        XCTAssertEqual(testClient.resetCreditsSession.configuration.timeoutIntervalForRequest, 4)
        XCTAssertEqual(testClient.resetCreditsSession.configuration.timeoutIntervalForResource, 4)
    }

    func testSeparateSessionsRouteUsageAndResetCredits() async throws {
        final class UsageTrackingProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var called = false
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                UsageTrackingProtocol.called = true
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"windows":[]}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        final class ResetsTrackingProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var called = false
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                ResetsTrackingProtocol.called = true
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"credits":[],"available_count":0}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        UsageTrackingProtocol.called = false
        ResetsTrackingProtocol.called = false

        let usageConfig = URLSessionConfiguration.ephemeral
        usageConfig.protocolClasses = [UsageTrackingProtocol.self]
        let usageSession = URLSession(configuration: usageConfig)

        let resetsConfig = URLSessionConfiguration.ephemeral
        resetsConfig.protocolClasses = [ResetsTrackingProtocol.self]
        let resetsSession = URLSession(configuration: resetsConfig)

        let client = CodexUsageHTTPClient(
            customSession: usageSession,
            customResetCreditsSession: resetsSession
        )

        let bearer = SecretString("tok")
        let account = SecretString("acc")

        _ = try await client.getUsage(bearer: bearer, accountID: account)
        XCTAssertTrue(UsageTrackingProtocol.called)
        XCTAssertFalse(ResetsTrackingProtocol.called)

        UsageTrackingProtocol.called = false
        ResetsTrackingProtocol.called = false

        _ = try await client.getResetCredits(bearer: bearer, accountID: account)
        XCTAssertFalse(UsageTrackingProtocol.called)
        XCTAssertTrue(ResetsTrackingProtocol.called)
    }

    func testResetCreditsRequestSendsFourHeadersAsGET() async throws {
        let interceptedRequest = TestBox<URLRequest?>(nil)
        CodexMockURLProtocol.requestHandler = { request in
            interceptedRequest.mutate { $0 = request }
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, Data(#"{"credits":[],"available_count":0}"#.utf8))
        }

        let session = makeMockSession()
        let client = CodexUsageHTTPClient(customResetCreditsSession: session)
        let bearer = SecretString("token-xyz")
        let account = SecretString("account-abc")

        _ = try await client.getResetCredits(bearer: bearer, accountID: account)

        let req = try XCTUnwrap(interceptedRequest.value)
        XCTAssertEqual(req.httpMethod, "GET")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer token-xyz")
        XCTAssertEqual(req.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "account-abc")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), "Usage-bar")
    }
}
