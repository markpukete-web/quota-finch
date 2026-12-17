import Security
import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

private final class DummyChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) {}
    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) {}
}

final class AntigravityLoopbackHTTPClientTests: XCTestCase {

    private func makeTestServerTrust() throws -> SecTrust? {
        let p12URL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-loopback-test-identity.p12")
        guard let p12Data = try? Data(contentsOf: p12URL) else { return nil }
        var items: CFArray?
        let options = try memoryOnlyPKCS12ImportOptions(passphrase: "antigravity-loopback-test-identity")
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            return nil
        }
        let secIdentity = identityRef as! SecIdentity
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(secIdentity, &cert) == errSecSuccess, let cert else {
            return nil
        }
        let policy = SecPolicyCreateBasicX509()
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates([cert] as CFArray, policy, &trust) == errSecSuccess else {
            return nil
        }
        return trust
    }

private final class FakeProtectionSpace: URLProtectionSpace, @unchecked Sendable {
    private let stubbedServerTrust: SecTrust?
    private let stubbedIsProxy: Bool

    init(
        host: String,
        port: Int,
        `protocol`: String = "https",
        authenticationMethod: String,
        serverTrust: SecTrust?,
        isProxy: Bool = false
    ) {
        self.stubbedServerTrust = serverTrust
        self.stubbedIsProxy = isProxy
        super.init(host: host, port: port, protocol: `protocol`, realm: nil, authenticationMethod: authenticationMethod)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var serverTrust: SecTrust? {
        return stubbedServerTrust
    }

    override func isProxy() -> Bool {
        return stubbedIsProxy
    }
}

    private func makeChallenge(
        host: String = "127.0.0.1",
        port: Int = 50001,
        `protocol`: String = "https",
        authenticationMethod: String = NSURLAuthenticationMethodServerTrust,
        serverTrust: SecTrust? = nil,
        isProxy: Bool = false
    ) -> URLAuthenticationChallenge {
        let space = FakeProtectionSpace(
            host: host,
            port: port,
            protocol: `protocol`,
            authenticationMethod: authenticationMethod,
            serverTrust: serverTrust,
            isProxy: isProxy
        )
        return URLAuthenticationChallenge(
            protectionSpace: space,
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: DummyChallengeSender()
        )
    }

    private func makeTask(url: URL, method: String = "POST") -> (URLSession, URLSessionDataTask) {
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        request.httpMethod = method
        let task = session.dataTask(with: request)
        return (session, task)
    }

    func testFixedRequestBodyDataAndConstants() throws {
        let bodyData = AntigravityLoopbackHTTPClient.fixedRequestBodyData
        guard let jsonObject = try JSONSerialization.jsonObject(with: bodyData) as? [String: String] else {
            XCTFail("Body data must be valid JSON dictionary")
            return
        }

        XCTAssertEqual(jsonObject["ideName"], "antigravity")
        XCTAssertEqual(jsonObject["extensionName"], "antigravity")
        XCTAssertEqual(jsonObject["locale"], "en")
        XCTAssertEqual(jsonObject["ideVersion"], "unknown")
    }

    /// T4. No system or PAC proxy may carry a loopback request. Over plain HTTP a proxy would see the CSRF token
    /// (plan 2026-12-17-agy-child-plain-http.md, review A1).
    func testSessionConfigurationUsesNoProxyAndKeepsItsLimits() {
        let config = AntigravityLoopbackHTTPClient.makeSessionConfiguration()
        XCTAssertNotNil(config.connectionProxyDictionary, "nil means the system proxy settings apply")
        XCTAssertEqual(config.connectionProxyDictionary?.count, 0)
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertEqual(config.timeoutIntervalForRequest, 3.0)
        XCTAssertEqual(config.timeoutIntervalForResource, 3.0)
    }

    func testPortValidationRejectsInvalidPorts() async throws {
        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        let csrf = SecretString("token_123")

        // Port 0
        do {
            _ = try await client.probeGetUnleashData(port: 0, csrfToken: csrf)
            XCTFail("Expected port out of range error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity port out of range")
        }

        // Port -1
        do {
            _ = try await client.retrieveUserQuotaSummary(port: -1, csrfToken: csrf)
            XCTFail("Expected port out of range error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity port out of range")
        }

        // Port 70000
        do {
            _ = try await client.retrieveUserQuotaSummary(port: 70000, csrfToken: csrf)
            XCTFail("Expected port out of range error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity port out of range")
        }
    }

    func testValidateJSONDepthWithinLimit() throws {
        let validDict: [String: Any] = [
            "level1": [
                "level2": [
                    "level3": [
                        "level4": "value"
                    ]
                ]
            ]
        ]
        XCTAssertNoThrow(try AntigravityLoopbackHTTPClient.validateJSONDepth(validDict, currentDepth: 1, maxDepth: 10))
    }

    func testValidateJSONDepthExceedingLimitThrowsInvalidPayload() throws {
        var deepDict: [String: Any] = ["val": "bottom"]
        for i in (1...12).reversed() {
            deepDict = ["level\(i)": deepDict]
        }

        XCTAssertThrowsError(try AntigravityLoopbackHTTPClient.validateJSONDepth(deepDict, currentDepth: 1, maxDepth: 10)) { error in
            guard case ReadFailure.invalidPayload(let msg) = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Antigravity response exceeded maximum JSON nesting depth")
        }
    }

    func testContentTypeValidationAcceptsValidApplicationJSONVariants() throws {
        XCTAssertTrue(AntigravityLoopbackHTTPClient.isValidJSONContentType("application/json"))
        XCTAssertTrue(AntigravityLoopbackHTTPClient.isValidJSONContentType("APPLICATION/JSON"))
        XCTAssertTrue(AntigravityLoopbackHTTPClient.isValidJSONContentType("application/json; charset=utf-8"))
        XCTAssertTrue(AntigravityLoopbackHTTPClient.isValidJSONContentType("application/json;charset=UTF-8"))

        XCTAssertFalse(AntigravityLoopbackHTTPClient.isValidJSONContentType("text/html"))
        XCTAssertFalse(AntigravityLoopbackHTTPClient.isValidJSONContentType("text/plain"))
        XCTAssertFalse(AntigravityLoopbackHTTPClient.isValidJSONContentType(nil))
    }

    func testSentinelSecretNeverAppearsInErrorDescriptions() async {
        let sentinelToken = "SUPER_SECRET_CSRF_SENTINEL_CLIENT_TEST_998877"
        let client = AntigravityLoopbackHTTPClient(scheme: .https)

        do {
            // Port not running
            _ = try await client.retrieveUserQuotaSummary(port: 59999, csrfToken: SecretString(sentinelToken))
            XCTFail("Expected connection failure")
        } catch {
            let desc = String(describing: error)
            let loc = error.localizedDescription
            XCTAssertFalse(desc.contains(sentinelToken), "Error description must not contain secret token")
            XCTAssertFalse(loc.contains(sentinelToken), "Localized description must not contain secret token")
        }
    }

    // MARK: - Direct ScopedTLSDelegate Challenge Condition Tests

    func testChallengeHandlerRejectsNonServerTrustAuthenticationMethod() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(
            host: "127.0.0.1",
            port: 50001,
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic,
            serverTrust: trust
        )

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        var returnedCredential: URLCredential?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, credential in
            returnedDisposition = disposition
            returnedCredential = credential
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
        XCTAssertNil(returnedCredential)
    }

    func testChallengeHandlerRejectsWrongProtectionSpaceHost() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(
            host: "127.0.0.2",
            port: 50001,
            authenticationMethod: NSURLAuthenticationMethodServerTrust,
            serverTrust: trust
        )

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsWrongProtectionSpacePort() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(
            host: "127.0.0.1",
            port: 50002, // Wrong port in protection space
            authenticationMethod: NSURLAuthenticationMethodServerTrust,
            serverTrust: trust
        )

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsProxyProtectionSpace() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(
            host: "127.0.0.1",
            port: 50001,
            authenticationMethod: NSURLAuthenticationMethodServerTrust,
            serverTrust: trust,
            isProxy: true
        )

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsMissingServerTrust() throws {
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(
            host: "127.0.0.1",
            port: 50001,
            authenticationMethod: NSURLAuthenticationMethodServerTrust,
            serverTrust: nil
        )

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsNonHTTPSRequest() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "http://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsWrongRequestHost() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://localhost:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsWrongRequestPort() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50002/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsNonHTTPSProtectionSpaceProtocol() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, protocol: "http", serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsWrongRequestPath() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/expected/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/different/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsRequestWithQuery() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path?param=evil")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsRequestWithFragment() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path#fragment")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsRequestWithUsernameOnly() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://user@127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    /// Verifies that user-info containing a password is rejected.
    /// Note: Foundation URL represents `https://:pass@host` with `user == ""` (empty non-nil string) and `password == "pass"`.
    /// `url.user == nil && url.password == nil` form the defense-in-depth composite no-user-info invariant.
    func testChallengeHandlerRejectsRequestWithPasswordOnly() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://:pass@127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsNonPOSTMethod() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!, method: "GET")
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge)
    }

    func testChallengeHandlerRejectsNumericHostVariants() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let variants = [
            "2130706433",          // Integer IPv4 representation
            "0177.0.0.1",           // Octal leading zero representation
            "0x7f.0.0.1",           // Hexadecimal representation
            "127.1",                // Shortened 2-part IPv4 representation
            "127.0.1",              // Shortened 3-part IPv4 representation
            "127.0.0.01"            // Padded octet
        ]

        for variant in variants {
            let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
            let (session, task) = makeTask(url: URL(string: "https://\(variant):50001/path")!)
            defer { session.invalidateAndCancel() }

            // Challenge with variant in protection space
            let challenge1 = makeChallenge(host: variant, port: 50001, serverTrust: trust)
            var returnedDisposition1: URLSession.AuthChallengeDisposition?
            delegate.urlSession(session, task: task, didReceive: challenge1) { disposition, _ in
                returnedDisposition1 = disposition
            }
            XCTAssertEqual(
                returnedDisposition1,
                .cancelAuthenticationChallenge,
                "Variant \(variant) must be rejected when present in protectionSpace"
            )

            // Challenge with 127.0.0.1 in protection space but variant in URL
            let challenge2 = makeChallenge(host: "127.0.0.1", port: 50001, serverTrust: trust)
            var returnedDisposition2: URLSession.AuthChallengeDisposition?
            delegate.urlSession(session, task: task, didReceive: challenge2) { disposition, _ in
                returnedDisposition2 = disposition
            }
            XCTAssertEqual(
                returnedDisposition2,
                .cancelAuthenticationChallenge,
                "Variant \(variant) must be rejected when present in URL"
            )
        }
    }

    func testChallengeHandlerAcceptsWhenAllConditionsMatch() throws {
        let trust = try XCTUnwrap(makeTestServerTrust())
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!, method: "POST")
        defer { session.invalidateAndCancel() }

        let challenge = makeChallenge(
            host: "127.0.0.1",
            port: 50001,
            authenticationMethod: NSURLAuthenticationMethodServerTrust,
            serverTrust: trust
        )

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        var returnedCredential: URLCredential?
        delegate.urlSession(session, task: task, didReceive: challenge) { disposition, credential in
            returnedDisposition = disposition
            returnedCredential = credential
        }

        XCTAssertEqual(returnedDisposition, .useCredential)
        XCTAssertNotNil(returnedCredential)
    }

    func testRedirectRefusalReturnsNilRequest() throws {
        let delegate = ScopedTLSDelegate(expectedPort: 50001, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let redirectResponse = HTTPURLResponse(
            url: URL(string: "https://127.0.0.1:50001/path")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: ["Location": "https://evil.com"]
        )!
        let newRequest = URLRequest(url: URL(string: "https://evil.com")!)

        var returnedRequest: URLRequest? = newRequest
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: redirectResponse, newRequest: newRequest) { request in
            returnedRequest = request
        }

        XCTAssertNil(returnedRequest, "Must refuse redirects by returning nil")
    }

    func testTaskHolderPreCancelledCancelsSessionAndTaskImmediatelyOnSet() throws {
        let holder = TaskHolder()
        holder.cancel()
        XCTAssertTrue(holder.wasCancelled)

        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://127.0.0.1:50001/path")!)

        holder.set(session: session, task: task)
        XCTAssertEqual(task.state, .canceling, "Pre-cancelled TaskHolder must cancel newly set task immediately without resuming")
    }

    func testDelegateParentCancellationTakesPrecedenceOverSimultaneousLimitError() throws {
        var completedResult: Result<(HTTPURLResponse, Data), Error>?
        let delegate = ScopedTLSDelegate(
            expectedPort: 50001,
            expectedPath: "/path",
            isCallerCancelled: { true }
        ) { result in
            completedResult = result
        }

        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        // Simulate over-limit chunk arrival
        let chunkData = Data(repeating: 0x41, count: 1024 * 1024 + 1)
        delegate.urlSession(session, dataTask: task, didReceive: chunkData)

        // Complete with cancellation error
        let cancelError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        delegate.urlSession(session, task: task, didCompleteWithError: cancelError)

        guard let result = completedResult else {
            XCTFail("Delegate must complete")
            return
        }

        switch result {
        case .success:
            XCTFail("Expected failure")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Caller cancellation must take strict precedence over over-limit error")
        }
    }

    private final class LifetimeProbe: @unchecked Sendable {}

    func testDelegateInvokesNetworkErrorCodeObserverForNSURLError() throws {
        var callCount = 0
        var observedCode: Int?
        var probe: LifetimeProbe? = LifetimeProbe()
        weak var weakProbe = probe
        var probeAliveInCompletion: Bool?

        let delegate = ScopedTLSDelegate(
            expectedPort: 50001,
            expectedPath: "/path",
            onNetworkErrorCode: { [probe] code in
                _ = probe
                callCount += 1
                observedCode = code
            }
        ) { _ in
            probeAliveInCompletion = (weakProbe != nil)
        }
        probe = nil

        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let connectError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        delegate.urlSession(session, task: task, didCompleteWithError: connectError)

        XCTAssertEqual(callCount, 1, "Observer must be called exactly once")
        XCTAssertEqual(observedCode, NSURLErrorCannotConnectToHost)
        XCTAssertEqual(probeAliveInCompletion, false, "Observer reference must be released before completion runs")
        XCTAssertNil(weakProbe, "Observer reference must be deallocated")
    }

    func testDelegateDoesNotInvokeObserverForForeignErrorDomain() throws {
        var callCount = 0
        var completedResult: Result<(HTTPURLResponse, Data), Error>?
        var probe: LifetimeProbe? = LifetimeProbe()
        weak var weakProbe = probe
        var probeAliveInCompletion: Bool?

        let delegate = ScopedTLSDelegate(
            expectedPort: 50001,
            expectedPath: "/path",
            onNetworkErrorCode: { [probe] _ in
                _ = probe
                callCount += 1
            }
        ) { result in
            probeAliveInCompletion = (weakProbe != nil)
            completedResult = result
        }
        probe = nil

        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let foreignError = NSError(
            domain: NSPOSIXErrorDomain,
            code: 61,
            userInfo: [NSLocalizedDescriptionKey: "secret-token-key-should-never-leak-12345"]
        )
        delegate.urlSession(session, task: task, didCompleteWithError: foreignError)

        XCTAssertEqual(callCount, 0, "Observer must not be called for foreign error domain")
        XCTAssertEqual(probeAliveInCompletion, false, "Observer reference must be released before foreign error completion runs")
        XCTAssertNil(weakProbe, "Observer reference must be deallocated")
        guard case .failure(let error) = completedResult, let failure = error as? ReadFailure else {
            XCTFail("Expected ReadFailure")
            return
        }
        XCTAssertEqual(failure, ReadFailure.transport("Antigravity loopback connection failed"))
    }

    func testDelegateDoesNotInvokeObserverWhenCallerCancelled() throws {
        var callCount = 0
        var probe: LifetimeProbe? = LifetimeProbe()
        weak var weakProbe = probe
        var probeAliveInCompletion: Bool?

        let delegate = ScopedTLSDelegate(
            expectedPort: 50001,
            expectedPath: "/path",
            isCallerCancelled: { true },
            onNetworkErrorCode: { [probe] _ in
                _ = probe
                callCount += 1
            }
        ) { _ in
            probeAliveInCompletion = (weakProbe != nil)
        }
        probe = nil

        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let connectError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        delegate.urlSession(session, task: task, didCompleteWithError: connectError)

        XCTAssertEqual(callCount, 0, "Observer must not be called when caller is cancelled")
        XCTAssertEqual(probeAliveInCompletion, false, "Observer reference must be released before caller-cancelled completion runs")
        XCTAssertNil(weakProbe, "Observer reference must be deallocated")
    }

    func testDelegateDoesNotInvokeObserverWhenOversizeLimitExceeded() throws {
        var callCount = 0
        var completedResult: Result<(HTTPURLResponse, Data), Error>?
        var probe: LifetimeProbe? = LifetimeProbe()
        weak var weakProbe = probe
        var probeAliveInCompletion: Bool?

        let delegate = ScopedTLSDelegate(
            expectedPort: 50001,
            expectedPath: "/path",
            onNetworkErrorCode: { [probe] _ in
                _ = probe
                callCount += 1
            }
        ) { result in
            probeAliveInCompletion = (weakProbe != nil)
            completedResult = result
        }
        probe = nil

        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
        defer { session.invalidateAndCancel() }

        let chunkData = Data(repeating: 0x41, count: 1024 * 1024 + 1)
        delegate.urlSession(session, dataTask: task, didReceive: chunkData)

        let cancelError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        delegate.urlSession(session, task: task, didCompleteWithError: cancelError)

        XCTAssertEqual(callCount, 0, "Observer must not be called for oversize payload cancellation")
        XCTAssertEqual(probeAliveInCompletion, false, "Observer reference must be released before oversize completion runs")
        XCTAssertNil(weakProbe, "Observer reference must be deallocated")
        guard case .failure(let error) = completedResult, let failure = error as? ReadFailure else {
            XCTFail("Expected ReadFailure")
            return
        }
        XCTAssertEqual(failure, ReadFailure.invalidPayload("Antigravity response exceeded 1 MiB limit"))
    }

    func testDelegateClearsObserverOnAllTerminalCompletionPaths() throws {
        // 1. Success path
        do {
            var probe: LifetimeProbe? = LifetimeProbe()
            weak var weakProbe = probe
            var probeAliveInCompletion: Bool?
            let delegate = ScopedTLSDelegate(
                expectedPort: 50001,
                expectedPath: "/path",
                onNetworkErrorCode: { [probe] _ in _ = probe }
            ) { _ in
                probeAliveInCompletion = (weakProbe != nil)
            }
            probe = nil
            let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
            defer { session.invalidateAndCancel() }
            let http = HTTPURLResponse(
                url: URL(string: "https://127.0.0.1:50001/path")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            delegate.urlSession(session, dataTask: task, didReceive: http) { _ in }
            delegate.urlSession(session, task: task, didCompleteWithError: nil)
            XCTAssertEqual(probeAliveInCompletion, false, "Observer must be released before success completion")
            XCTAssertNil(weakProbe, "Observer must be deallocated on success")
        }

        // 2. Non-HTTP response path
        do {
            var probe: LifetimeProbe? = LifetimeProbe()
            weak var weakProbe = probe
            var probeAliveInCompletion: Bool?
            let delegate = ScopedTLSDelegate(
                expectedPort: 50001,
                expectedPath: "/path",
                onNetworkErrorCode: { [probe] _ in _ = probe }
            ) { _ in
                probeAliveInCompletion = (weakProbe != nil)
            }
            probe = nil
            let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
            defer { session.invalidateAndCancel() }
            delegate.urlSession(session, task: task, didCompleteWithError: nil)
            XCTAssertEqual(probeAliveInCompletion, false, "Observer must be released before non-HTTP completion")
            XCTAssertNil(weakProbe, "Observer must be deallocated on non-HTTP")
        }

        // 3. Error-free over-limit path
        do {
            var probe: LifetimeProbe? = LifetimeProbe()
            weak var weakProbe = probe
            var probeAliveInCompletion: Bool?
            let delegate = ScopedTLSDelegate(
                expectedPort: 50001,
                expectedPath: "/path",
                onNetworkErrorCode: { [probe] _ in _ = probe }
            ) { _ in
                probeAliveInCompletion = (weakProbe != nil)
            }
            probe = nil
            let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:50001/path")!)
            defer { session.invalidateAndCancel() }
            let chunkData = Data(repeating: 0x41, count: 1024 * 1024 + 1)
            delegate.urlSession(session, dataTask: task, didReceive: chunkData)
            delegate.urlSession(session, task: task, didCompleteWithError: nil)
            XCTAssertEqual(probeAliveInCompletion, false, "Observer must be released before error-free over-limit completion")
            XCTAssertNil(weakProbe, "Observer must be deallocated on error-free over-limit")
        }
    }

    func testRPCPathConstants() throws {
        XCTAssertEqual(AntigravityLoopbackHTTPClient.unleashPath, "/exa.language_server_pb.LanguageServerService/GetUnleashData")
        XCTAssertEqual(AntigravityLoopbackHTTPClient.quotaPath, "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary")
    }

    // MARK: - PostExecutor and HTTP Observer Seam Tests

    private final class StatusBox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []

        func add(_ v: Int) {
            lock.lock()
            defer { lock.unlock() }
            values.append(v)
        }

        var all: [Int] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    private final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set() {
            lock.lock()
            defer { lock.unlock() }
            value = true
        }

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    func testPublicClientObserverDeliveryWithPostExecutor() async throws {
        let box = StatusBox()
        let client = AntigravityLoopbackHTTPClient { port, path, csrfToken, _, onNetworkErrorCode in
            XCTAssertEqual(port, 50001)
            XCTAssertEqual(path, AntigravityLoopbackHTTPClient.quotaPath)
            XCTAssertEqual(csrfToken?.reveal(), "test-csrf")
            return (status: 401, contentType: "application/json", data: Data("{}".utf8))
        }

        do {
            _ = try await client.retrieveUserQuotaSummary(
                port: 50001,
                csrfToken: SecretString("test-csrf"),
                onNetworkErrorCode: nil,
                onHTTPStatus: { status in box.add(status) }
            )
            XCTFail("Expected HTTP 401 transport failure")
        } catch let ReadFailure.transport(message) {
            XCTAssertEqual(message, "Antigravity quota request returned HTTP 401")
        }

        XCTAssertEqual(box.all, [401], "Observer must be called with exact HTTP status")
    }

    func testPublicClientObserverNotInvokedOnNetworkOrTransportError() async throws {
        let box = StatusBox()
        let client = AntigravityLoopbackHTTPClient { _, _, _, _, onNetworkErrorCode in
            onNetworkErrorCode?(-1004)
            throw ReadFailure.transport("Antigravity loopback connection failed")
        }

        do {
            _ = try await client.retrieveUserQuotaSummary(
                port: 50001,
                csrfToken: nil,
                onNetworkErrorCode: nil,
                onHTTPStatus: { status in box.add(status) }
            )
            XCTFail("Expected transport failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity loopback connection failed")
        }

        XCTAssertTrue(box.all.isEmpty, "Observer must not be called when transport throws")
    }

    func testPublicClientObserverDeliveredForHTTP500() async throws {
        let box = StatusBox()
        let client = AntigravityLoopbackHTTPClient { _, _, _, _, _ in
            (status: 500, contentType: "application/json", data: Data("{}".utf8))
        }

        do {
            _ = try await client.retrieveUserQuotaSummary(
                port: 50001,
                csrfToken: nil,
                onNetworkErrorCode: nil,
                onHTTPStatus: { status in box.add(status) }
            )
            XCTFail("Expected HTTP 500 transport failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity quota request returned HTTP 500")
        }

        XCTAssertEqual(box.all, [500], "HTTP 500 observer must be delivered")
    }

    func testPublicClientInvalidHTTPStatusOutsideBoundsRejection() async throws {
        for invalidStatus in [99, 42, 600, 999] {
            let box = StatusBox()
            let client = AntigravityLoopbackHTTPClient { _, _, _, _, _ in
                (status: invalidStatus, contentType: "application/json", data: Data("{}".utf8))
            }
            do {
                _ = try await client.retrieveUserQuotaSummary(
                    port: 50001,
                    csrfToken: nil,
                    onNetworkErrorCode: nil,
                    onHTTPStatus: { status in box.add(status) }
                )
                XCTFail("Expected invalid HTTP status error for status \(invalidStatus)")
            } catch let ReadFailure.transport(msg) {
                XCTAssertEqual(msg, "Antigravity quota request returned invalid HTTP status")
                XCTAssertFalse(msg.contains("\(invalidStatus)"), "Invalid status \(invalidStatus) must not be printed in error")
            }
            XCTAssertTrue(box.all.isEmpty, "Status \(invalidStatus) must not be delivered to observer")
        }
    }

    func testPublicClientObserverNotInvokedWhenCallerCancelled() async throws {
        let box = StatusBox()
        let started = FlagBox()
        let client = AntigravityLoopbackHTTPClient { _, _, _, _, _ in
            started.set()
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CancellationError()
        }

        let task = Task {
            try await client.retrieveUserQuotaSummary(
                port: 50001,
                csrfToken: nil,
                onNetworkErrorCode: nil,
                onHTTPStatus: { status in box.add(status) }
            )
        }

        while !started.isSet {
            try await Task.sleep(for: .milliseconds(1))
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected
        }

        XCTAssertTrue(box.all.isEmpty, "Cancelled task must not invoke observer")
    }

    func testPublicClientObserverDeliveredForHTTP200InvalidPayload() async throws {
        let box = StatusBox()
        let client = AntigravityLoopbackHTTPClient { _, _, _, _, _ in
            (status: 200, contentType: "text/plain", data: Data("not-json".utf8))
        }

        do {
            _ = try await client.retrieveUserQuotaSummary(
                port: 50001,
                csrfToken: nil,
                onNetworkErrorCode: nil,
                onHTTPStatus: { status in box.add(status) }
            )
            XCTFail("Expected invalid payload error")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Antigravity response Content-Type must be application/json")
        }

        XCTAssertEqual(box.all, [200], "HTTP 200 observer must be delivered before body validation")
    }

    func testProductionDefaultPostExecutorInitialisation() async {
        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        // Calling with invalid port verifies production initializer is wired and executes pre-flight checks
        do {
            _ = try await client.probeGetUnleashData(port: 0, csrfToken: nil)
            XCTFail("Expected port out of range")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity port out of range")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testOldOverloadsDelegateCorrectly() async throws {
        let validPayload = Data("{\"user\":{\"name\":\"test\"}}".utf8)
        let client = AntigravityLoopbackHTTPClient { _, _, _, _, onNetworkErrorCode in
            onNetworkErrorCode?(-1004)
            return (status: 200, contentType: "application/json", data: validPayload)
        }

        // 2-arg overload
        let data2 = try await client.retrieveUserQuotaSummary(port: 50001, csrfToken: nil)
        XCTAssertEqual(data2, validPayload)

        // 3-arg overload: must forward onNetworkErrorCode to postExecutor
        let receivedCodeBox = StatusBox()
        let data3 = try await client.retrieveUserQuotaSummary(
            port: 50001,
            csrfToken: nil,
            onNetworkErrorCode: { code in receivedCodeBox.add(code) }
        )
        XCTAssertEqual(data3, validPayload)
        XCTAssertEqual(receivedCodeBox.all, [-1004], "3-argument overload must forward onNetworkErrorCode to 4-argument implementation")
    }

    // MARK: - Compatibility Conformer Tests

    private final class TwoArgOnlyConformer: AntigravityLoopbackClient, @unchecked Sendable {
        let callBox = StatusBox()
        func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
        func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
            callBox.add(port)
            return Data("{\"ok\":true}".utf8)
        }
    }

    private final class ThreeArgOnlyConformer: AntigravityLoopbackClient, @unchecked Sendable {
        let callBox = StatusBox()
        func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
        func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
            fatalError("Must not be called when 3-arg is implemented")
        }
        func retrieveUserQuotaSummary(
            port: Int,
            csrfToken: SecretString?,
            onNetworkErrorCode: (@Sendable (Int) -> Void)?
        ) async throws -> Data {
            callBox.add(port)
            onNetworkErrorCode?(-1004)
            return Data("{\"ok\":true}".utf8)
        }
    }

    func testCompatibilityConformersTwoArgAndThreeArg() async throws {
        // Conformer implementing only 2-arg method called with 4 args
        let twoArgConformer = TwoArgOnlyConformer()
        let twoArg: any AntigravityLoopbackClient = twoArgConformer
        let box2 = StatusBox()
        let res2 = try await twoArg.retrieveUserQuotaSummary(
            port: 50001,
            csrfToken: nil,
            onNetworkErrorCode: nil,
            onHTTPStatus: { status in box2.add(status) }
        )
        XCTAssertEqual(twoArgConformer.callBox.all, [50001])
        XCTAssertFalse(res2.isEmpty)
        XCTAssertTrue(box2.all.isEmpty, "Compatibility conformer does not support HTTP observer")

        // Conformer implementing only 3-arg method called with 4 args
        let threeArgConformer = ThreeArgOnlyConformer()
        let threeArg: any AntigravityLoopbackClient = threeArgConformer
        let netBox = StatusBox()
        let box3 = StatusBox()
        let res3 = try await threeArg.retrieveUserQuotaSummary(
            port: 50002,
            csrfToken: nil,
            onNetworkErrorCode: { code in netBox.add(code) },
            onHTTPStatus: { status in box3.add(status) }
        )
        XCTAssertEqual(threeArgConformer.callBox.all, [50002])
        XCTAssertEqual(netBox.all, [-1004], "3-arg conformer observer must be preserved via delegation")
        XCTAssertTrue(box3.all.isEmpty, "3-arg conformer does not support HTTP observer")
        XCTAssertFalse(res3.isEmpty)
    }

    func testPublicClientDiscardedPartialResponseDoesNotInvokeHTTPObserver() async throws {
        let box = StatusBox()

        let client = AntigravityLoopbackHTTPClient(postExecutor: { port, path, csrfToken, body, onNetworkCode in
            try await withCheckedThrowingContinuation { continuation in
                let delegate = ScopedTLSDelegate(
                    expectedPort: port,
                    expectedPath: path,
                    onNetworkErrorCode: onNetworkCode
                ) { result in
                    continuation.resume(with: result.map { resp, data in
                        (status: resp.statusCode, contentType: resp.value(forHTTPHeaderField: "Content-Type"), data: data)
                    })
                }

                let (session, task) = self.makeTask(url: URL(string: "https://127.0.0.1:\(port)\(path)")!)
                defer { session.invalidateAndCancel() }

                // 1. Delegate receives HTTP 200 response headers
                let httpResponse = HTTPURLResponse(
                    url: URL(string: "https://127.0.0.1:\(port)\(path)")!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                delegate.urlSession(session, dataTask: task, didReceive: httpResponse) { _ in }

                // 2. Body transfer fails with network connection lost before completion
                let connectionError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
                delegate.urlSession(session, task: task, didCompleteWithError: connectionError)
            }
        })

        do {
            _ = try await client.retrieveUserQuotaSummary(
                port: 50001,
                csrfToken: nil,
                onNetworkErrorCode: nil,
                onHTTPStatus: { status in
                    box.add(status)
                }
            )
            XCTFail("Expected failure on connection lost")
        } catch let ReadFailure.transport(msg) {
            XCTAssertTrue(msg.contains("Antigravity loopback connection failed"))
        }

        XCTAssertEqual(box.all, [], "Discarded partial response must not invoke HTTP status observer")
    }
}
