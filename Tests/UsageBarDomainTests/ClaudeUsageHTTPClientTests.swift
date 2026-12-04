import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requestHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var chunkStreamHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, [Data]))?
    nonisolated(unsafe) static var bytesEmitted = 0
    nonisolated(unsafe) static var chunksEmitted = 0
    nonisolated(unsafe) static var stopLoadingCalled = false
    nonisolated(unsafe) static var isCancelled = false

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        if let streamHandler = MockURLProtocol.chunkStreamHandler {
            do {
                let (response, chunks) = try streamHandler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

                for chunk in chunks {
                    if MockURLProtocol.isCancelled { break }
                    MockURLProtocol.bytesEmitted += chunk.count
                    MockURLProtocol.chunksEmitted += 1
                    client?.urlProtocol(self, didLoad: chunk)
                    // Yield to let URLSession consumer process bytes and cancel if limit reached
                    Thread.sleep(forTimeInterval: 0.005)
                }
                if !MockURLProtocol.isCancelled {
                    client?.urlProtocolDidFinishLoading(self)
                }
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }

        guard let handler = MockURLProtocol.requestHandler else {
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
        MockURLProtocol.stopLoadingCalled = true
        MockURLProtocol.isCancelled = true
    }
}

final class ClaudeUsageHTTPClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockURLProtocol.requestHandler = nil
        MockURLProtocol.chunkStreamHandler = nil
        MockURLProtocol.bytesEmitted = 0
        MockURLProtocol.chunksEmitted = 0
        MockURLProtocol.stopLoadingCalled = false
        MockURLProtocol.isCancelled = false
    }

    override func tearDown() {
        MockURLProtocol.requestHandler = nil
        MockURLProtocol.chunkStreamHandler = nil
        super.tearDown()
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testSessionConfigurationIsEphemeralWithoutStorage() {
        let client = ClaudeUsageHTTPClient()
        let config = client.session.configuration

        XCTAssertNil(config.httpCookieStorage, "Cookie storage must be nil")
        XCTAssertNil(config.urlCache, "URL cache must be nil")
        XCTAssertNil(config.urlCredentialStorage, "Credential storage must be nil")
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertFalse(client.session === URLSession.shared, "Must not use URLSession.shared")
    }

    func testURLValidationRejectsBadScheme() {
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateURL(URL(string: "http://api.anthropic.com/api/oauth/usage")!)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("scheme"))
        }
    }

    func testURLValidationRejectsBadHost() {
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateURL(URL(string: "https://evil.anthropic.com/api/oauth/usage")!)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("host"))
        }
    }

    func testURLValidationRejectsLoopbackAndLocalhost() {
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateURL(URL(string: "http://127.0.0.1/api/oauth/usage")!))
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateURL(URL(string: "http://127.0.0.1:8080/api/oauth/usage")!))
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateURL(URL(string: "http://localhost/api/oauth/usage")!))
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateURL(URL(string: "https://localhost:3000/api/oauth/usage")!))
    }

    func testURLValidationRejectsBadPort() {
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateURL(URL(string: "https://api.anthropic.com:8443/api/oauth/usage")!)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("port"))
        }
    }

    func testURLValidationRejectsBadPath() {
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateURL(URL(string: "https://api.anthropic.com/v1/messages")!)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("path"))
        }
    }

    func testMethodValidationRejectsNonGET() {
        XCTAssertNoThrow(try ClaudeUsageHTTPClient.validateMethod("GET"))
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateMethod("POST"))
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateMethod("PUT"))
        XCTAssertThrowsError(try ClaudeUsageHTTPClient.validateMethod("DELETE"))
    }

    func testRedirectRefusalDelegate() {
        let delegate = RedirectBlockerDelegate()
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: ClaudeUsageHTTPClient.defaultEndpoint)
        let response = HTTPURLResponse(
            url: URL(string: "https://api.anthropic.com/redirect")!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://evil.com/leak"]
        )!
        let newRequest = URLRequest(url: URL(string: "https://evil.com/leak")!)

        let exp = expectation(description: "Redirect completion")
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: newRequest) { request in
            XCTAssertNil(request, "Redirect handler must return nil to refuse redirect")
            exp.fulfill()
        }
        wait(for: [exp], timeout: 1.0)
    }

    func testRedirectRefusalIntegrationThroughGetUsage() async throws {
        MockURLProtocol.requestHandler = { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://evil.com/leak"]
            )!
            return (resp, Data())
        }

        let client = ClaudeUsageHTTPClient(customSession: makeMockSession())
        let resp = try await client.getUsage(bearer: SecretString("tok"))
        XCTAssertEqual(resp.status, 302, "Must receive 302 directly without following redirect")
    }

    func testGetUsageSuccessfulRequestAndHeaders() async throws {
        let expectedToken = "sk-ant-test-bearer-token"
        let responseBody = """
        {
            "five_hour": { "utilization": 15.0, "resets_at": "2026-08-21T18:00:00Z" }
        }
        """.data(using: .utf8)!

        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedToken)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), "oauth-2025-04-20")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")

            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, responseBody)
        }

        let client = ClaudeUsageHTTPClient(customSession: makeMockSession())
        let resp = try await client.getUsage(bearer: SecretString(expectedToken))

        XCTAssertEqual(resp.status, 200)
        XCTAssertEqual(resp.body, responseBody)
    }

    func testOversizedResponseBodyAbortsStreamingAndCancelsUpstreamProducer() async throws {
        // Offer 16 chunks of 16 KB (256 KB total)
        let chunkSize = 16 * 1024
        let chunkCount = 16
        let singleChunk = Data(repeating: 0x42, count: chunkSize)
        let allChunks = Array(repeating: singleChunk, count: chunkCount)

        MockURLProtocol.chunkStreamHandler = { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, allChunks)
        }

        let client = ClaudeUsageHTTPClient(customSession: makeMockSession())
        do {
            _ = try await client.getUsage(bearer: SecretString("tok"))
            XCTFail("Expected invalidPayload for oversized body")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertTrue(msg.contains("exceeded"))
        }

        // Prove it aborted streaming near the 64KB cap and did not consume the full 256KB
        XCTAssertLessThanOrEqual(MockURLProtocol.bytesEmitted, ClaudeUsageHTTPClient.maxResponseBodyBytes + chunkSize)
        XCTAssertLessThan(MockURLProtocol.chunksEmitted, chunkCount, "Must not consume all chunks")

        for _ in 0..<20 {
            if MockURLProtocol.stopLoadingCalled { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(MockURLProtocol.stopLoadingCalled, "stopLoading must be called to cancel upstream stream")
    }

    func testOverDepthJSONThroughGetUsage() async throws {
        var deepString = "1"
        for _ in 1...12 {
            deepString = "{\"k\": \(deepString)}"
        }
        let deepJSON = deepString.data(using: .utf8)!

        MockURLProtocol.requestHandler = { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, deepJSON)
        }

        let client = ClaudeUsageHTTPClient(customSession: makeMockSession())
        do {
            _ = try await client.getUsage(bearer: SecretString("tok"))
            XCTFail("Expected invalidPayload for deep JSON")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertTrue(msg.contains("depth"))
        }
    }

    func testRetryAfterHeaderParsing() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Delta seconds
        let respDelta = HTTPURLResponse(
            url: ClaudeUsageHTTPClient.defaultEndpoint,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: ["Retry-After": "196"]
        )!
        let dateDelta = ClaudeUsageHTTPClient.parseRetryAfter(httpResponse: respDelta, now: now)
        XCTAssertEqual(dateDelta, now.addingTimeInterval(196))

        // 2. HTTP-Date
        let respDate = HTTPURLResponse(
            url: ClaudeUsageHTTPClient.defaultEndpoint,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: ["Retry-After": "Sun, 06 Nov 1994 08:49:37 GMT"]
        )!
        let dateHttp = ClaudeUsageHTTPClient.parseRetryAfter(httpResponse: respDate, now: now)
        XCTAssertNotNil(dateHttp)
        XCTAssertEqual(dateHttp?.timeIntervalSince1970, 784111777)

        // 3. Missing header
        let respMissing = HTTPURLResponse(
            url: ClaudeUsageHTTPClient.defaultEndpoint,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: [:]
        )!
        XCTAssertNil(ClaudeUsageHTTPClient.parseRetryAfter(httpResponse: respMissing, now: now))

        // 4. Invalid header
        let respInvalid = HTTPURLResponse(
            url: ClaudeUsageHTTPClient.defaultEndpoint,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: ["Retry-After": "invalid-garbage"]
        )!
        XCTAssertNil(ClaudeUsageHTTPClient.parseRetryAfter(httpResponse: respInvalid, now: now))
    }
}
