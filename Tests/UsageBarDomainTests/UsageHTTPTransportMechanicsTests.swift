import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

private final class MechanicsMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var chunkStreamHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, [Data]))?
    nonisolated(unsafe) static var isCancelled = false
    nonisolated(unsafe) static var stopLoadingCalled = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let streamHandler = MechanicsMockURLProtocol.chunkStreamHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        do {
            let (response, chunks) = try streamHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

            for chunk in chunks {
                if MechanicsMockURLProtocol.isCancelled { break }
                client?.urlProtocol(self, didLoad: chunk)
                Thread.sleep(forTimeInterval: 0.005)
            }
            if !MechanicsMockURLProtocol.isCancelled {
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        MechanicsMockURLProtocol.stopLoadingCalled = true
        MechanicsMockURLProtocol.isCancelled = true
    }
}

private final class RealRedirectMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var redirectTarget = URL(string: "https://evil.com/leak")!
    nonisolated(unsafe) static var didReachEvilTarget = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if request.url?.host == "evil.com" {
            RealRedirectMockURLProtocol.didReachEvilTarget = true
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: "{\"leaked\": true}".data(using: .utf8)!)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Location": RealRedirectMockURLProtocol.redirectTarget.absoluteString,
                "Content-Type": "application/json"
            ]
        )!
        let newRequest = URLRequest(url: RealRedirectMockURLProtocol.redirectTarget)
        client?.urlProtocol(self, wasRedirectedTo: newRequest, redirectResponse: resp)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class UsageHTTPTransportMechanicsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MechanicsMockURLProtocol.chunkStreamHandler = nil
        MechanicsMockURLProtocol.isCancelled = false
        MechanicsMockURLProtocol.stopLoadingCalled = false
        RealRedirectMockURLProtocol.didReachEvilTarget = false
    }

    override func tearDown() {
        MechanicsMockURLProtocol.chunkStreamHandler = nil
        MechanicsMockURLProtocol.isCancelled = false
        MechanicsMockURLProtocol.stopLoadingCalled = false
        RealRedirectMockURLProtocol.didReachEvilTarget = false
        super.tearDown()
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MechanicsMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeRealRedirectSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RealRedirectMockURLProtocol.self]
        return URLSession(configuration: config, delegate: RedirectBlockerDelegate(), delegateQueue: nil)
    }

    func testSharedRedirectDelegateRefusesEveryRedirect() {
        let delegate = RedirectBlockerDelegate()
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: URL(string: "https://example.com/test")!)

        // Same-origin redirect
        let sameOriginResp = HTTPURLResponse(
            url: URL(string: "https://example.com/test")!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://example.com/other"]
        )!
        let exp1 = expectation(description: "Same origin redirect")
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: sameOriginResp, newRequest: URLRequest(url: URL(string: "https://example.com/other")!)) { req in
            XCTAssertNil(req, "Must refuse same-origin redirect")
            exp1.fulfill()
        }

        // Cross-origin redirect
        let crossOriginResp = HTTPURLResponse(
            url: URL(string: "https://example.com/test")!,
            statusCode: 301,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://evil.com/leak"]
        )!
        let exp2 = expectation(description: "Cross origin redirect")
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: crossOriginResp, newRequest: URLRequest(url: URL(string: "https://evil.com/leak")!)) { req in
            XCTAssertNil(req, "Must refuse cross-origin redirect")
            exp2.fulfill()
        }

        wait(for: [exp1, exp2], timeout: 1.0)
    }

    func testClaudeAndCodexClientsRedirectRefusalIntegrationWithRealCallback() async throws {
        // Claude client
        let claudeClient = ClaudeUsageHTTPClient(customSession: makeRealRedirectSession())
        let claudeResp = try await claudeClient.getUsage(bearer: SecretString("test-token"))
        XCTAssertEqual(claudeResp.status, 302, "Claude client must receive 302 directly when redirect is refused")
        XCTAssertFalse(RealRedirectMockURLProtocol.didReachEvilTarget, "Claude must not follow redirect to evil.com")

        // Codex client
        let codexClient = CodexUsageHTTPClient(customSession: makeRealRedirectSession())
        let codexResp = try await codexClient.getUsage(bearer: SecretString("test-token"), accountID: SecretString("test-acc"))
        XCTAssertEqual(codexResp.status, 302, "Codex client must receive 302 directly when redirect is refused")
        XCTAssertFalse(RealRedirectMockURLProtocol.didReachEvilTarget, "Codex must not follow redirect to evil.com")
    }

    func testSharedBoundedLoaderRejectsBeforeAppendingAtThreshold() async throws {
        // Threshold: 65,536 bytes
        // Chunk 1: 40,000 bytes (accumulated = 40,000 < 65,536) -> accepted
        // Chunk 2: 30,000 bytes (prospective = 70,000 >= 65,536) -> rejected BEFORE append
        let chunk1 = Data(repeating: 0x41, count: 40_000)
        let chunk2 = Data(repeating: 0x42, count: 30_000)

        MechanicsMockURLProtocol.chunkStreamHandler = { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, [chunk1, chunk2])
        }

        var observedAccumulation: [Int] = []
        let session = makeMockSession()
        let request = URLRequest(url: URL(string: "https://example.com/stream")!)

        do {
            _ = try await UsageHTTPTransportMechanics.loadData(
                session: session,
                request: request,
                maxBytes: 65536,
                onAccumulatedBytes: { count in
                    observedAccumulation.append(count)
                }
            )
            XCTFail("Should have thrown size limit exceeded")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Response body exceeded size limit")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Must have accepted chunk 1 (40,000 bytes)
        XCTAssertEqual(observedAccumulation, [40_000], "Chunk 1 should be accepted, chunk 2 rejected before append")
        XCTAssertEqual(observedAccumulation.last, 40_000, "Second chunk must not be appended before rejection")
        XCTAssertLessThan(observedAccumulation.last ?? 0, 65536, "Buffer must never cross threshold before rejection")

        for _ in 0..<20 {
            if MechanicsMockURLProtocol.stopLoadingCalled { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(MechanicsMockURLProtocol.stopLoadingCalled, "stopLoading must be called on task cancel")
    }

    func testSharedURLValidatorAppliesDistinctImmutableClaudeAndCodexRoutePolicies() throws {
        let claudePolicy = HTTPRoutePolicy(
            scheme: "https",
            host: "api.anthropic.com",
            allowedPorts: [443],
            path: "/api/oauth/usage",
            requireExactCanonicalString: nil
        )
        let codexPolicy = HTTPRoutePolicy(
            scheme: "https",
            host: "chatgpt.com",
            allowedPorts: nil,
            path: "/backend-api/wham/usage",
            requireExactCanonicalString: "https://chatgpt.com/backend-api/wham/usage"
        )

        let claudeURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
        let codexURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

        // Matches own policy
        XCTAssertNoThrow(try UsageHTTPTransportMechanics.validateURL(claudeURL, against: claudePolicy))
        XCTAssertNoThrow(try UsageHTTPTransportMechanics.validateURL(codexURL, against: codexPolicy))

        // Claude with explicit 443 port allowed by Claude policy
        let claude443 = URL(string: "https://api.anthropic.com:443/api/oauth/usage")!
        XCTAssertNoThrow(try UsageHTTPTransportMechanics.validateURL(claude443, against: claudePolicy))

        // Codex with explicit 443 port rejected by Codex policy
        let codex443 = URL(string: "https://chatgpt.com:443/backend-api/wham/usage")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(codex443, against: codexPolicy))

        // Exact canonical string check: uppercase host and uppercase scheme must be rejected
        let upperCaseHost = URL(string: "https://CHATGPT.COM/backend-api/wham/usage")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(upperCaseHost, against: codexPolicy))
        let upperCaseScheme = URL(string: "HTTPS://chatgpt.com/backend-api/wham/usage")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(upperCaseScheme, against: codexPolicy))

        // User info rejection
        let userClaude = URL(string: "https://user:pass@api.anthropic.com/api/oauth/usage")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(userClaude, against: claudePolicy))
        let userCodex = URL(string: "https://user:pass@chatgpt.com/backend-api/wham/usage")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(userCodex, against: codexPolicy))

        // Cross-policy rejection
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(claudeURL, against: codexPolicy))
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(codexURL, against: claudePolicy))

        // Invariants rejected by both
        let badScheme = URL(string: "http://api.anthropic.com/api/oauth/usage")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(badScheme, against: claudePolicy))
        let queryURL = URL(string: "https://chatgpt.com/backend-api/wham/usage?foo=bar")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(queryURL, against: codexPolicy))
        let fragmentURL = URL(string: "https://chatgpt.com/backend-api/wham/usage#section")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(fragmentURL, against: codexPolicy))
    }

    func testRoutePolicyQueryValidation() throws {
        let canonical = "https://claude.ai/api/organizations/11111111-2222-3333-4444-555555555555/usage?cedar_ember=1"
        let queriedPolicy = HTTPRoutePolicy(
            scheme: "https",
            host: "claude.ai",
            allowedPorts: nil,
            path: "/api/organizations/11111111-2222-3333-4444-555555555555/usage",
            query: "cedar_ember=1",
            requireExactCanonicalString: canonical
        )

        // Accepts valid queried URL
        let validQueriedURL = URL(string: canonical)!
        XCTAssertNoThrow(try UsageHTTPTransportMechanics.validateURL(validQueriedURL, against: queriedPolicy))

        // Rejections for missing or different query
        let missingQueryURL = URL(string: "https://claude.ai/api/organizations/11111111-2222-3333-4444-555555555555/usage")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(missingQueryURL, against: queriedPolicy)) { error in
            guard case ReadFailure.transport(let msg) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(msg, "Invalid URL query")
        }

        let diffQueryURL = URL(string: "https://claude.ai/api/organizations/11111111-2222-3333-4444-555555555555/usage?cedar_ember=2")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(diffQueryURL, against: queriedPolicy)) { error in
            guard case ReadFailure.transport(let msg) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(msg, "Invalid URL query")
        }

        let extraQueryURL = URL(string: "https://claude.ai/api/organizations/11111111-2222-3333-4444-555555555555/usage?cedar_ember=1&skip_spend=1")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(extraQueryURL, against: queriedPolicy)) { error in
            guard case ReadFailure.transport(let msg) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(msg, "Invalid URL query")
        }

        let fragmentURL = URL(string: "https://claude.ai/api/organizations/11111111-2222-3333-4444-555555555555/usage?cedar_ember=1#x")!
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(fragmentURL, against: queriedPolicy)) { error in
            guard case ReadFailure.transport(let msg) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(msg, "URL must not contain fragment")
        }

        // Policy without query rejects queried URL with "URL must not contain query"
        let noQueryPolicy = HTTPRoutePolicy(
            scheme: "https",
            host: "claude.ai",
            allowedPorts: nil,
            path: "/api/organizations/11111111-2222-3333-4444-555555555555/usage",
            query: nil,
            requireExactCanonicalString: "https://claude.ai/api/organizations/11111111-2222-3333-4444-555555555555/usage"
        )
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(validQueriedURL, against: noQueryPolicy)) { error in
            guard case ReadFailure.transport(let msg) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(msg, "URL must not contain query")
        }
    }

    func testSharedMethodRetryAfterAndJSONDepthMechanisms() throws {
        // Method validation
        XCTAssertNoThrow(try UsageHTTPTransportMechanics.validateMethod("GET", expected: "GET"))
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateMethod("POST", expected: "GET"))
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateMethod("PUT", expected: "GET"))
        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateMethod("DELETE", expected: "GET"))

        let url = URL(string: "https://example.com")!
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Claude Retry-After (maxDeltaSeconds: nil, allowPastDates: true)
        // Delta seconds valid within and beyond 7 days
        let respDelta120 = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "120"])!
        XCTAssertEqual(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respDelta120, now: now, maxDeltaSeconds: nil, allowPastDates: true),
            now.addingTimeInterval(120)
        )
        let respDelta8d = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "604801"])!
        XCTAssertEqual(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respDelta8d, now: now, maxDeltaSeconds: nil, allowPastDates: true),
            now.addingTimeInterval(604801),
            "Claude must honour retry-after beyond 7 days"
        )
        let respDelta1y = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "31536000"])!
        XCTAssertEqual(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respDelta1y, now: now, maxDeltaSeconds: nil, allowPastDates: true),
            now.addingTimeInterval(31536000),
            "Claude must honour retry-after of 1 year"
        )
        let respZero = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "0"])!
        XCTAssertEqual(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respZero, now: now, maxDeltaSeconds: nil, allowPastDates: true),
            now
        )

        // RFC 1123 date
        let respRFC1123 = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "Sun, 06 Nov 1994 08:49:37 GMT"])!
        XCTAssertNotNil(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respRFC1123, now: now, maxDeltaSeconds: nil, allowPastDates: true),
            "RFC 1123 format must parse"
        )

        // RFC 850 date
        let respRFC850 = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "Sunday, 06-Nov-94 08:49:37 GMT"])!
        XCTAssertNotNil(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respRFC850, now: now, maxDeltaSeconds: nil, allowPastDates: true),
            "RFC 850 format must parse"
        )

        // asctime date
        let respAscTime = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "Sun Nov  6 08:49:37 1994"])!
        XCTAssertNotNil(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respAscTime, now: now, maxDeltaSeconds: nil, allowPastDates: true),
            "asctime format must parse"
        )

        // Non-finite delta seconds rejected
        for bad in ["inf", "+inf", "-inf", "infinity", "nan", "1e309"] {
            let resp = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": bad])!
            XCTAssertNil(
                UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: resp, now: now, maxDeltaSeconds: nil, allowPastDates: true),
                "\(bad) must be rejected for Claude"
            )
        }

        // 2. Codex Retry-After (maxDeltaSeconds: 604_800, allowPastDates: false)
        let respCodex7d = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "604800"])!
        XCTAssertEqual(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respCodex7d, now: now, maxDeltaSeconds: 604_800, allowPastDates: false),
            now.addingTimeInterval(604_800)
        )
        XCTAssertNil(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respDelta8d, now: now, maxDeltaSeconds: 604_800, allowPastDates: false),
            "Codex must reject retry-after beyond 7 days"
        )
        XCTAssertNil(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respZero, now: now, maxDeltaSeconds: 604_800, allowPastDates: false),
            "Codex must reject 0s retry-after"
        )
        XCTAssertNil(
            UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: respRFC850, now: now, maxDeltaSeconds: 604_800, allowPastDates: false),
            "Codex must reject past date"
        )

        // 3. JSON Depth validation: dicts and arrays
        let shallowJSON = "{\"a\": {\"b\": [1, 2]}}".data(using: .utf8)!
        XCTAssertNoThrow(try UsageHTTPTransportMechanics.validateJSONDepth(data: shallowJSON, maxDepth: 10))

        // Deep dict (12 levels)
        var deepDictStr = "1"
        for _ in 1...12 {
            deepDictStr = "{\"k\": \(deepDictStr)}"
        }
        let deepDictJSON = deepDictStr.data(using: .utf8)!
        do {
            try UsageHTTPTransportMechanics.validateJSONDepth(data: deepDictJSON, maxDepth: 10)
            XCTFail("Should have thrown JSON depth exceeds maximum")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "JSON depth exceeds maximum")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Deep array (12 levels)
        var deepArrayStr = "1"
        for _ in 1...12 {
            deepArrayStr = "[\(deepArrayStr)]"
        }
        let deepArrayJSON = deepArrayStr.data(using: .utf8)!
        do {
            try UsageHTTPTransportMechanics.validateJSONDepth(data: deepArrayJSON, maxDepth: 10)
            XCTFail("Should have thrown JSON depth exceeds maximum for nested arrays")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "JSON depth exceeds maximum")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSharedSessionFactoryHasNoCookiesCacheOrCredentialStore() {
        let session = UsageHTTPTransportMechanics.makeEphemeralSession(requestTimeout: 15, resourceTimeout: 15)
        let config = session.configuration

        XCTAssertNil(config.httpCookieStorage, "Cookie storage must be nil")
        XCTAssertFalse(config.httpShouldSetCookies, "httpShouldSetCookies must be false")
        XCTAssertNil(config.urlCache, "URL cache must be nil")
        XCTAssertNil(config.urlCredentialStorage, "Credential storage must be nil")
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertEqual(config.timeoutIntervalForRequest, 15)
        XCTAssertEqual(config.timeoutIntervalForResource, 15)
        XCTAssertFalse(session === URLSession.shared, "Must never use URLSession.shared")
        XCTAssertTrue(session.delegate is RedirectBlockerDelegate, "Session must have RedirectBlockerDelegate as delegate")
    }

    /// The port branch is the fifth interpolating site fixed in round two. It is
    /// unreachable through Codex, whose policy sets `allowedPorts: nil` and so takes
    /// the non-interpolating `else`. It is reachable through Claude's `[443]` policy,
    /// so it is pinned here against the shared validator directly rather than through
    /// a client. `ClaudeUsageHTTPClientTests` deliberately keeps a zero-line diff.
    func testPortValidationNeverReflectsSensitiveSentinelInError() {
        let sentinelPort = 60_411
        let policy = HTTPRoutePolicy(
            scheme: "https",
            host: "api.anthropic.com",
            allowedPorts: [443],
            path: "/api/oauth/usage",
            requireExactCanonicalString: nil
        )
        let url = URL(string: "https://api.anthropic.com:\(sentinelPort)/api/oauth/usage")!

        XCTAssertThrowsError(try UsageHTTPTransportMechanics.validateURL(url, against: policy)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Invalid URL port")
            XCTAssertFalse(msg.contains("\(sentinelPort)"), "Error message must never reflect the URL port")
            XCTAssertFalse(msg.contains("443"), "Error message must never reflect the policy port")
        }
    }

    /// The mechanism owns a loader that takes an arbitrary `URLRequest` and validates
    /// neither URL nor method — that is the callers' job. Anything wider than
    /// module-internal therefore hands a general-purpose HTTP capability to code that
    /// has made no such promise, on a tool whose invariant is that a read never starts
    /// a billable session. `package` counts: this package is tools-version 5.9 and both
    /// executables depend on `UsageBarRuntime`, so `package` reaches the shipped binary.
    /// Per the Claude Desktop Step 2 plan, only HTTPRoutePolicy and the helper-needed static
    /// methods (makeEphemeralSession, loadData, validateURL, validateMethod, parseRetryAfter, validateJSONDepth)
    /// are exported, and since 2 Oct 2026 loadDataFailureDetail, which only turns an error into text for the
    /// helper's failure report (plan 2026-10-02-claude-failure-detail.md). The delegates remain module-internal.
    func testSharedHTTPTransportMechanicsDeclarationsAreModuleInternal() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let mechanicsFile = repoRoot.appendingPathComponent("Sources/UsageBarRuntime/HTTP/UsageHTTPTransportMechanics.swift")
        let content = try String(contentsOf: mechanicsFile, encoding: .utf8)

        // Ensure delegates are never public, package, or open
        XCTAssertFalse(content.contains("public final class RedirectBlockerDelegate"))
        XCTAssertFalse(content.contains("package final class RedirectBlockerDelegate"))
        XCTAssertFalse(content.contains("public final class StreamingBodyTaskDelegate"))
        XCTAssertFalse(content.contains("package final class StreamingBodyTaskDelegate"))

        // Scanned raw, on purpose. An earlier version stripped comments and string
        // literals first so that prose could not redden the test, and that stripping was
        // proven to hide a real widening: a "https://…" string earlier on the same line
        // made the line-comment pass delete the `package` that followed it, and all three
        // declarations went package-visible with this test still green.
        //
        // A modifier keyword has to appear literally in the source, so scanning raw text
        // cannot miss one. The cost is that writing "public", "package" or "open" as a
        // whole word in a comment or string in this file will fail this test. That is a
        // false positive — the safe direction — and the fix is to reword the comment. Do
        // not reintroduce sanitising to silence it: a lexer sophisticated enough to be
        // correct here is sophisticated enough to be wrong in the unsafe direction.
        let rawModifierPattern = try NSRegularExpression(pattern: #"\b(?:public|package|open)\b"#)
        let rawMatches = rawModifierPattern.matches(in: content, range: NSRange(content.startIndex..., in: content))
        XCTAssertEqual(
            rawMatches.count,
            18,
            "UsageHTTPTransportMechanics.swift must contain exactly 18 public/package/open occurrences in raw text — found \(rawMatches.count)"
        )
        XCTAssertFalse(content.contains("package "), "UsageHTTPTransportMechanics.swift must contain no package declarations")
        XCTAssertFalse(content.contains("open "), "UsageHTTPTransportMechanics.swift must contain no open declarations")

        // Eighteen per-declaration regex whitelist in the style of ForbiddenOperationTests.swift:263. The eighteenth,
        // bodyTooLargeDetail, was widened on 12 Nov 2026: the Claude helper names an oversized body itself and gives its
        // auxiliary stages the same words, so it reads the string rather than copying it.
        let publicRegex = try NSRegularExpression(pattern: #"(?m)^\s*public\s+(?:(?:final|static)\s+)?(class|struct|enum|protocol|typealias|var|let|func|init)\b"#)
        let publicMatches = publicRegex.matches(in: content, range: NSRange(content.startIndex..., in: content))
        XCTAssertEqual(publicMatches.count, 18, "UsageHTTPTransportMechanics.swift must declare exactly 18 public symbols")

        let expectedDeclarationRegexes = [
            try NSRegularExpression(pattern: #"(?m)^\s*public struct HTTPRoutePolicy: Sendable\b"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public let scheme: String\b"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public let host: String\b"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public let allowedPorts: Set<Int>\?"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public let path: String\b"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public let query: String\?"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public let requireExactCanonicalString: String\?"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public init\("#),
            try NSRegularExpression(pattern: #"(?m)^\s*public enum UsageHTTPTransportMechanics\b"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public static let jsonDepthExceededDetail\b"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public static let bodyTooLargeDetail\b"#),
            try NSRegularExpression(pattern: #"(?m)^\s*public static func makeEphemeralSession\("#),
            try NSRegularExpression(pattern: #"(?m)^\s*public static func loadData\("#),
            try NSRegularExpression(pattern: #"(?m)^\s*public static func validateURL\("#),
            try NSRegularExpression(pattern: #"(?m)^\s*public static func validateMethod\("#),
            try NSRegularExpression(pattern: #"(?m)^\s*public static func parseRetryAfter\("#),
            try NSRegularExpression(pattern: #"(?m)^\s*public static func validateJSONDepth\("#),
            try NSRegularExpression(pattern: #"(?m)^\s*public static func loadDataFailureDetail\(for error: Error\) -> String\b"#),
        ]

        for (index, expected) in expectedDeclarationRegexes.enumerated() {
            let matches = expected.matches(in: content, range: NSRange(content.startIndex..., in: content))
            XCTAssertEqual(matches.count, 1, "Expected declaration #\(index + 1) matching \(expected.pattern) was not found exactly once")
        }
    }

    func testSharedMechanicsContainNoProviderCredentialStatusOrRetryPolicy() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let mechanicsFile = repoRoot.appendingPathComponent("Sources/UsageBarRuntime/HTTP/UsageHTTPTransportMechanics.swift")
        let content = try String(contentsOf: mechanicsFile, encoding: .utf8)

        // Must contain NO provider URL literals
        XCTAssertFalse(content.contains("api.anthropic.com"), "Must contain no Claude URL literal")
        XCTAssertFalse(content.contains("chatgpt.com"), "Must contain no Codex URL literal")

        // Must contain NO provider header names
        XCTAssertFalse(content.contains("anthropic-beta"), "Must contain no Anthropic header")
        XCTAssertFalse(content.contains("ChatGPT-Account-Id"), "Must contain no ChatGPT header")

        // Must contain NO SecretString or credential types
        XCTAssertFalse(content.contains("SecretString"), "Must contain no SecretString")
        XCTAssertFalse(content.contains("ObservedAccessCredential"), "Must contain no credential observation")
        XCTAssertFalse(content.contains("CredentialFingerprint"), "Must contain no credential fingerprint")

        // Must contain NO retry orchestration or status mapping
        XCTAssertFalse(content.contains("ProviderStatus"), "Must contain no status mapping")
        XCTAssertFalse(content.contains("FailurePolicy"), "Must contain no failure/retry policy")

        // Must contain NO 401 or 403 status checking (per codex-adapter.md:885)
        let statusPattern = try NSRegularExpression(pattern: #"\b(?:401|403)\b"#)
        let matches = statusPattern.matches(in: content, range: NSRange(location: 0, length: (content as NSString).length))
        XCTAssertEqual(matches.count, 0, "UsageHTTPTransportMechanics must not inspect HTTP 401 or 403 status codes")
    }

    func testOnlyClaudeAndCodexClientsInvokeSharedMechanics() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourcesDir = repoRoot.appendingPathComponent("Sources")
        guard let enumerator = FileManager.default.enumerator(at: sourcesDir, includingPropertiesForKeys: nil) else {
            XCTFail("Failed to enumerate Sources directory")
            return
        }

        let permittedFiles: Set<String> = [
            "Sources/UsageBarRuntime/HTTP/UsageHTTPTransportMechanics.swift",
            "Sources/UsageBarRuntime/Claude/ClaudeUsageHTTPClient.swift",
            "Sources/UsageBarRuntime/Codex/CodexUsageHTTPClient.swift",
            "Sources/UsageBarClaudeDesktopHelperSupport/ClaudeDesktopCollectionOrchestrator.swift"
        ]

        // The IPC decodes the helper's report and makes no request. It may name the shared mechanics only to check a
        // transport failure's detail (plan 2026-10-02-claude-failure-detail.md, change 5). The popover may use the same
        // pure text check to decide whether to shorten a Claude failure message, and makes no request either (plan
        // 2026-10-03-popover-claude-failure-sentence.md). Any other use in either file still fails.
        let permittedUses: [String: String] = [
            "Sources/UsageBarRuntime/Claude/ClaudeDesktopIPC.swift": "UsageHTTPTransportMechanics.isLoadDataFailureDetail(",
            "Sources/UsageBarRuntime/UI/CoordinatorStatusItem.swift": "UsageHTTPTransportMechanics.isLoadDataFailureDetail("
        ]

        let sharedTokens = [
            "UsageHTTPTransportMechanics",
            "HTTPRoutePolicy",
            "RedirectBlockerDelegate",
            "StreamingBodyTaskDelegate"
        ]

        var violations: [String] = []

        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let relativePath = fileURL.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
            if permittedFiles.contains(relativePath) { continue }

            var content = try String(contentsOf: fileURL, encoding: .utf8)
            if let permittedUse = permittedUses[relativePath] {
                content = content.replacingOccurrences(of: permittedUse, with: "")
            }
            for token in sharedTokens {
                if content.contains(token) {
                    violations.append("\(relativePath) references \(token)")
                }
            }
        }

        XCTAssertEqual(violations, [], "Only Claude and Codex clients may reference shared HTTP transport mechanics")
    }

    func testClaudeClientUsesSharedRedirectBodySessionAndValidators() {
        let client = ClaudeUsageHTTPClient()
        let config = client.session.configuration
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.urlCredentialStorage)

        // Verify Claude static delegators invoke shared mechanics
        XCTAssertNoThrow(try ClaudeUsageHTTPClient.validateMethod("GET"))
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateMethod("POST"))
        XCTAssertNoThrow(try ClaudeUsageHTTPClient.validateURL(ClaudeUsageHTTPClient.defaultEndpoint))
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateURL(URL(string: "http://api.anthropic.com/api/oauth/usage")!))

        // Verify non-finite Retry-After defect is fixed for Claude
        let respInf = HTTPURLResponse(
            url: ClaudeUsageHTTPClient.defaultEndpoint,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: ["Retry-After": "inf"]
        )!
        XCTAssertNil(ClaudeUsageHTTPClient.parseRetryAfter(httpResponse: respInf, now: Date()))

        // Verify Claude honours Retry-After > 7 days
        let resp8d = HTTPURLResponse(
            url: ClaudeUsageHTTPClient.defaultEndpoint,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: ["Retry-After": "604801"]
        )!
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(
            ClaudeUsageHTTPClient.parseRetryAfter(httpResponse: resp8d, now: now),
            now.addingTimeInterval(604801),
            "Claude must honour Retry-After > 7 days"
        )

        // Verify rejection threshold constant is 64KB
        XCTAssertEqual(ClaudeUsageHTTPClient.maxResponseBodyBytes, 65536)
        XCTAssertEqual(ClaudeUsageHTTPClient.maxJSONDepth, 10)
    }

    // MARK: - Transport Detail Tests

    func testTransportDetailForNSURLErrorDomainCodes() {
        let table: [(Int, String)] = [
            (-1009, "Network request failed: offline (-1009)"),
            (-1001, "Network request failed: timed out (-1001)"),
            (-1003, "Network request failed: host not found (-1003)"),
            (-1004, "Network request failed: cannot connect (-1004)"),
            (-1005, "Network request failed: connection lost (-1005)"),
            (-1006, "Network request failed: DNS failed (-1006)"),
            (-1200, "Network request failed: TLS failed (-1200)"),
            (-1012, "Network request failed: network error (-1012)"),
            (-9999, "Network request failed: network error (-9999)")
        ]

        for (code, expected) in table {
            let error = NSError(domain: NSURLErrorDomain, code: code)
            let detail = UsageHTTPTransportMechanics.transportDetail(for: error)
            XCTAssertEqual(detail, expected, "Code \(code) must format as '\(expected)'")
        }
    }

    // The Claude helper forwards this detail across its process boundary; each arm keeps its own text so a body
    // over the size cap never reads as "Unexpected error" (Fable, plan review F3, 2 Oct 2026).
    func testLoadDataFailureDetail() {
        XCTAssertEqual(UsageHTTPTransportMechanics.loadDataFailureDetail(for: ReadFailure.transport("a")), "a")
        XCTAssertEqual(UsageHTTPTransportMechanics.loadDataFailureDetail(for: ReadFailure.invalidPayload("b")), "b")
        XCTAssertEqual(
            UsageHTTPTransportMechanics.loadDataFailureDetail(for: CancellationError()),
            UsageHTTPTransportMechanics.cancelledDetail
        )
        XCTAssertEqual(
            UsageHTTPTransportMechanics.loadDataFailureDetail(for: NSError(domain: "x", code: 1)),
            UsageHTTPTransportMechanics.unexpectedErrorDetail
        )
    }

    func testTransportDetailForNonNSURLErrorDomain() {
        // Known system domains are preserved
        let posixErr = NSError(domain: NSPOSIXErrorDomain, code: 61)
        let detailPosix = UsageHTTPTransportMechanics.transportDetail(for: posixErr)
        XCTAssertEqual(detailPosix, "Network request failed: NSPOSIXErrorDomain (61)")

        let cocoaErr = NSError(domain: NSCocoaErrorDomain, code: 4864)
        let detailCocoa = UsageHTTPTransportMechanics.transportDetail(for: cocoaErr)
        XCTAssertEqual(detailCocoa, "Network request failed: NSCocoaErrorDomain (4864)")

        let osStatusErr = NSError(domain: NSOSStatusErrorDomain, code: -50)
        let detailOSStatus = UsageHTTPTransportMechanics.transportDetail(for: osStatusErr)
        XCTAssertEqual(detailOSStatus, "Network request failed: NSOSStatusErrorDomain (-50)")

        let cfNetErr = NSError(domain: kCFErrorDomainCFNetwork as String, code: 303)
        let detailCFNet = UsageHTTPTransportMechanics.transportDetail(for: cfNetErr)
        XCTAssertEqual(detailCFNet, "Network request failed: kCFErrorDomainCFNetwork (303)")

        // Unknown / hostile domain is redacted to 'unknown domain'
        let hostileDomain = "https://evil.com/leak?pw=secret"
        let hostileErr = NSError(domain: hostileDomain, code: 42)
        let detailHostile = UsageHTTPTransportMechanics.transportDetail(for: hostileErr)
        XCTAssertEqual(detailHostile, "Network request failed: unknown domain (42)")
        XCTAssertFalse(detailHostile.contains("evil.com"), "Must not leak hostile domain or URL")
        XCTAssertFalse(detailHostile.contains("secret"), "Must not leak credential in domain string")
    }

    func testTransportDetailNeverLeaksUserInfoOrURL() {
        let sensitiveURL = "https://api.anthropic.com/api/oauth/usage?secret_token=SECRET123"
        let sensitiveDesc = "Super secret localized description that must not leak"
        let userInfo: [String: Any] = [
            NSURLErrorFailingURLStringErrorKey: sensitiveURL,
            NSURLErrorFailingURLErrorKey: URL(string: sensitiveURL)!,
            NSLocalizedDescriptionKey: sensitiveDesc,
            "X-Sensitive-Header": "Bearer secret-value"
        ]

        let error = NSError(domain: NSURLErrorDomain, code: -1009, userInfo: userInfo)
        let detail = UsageHTTPTransportMechanics.transportDetail(for: error)

        XCTAssertEqual(detail, "Network request failed: offline (-1009)")
        XCTAssertFalse(detail.contains("anthropic"), "Must not leak hostname or path")
        XCTAssertFalse(detail.contains("SECRET123"), "Must not leak query or credentials")
        XCTAssertFalse(detail.contains("secret"), "Must not leak user info")
        XCTAssertFalse(detail.contains(sensitiveDesc), "Must not leak localized description")
    }

    func testLoadDataPropagatesDetailedTransportError() async {
        MechanicsMockURLProtocol.chunkStreamHandler = { _ in
            let userInfo: [String: Any] = [
                NSURLErrorFailingURLStringErrorKey: "https://example.com/sensitive"
            ]
            throw NSError(domain: NSURLErrorDomain, code: -1009, userInfo: userInfo)
        }

        let session = makeMockSession()
        let request = URLRequest(url: URL(string: "https://example.com/test")!)

        do {
            _ = try await UsageHTTPTransportMechanics.loadData(
                session: session,
                request: request,
                maxBytes: 65536,
                onAccumulatedBytes: nil
            )
            XCTFail("Should have thrown transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Network request failed: offline (-1009)")
            XCTAssertFalse(msg.contains("sensitive"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
