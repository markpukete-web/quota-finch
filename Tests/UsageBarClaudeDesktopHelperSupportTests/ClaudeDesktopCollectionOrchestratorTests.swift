import Darwin
import Foundation
import SQLite3
import CommonCrypto
import CryptoKit
import XCTest
import UsageBarDomain
import UsageBarProviders
import UsageBarRuntime
@testable import UsageBarClaudeDesktopHelperSupport

final class MockDesktopURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requestHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
    static let lock = NSLock()

    static func setHandler(_ handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        defer { lock.unlock() }
        requestHandler = handler
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        MockDesktopURLProtocol.lock.lock()
        let handler = MockDesktopURLProtocol.requestHandler
        MockDesktopURLProtocol.lock.unlock()

        guard let handler else {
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

    override func stopLoading() {}
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func append(_ req: URLRequest) {
        lock.lock()
        requests.append(req)
        lock.unlock()
    }
    var all: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

private final class CountingClockHelper: @unchecked Sendable {
    private let lock = NSLock()
    private var sequence: [Double]
    private var index = 0

    init(sequence: [Double]) {
        self.sequence = sequence
    }

    func nextRemaining() -> Double {
        lock.lock()
        defer { lock.unlock() }
        if index < sequence.count {
            let val = sequence[index]
            index += 1
            return val
        }
        return sequence.last ?? 0.0
    }
}

private final class AlarmRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var alarms: [UInt32] = []

    func record(_ sec: UInt32) {
        lock.lock()
        alarms.append(sec)
        lock.unlock()
    }

    var recorded: [UInt32] {
        lock.lock()
        defer { lock.unlock() }
        return alarms
    }
}

final class ClaudeDesktopCollectionOrchestratorTests: XCTestCase {
    private var tempDirectory: URL!
    private var testCookiesPath: String!
    private let testPassword = "test-encryption-key-pass"
    private let validOrgUUID = "d74c9d91-1d5e-4b02-a62e-0c79a4621a5d"
    private let testSessionKey = "test-sk-session-secret-octets-valid"

    override func setUpWithError() throws {
        try super.setUpWithError()
        signal(SIGALRM, SIG_IGN)
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let realTmp = realpath(FileManager.default.temporaryDirectory.path, &buf) != nil
            ? String(cString: buf)
            : FileManager.default.temporaryDirectory.path
        tempDirectory = URL(fileURLWithPath: realTmp).appendingPathComponent("orchestrator-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        testCookiesPath = tempDirectory.appendingPathComponent("Cookies").path

        guard let key = deriveAES128Key(password: testPassword) else {
            fatalError("Key derivation failed")
        }
        createValidDatabase(path: testCookiesPath, key: key, sessionKey: testSessionKey, orgUUID: validOrgUUID)
    }

    override func tearDown() {
        signal(SIGALRM, SIG_DFL)
        super.tearDown()
        MockDesktopURLProtocol.lock.lock()
        MockDesktopURLProtocol.requestHandler = nil
        MockDesktopURLProtocol.lock.unlock()
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDesktopURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeEncryptedBlob(payload: String, hostKey: String, key: Data) -> Data {
        let hostHash = Data(SHA256.hash(data: Data(hostKey.utf8)))
        var plaintext = hostHash
        plaintext.append(Data(payload.utf8))

        let padLen = 16 - (plaintext.count % 16)
        plaintext.append(contentsOf: repeatElement(UInt8(padLen), count: padLen))

        let iv = Data(repeating: 0x20, count: 16)
        var ciphertext = Data(count: plaintext.count)
        var numBytesEncrypted: size_t = 0

        _ = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                plaintext.withUnsafeBytes { plainBytes in
                    ciphertext.withUnsafeMutableBytes { cipherBytes in
                        CCCrypt(
                            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                            keyBytes.baseAddress, 16, ivBytes.baseAddress,
                            plainBytes.baseAddress, plaintext.count,
                            cipherBytes.baseAddress, cipherBytes.count, &numBytesEncrypted
                        )
                    }
                }
            }
        }

        var blob = Data([0x76, 0x31, 0x30])
        blob.append(ciphertext)
        return blob
    }

    private func createValidDatabase(path: String, key: Data, sessionKey: String, orgUUID: String) {
        var db: OpaquePointer? = nil
        guard sqlite3_open(path, &db) == SQLITE_OK, let db = db else { fatalError() }
        defer { sqlite3_close(db) }

        let metaSQL = "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES ('version', '24'), ('last_compatible_version', '24');"
        guard sqlite3_exec(db, metaSQL, nil, nil, nil) == SQLITE_OK else { fatalError() }

        let cookiesSQL = "CREATE TABLE cookies (name TEXT, host_key TEXT, path TEXT, encrypted_value BLOB, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER);"
        guard sqlite3_exec(db, cookiesSQL, nil, nil, nil) == SQLITE_OK else { fatalError() }

        func insert(name: String, host: String, blob: Data, secure: Int, httpOnly: Int) {
            var stmt: OpaquePointer? = nil
            let sql = "INSERT INTO cookies VALUES (?, ?, ?, ?, 0, ?, ?);"
            sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, name, -1, transient)
            sqlite3_bind_text(stmt, 2, host, -1, transient)
            sqlite3_bind_text(stmt, 3, "/", -1, transient)
            _ = blob.withUnsafeBytes { ptr in
                sqlite3_bind_blob(stmt, 4, ptr.baseAddress, Int32(blob.count), transient)
            }
            sqlite3_bind_int64(stmt, 5, Int64(secure))
            sqlite3_bind_int64(stmt, 6, Int64(httpOnly))
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }

        let sessionBlob = makeEncryptedBlob(payload: sessionKey, hostKey: "claude.ai", key: key)
        insert(name: "sessionKey", host: "claude.ai", blob: sessionBlob, secure: 1, httpOnly: 1)

        let orgBlob = makeEncryptedBlob(payload: orgUUID, hostKey: "claude.ai", key: key)
        insert(name: "lastActiveOrg", host: "claude.ai", blob: orgBlob, secure: 1, httpOnly: 0)
    }

    private func mockKeychainQuery() -> KeychainQueryFn {
        let pass = testPassword
        return { _, itemPtr in
            itemPtr?.pointee = Data(pass.utf8) as CFTypeRef
            return errSecSuccess
        }
    }

    func testInvalidCLIArgumentsExit2() async {
        var errOutput = ""
        let exit1 = await dispatchHelperCLI(
            args: ["prog"],
            printError: { errOutput = $0 }
        )
        XCTAssertEqual(exit1, 2)
        XCTAssertTrue(errOutput.contains("Usage:"))

        let exit2 = await dispatchHelperCLI(
            args: ["prog", "--invalid"],
            printError: { errOutput = $0 }
        )
        XCTAssertEqual(exit2, 2)

        let exit3 = await dispatchHelperCLI(
            args: ["prog", "--collect", "--extra"],
            printError: { errOutput = $0 }
        )
        XCTAssertEqual(exit3, 2)
    }

    func testLocalFailureSuppressesNetwork() async {
        let networkAttempted = AtomicFlag()
        MockDesktopURLProtocol.setHandler { _ in
            networkAttempted.set()
            let resp = HTTPURLResponse(url: URL(string: "https://claude.ai")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            queryFn: { _, _ in errSecItemNotFound },
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertFalse(networkAttempted.isSet, "Zero network requests must be made when local check fails")
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["kind"] as? String, "failure")
        XCTAssertEqual(json?["reason"] as? String, "missing")
    }

    func testLocalSQLiteFailureCarriesItsCode() async throws {
        var db: OpaquePointer? = nil
        XCTAssertEqual(sqlite3_open(testCookiesPath, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE cookies DROP COLUMN is_httponly;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(emittedData)) as? [String: Any])
        XCTAssertEqual(json["reason"] as? String, "schema_projection_unavailable")
        XCTAssertEqual(json["sqlite_code"] as? Int, Int(SQLITE_ERROR))
        XCTAssertEqual(Set(json.keys), ["v", "kind", "reason", "sqlite_code"])
    }

    func testCallbackBeforeFailedAccessSuppressesNetwork() async {
        let networkAttempted = AtomicFlag()
        MockDesktopURLProtocol.setHandler { _ in
            networkAttempted.set()
            let resp = HTTPURLResponse(url: URL(string: "https://claude.ai")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        let mockSession = makeMockSession()
        let pass = testPassword
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: { _, itemPtr in
                itemPtr?.pointee = Data(pass.utf8) as CFTypeRef
                return errSecAuthFailed
            },
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertFalse(networkAttempted.isSet, "Network must be suppressed even if callback fired when access fails")
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["kind"] as? String, "failure")
        XCTAssertEqual(json?["reason"] as? String, "permission-required")
    }

    func testDeadlineChecksBeforeStage1AndStage2() async {
        let fakeClock = HelperClock(
            wallNow: { Date() },
            continuousRemaining: { 0.5 }
        )

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: fakeClock,
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "collect_deadline")
    }

    func testSelectedMembershipValidation() async {
        let otherOrgUUID = "e84c9d91-1d5e-4b02-a62e-0c79a4621a5e"
        let counter = AtomicCounter()

        MockDesktopURLProtocol.setHandler { request in
            counter.increment()
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(otherOrgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertEqual(counter.value, 1, "Must stop after organizations when selected org is not a member")
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "selected_org_not_member")
    }

    func testOrganizationsWholeArrayRejectionOnDuplicates() async {
        let counter = AtomicCounter()
        let orgUUID = validOrgUUID

        MockDesktopURLProtocol.setHandler { request in
            counter.increment()
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                // Array contains duplicate UUID
                let json = "[{\"uuid\":\"\(orgUUID)\"}, {\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertEqual(counter.value, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "organizations_shape")
    }

    func testOriginalCookieUsageAndFullSuccessSequence() async {
        let recorder = RequestRecorder()
        let orgUUID = validOrgUUID
        let expectedSessionKey = testSessionKey

        MockDesktopURLProtocol.setHandler { request in
            recorder.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"2026-09-13T20:00:00Z\",\"utilization\":46.0}}"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        let capturedRequests = recorder.all
        XCTAssertEqual(capturedRequests.count, 2, "Exactly 2 GET requests on success")

        for req in capturedRequests {
            XCTAssertEqual(req.httpMethod, "GET")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Cookie"), "sessionKey=\(expectedSessionKey)")
        }

        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["kind"] as? String, "success")
        XCTAssertEqual(json?["v"] as? Int, 2)
        let windows = json?["windows"] as? [[String: Any]]
        XCTAssertEqual(windows?.count, 1)
        XCTAssertEqual(windows?[0]["id"] as? String, "claude.five-hour")
        XCTAssertEqual(windows?[0]["used"] as? Double, 46.0)
        XCTAssertEqual(json?["free_resets"] as? [String: String], ["unreadable": "Skipped: five-hour window already closed"])
    }

    func testWindowOpenTriggersQueriedFreeResetsRequest() async throws {
        let recorder = RequestRecorder()
        let orgUUID = validOrgUUID
        let expectedSessionKey = testSessionKey
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200) // 2 h after now
        let resetISO = ISO8601DateFormatter().string(from: resetDate)

        MockDesktopURLProtocol.setHandler { request in
            recorder.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":99.0},\"cedar_ember\":{\"eligible\":true,\"ineligible_reason\":null,\"at_limit\":false,\"exhausted\":[],\"grants\":[{\"type\":\"full\",\"resets_left\":1,\"resets_total\":1,\"paused\":false,\"starts_at\":\"2026-09-22T16:00:00+00:00\",\"ends_at\":\"2026-10-22T16:00:00+00:00\",\"usable_now\":true,\"use_requires_limit\":false,\"gives_back_weekly\":false,\"unavailable_reason\":null,\"arm\":null}],\"next_grant_id\":\"g1\",\"paused_held\":false,\"weekly_resets_at\":\"2026-10-12T21:00:00+00:00\"}}"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        var emittedData: Data? = nil
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        let capturedRequests = recorder.all
        XCTAssertEqual(capturedRequests.count, 4, "Exactly 4 GET requests on window open")
        guard capturedRequests.count == 4 else {
            return XCTFail("Expected exactly 4 captured requests")
        }
        let thirdReq = capturedRequests[2]
        XCTAssertEqual(thirdReq.url?.absoluteString, "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1")
        XCTAssertEqual(thirdReq.httpMethod, "GET")
        XCTAssertEqual(thirdReq.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(thirdReq.value(forHTTPHeaderField: "Cookie"), "sessionKey=\(expectedSessionKey)")

        let data = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "success")
        let freeResets = try XCTUnwrap(json["free_resets"] as? [String: Any])
        XCTAssertEqual(freeResets["expiries_unix_seconds"] as? [Double], [1792684800])
        let windows = try XCTUnwrap(json["windows"] as? [[String: Any]])
        XCTAssertEqual(windows[0]["used"] as? Double, 46.0)
    }

    func testPurchasedCreditCollectedWhenWindowOpen() async throws {
        let recorder = RequestRecorder()
        let orgUUID = validOrgUUID
        let expectedSessionKey = testSessionKey
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)

        MockDesktopURLProtocol.setHandler { request in
            recorder.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = """
                {"five_hour":{"resets_at":"\(resetISO)","utilization":46.0},"extra_usage":{"is_enabled":true,"monthly_limit":3500,"used_credits":847.0,"decimal_places":2,"currency":"AUD"}}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":99.0},\"cedar_ember\":{\"eligible\":true,\"ineligible_reason\":null,\"at_limit\":false,\"exhausted\":[],\"grants\":[]}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/prepaid/credits" {
                let json = "{\"balance\":{\"money\":{\"amount_minor\":5492,\"exponent\":2,\"currency\":\"AUD\"}}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        var emittedData: Data? = nil
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        let capturedRequests = recorder.all
        XCTAssertEqual(capturedRequests.count, 4, "Exactly 4 GET requests on window open")
        guard capturedRequests.count == 4 else {
            return XCTFail("Expected exactly 4 captured requests")
        }
        let fourthReq = capturedRequests[3]
        XCTAssertEqual(fourthReq.url?.absoluteString, "https://claude.ai/api/organizations/\(orgUUID)/prepaid/credits")
        XCTAssertEqual(fourthReq.httpMethod, "GET")
        XCTAssertEqual(fourthReq.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(fourthReq.value(forHTTPHeaderField: "Cookie"), "sessionKey=\(expectedSessionKey)")

        let data = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "success")
        let purchasedCredit = try XCTUnwrap(json["purchased_credit"] as? [String: Any])
        XCTAssertEqual(purchasedCredit["minor_units"] as? Int, 5492)
        XCTAssertEqual(purchasedCredit["exponent"] as? Int, 2)
        XCTAssertEqual(purchasedCredit["currency"] as? String, "AUD")
        let monthlySpend = try XCTUnwrap(json["monthly_spend"] as? [String: Any])
        XCTAssertEqual(monthlySpend["used_minor_units"] as? Int, 847)
        XCTAssertEqual(monthlySpend["limit_minor_units"] as? Int, 3500)
    }

    // Fable F5 (13 Oct) found the fractional spend token. This test sends the stand-in 847.00000000000001, which
    // JSONSerialization reads as 847, through the real helper, its emitted line, the real IPC parser and the Settings
    // text. No leg is typed by hand. Plan v1.3.2, Design 2.
    func testFractionalSpendTokenReachesSettingsRoundedUp() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetISO = ISO8601DateFormatter().string(from: now.addingTimeInterval(7200))

        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            let ok = { (body: String) in (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8)) }
            if url == "https://claude.ai/api/organizations" {
                return ok("[{\"uuid\":\"\(orgUUID)\"}]")
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                return ok("{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0},\"extra_usage\":{\"is_enabled\":true,\"monthly_limit\":3500,\"used_credits\":847.00000000000001,\"decimal_places\":2,\"currency\":\"AUD\"}}")
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                return ok("{\"cedar_ember\":{\"eligible\":true,\"grants\":[]}}")
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/prepaid/credits" {
                return ok("{\"balance\":{\"money\":{\"amount_minor\":5492,\"exponent\":2,\"currency\":\"AUD\"}}}")
            }
            throw URLError(.badURL)
        }

        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: HelperClock(wallNow: { now }, continuousRemaining: { 10.0 }),
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { data in
                var out = data
                out.append(0x0A)
                emittedData = out
            }
        )

        XCTAssertEqual(exitCode, 0)
        let bytes = try XCTUnwrap(emittedData)
        let output = SecurityExecutionOutput(termination: .exit(exitCode), stdoutData: bytes, stderr: "")
        guard case .success(_, _, _, let monthlySpend, _) = try ClaudeDesktopIPC.decodeExecutionOutput(output) else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(monthlySpend, .on(usedMinorUnits: 848, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD"))
        let settingsText = await MainActor.run { CoordinatorStatusItem.monthlySpendSettingsText(monthlySpend) }
        XCTAssertEqual(settingsText, "A$8.48 of A$35.00 this month")
    }


    // claude.ai re-issues the sessionKey cookie now and then (observed 2026-09-15 10:38, 2026-09-15 22:49,
    // 2026-09-16 20:41 Brisbane; the next poll succeeded each time and Desktop stayed signed in). A renewal
    // header must not stop the read, and the helper must keep sending the cookie it read from Desktop's
    // store — never the server's new value, which would make the app own credential rotation.
    func testRenewalHeaderDoesNotStopCollection() async {
        let recorder = RequestRecorder()
        let orgUUID = validOrgUUID
        let expectedSessionKey = testSessionKey
        let renewalHeaders = [
            "Content-Type": "application/json",
            "Set-Cookie": "sessionKey=sk-ant-renewed-by-server; Path=/; Secure; HttpOnly"
        ]

        MockDesktopURLProtocol.setHandler { request in
            recorder.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: renewalHeaders)!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"2026-09-13T20:00:00Z\",\"utilization\":46.0}}"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: renewalHeaders)!
                return (resp, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        let capturedRequests = recorder.all
        XCTAssertEqual(capturedRequests.count, 2, "Renewal header must not stop the read before stage 2")
        for req in capturedRequests {
            XCTAssertEqual(req.value(forHTTPHeaderField: "Cookie"), "sessionKey=\(expectedSessionKey)",
                           "The helper must keep the cookie read from Desktop's store, not the server's renewed value")
        }

        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["kind"] as? String, "success")
        let windows = json?["windows"] as? [[String: Any]]
        XCTAssertEqual(windows?[0]["id"] as? String, "claude.five-hour")
        XCTAssertEqual(windows?[0]["used"] as? Double, 46.0)
    }

    func testUsageFailureHasNoRetries() async {
        let counter = AtomicCounter()
        let orgUUID = validOrgUUID

        MockDesktopURLProtocol.setHandler { request in
            counter.increment()
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                // Return 500 error
                let resp = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data("Internal Error".utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertEqual(counter.value, 2, "Exactly 2 GETs total on usage failure, no retries")
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "usage_http_500")
        XCTAssertNil(json?["detail"], "Only a transport failure carries a detail")
    }

    func testRateLimitedWithRetryAfterHeader() async {
        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 429,
                    httpVersion: nil,
                    headerFields: ["Retry-After": "120"]
                )!
                return (resp, Data())
            }
            throw URLError(.badURL)
        }

        let now = Date()
        let fakeClock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: fakeClock,
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "rate_limited")
        let retryAfter = json?["retry_after_unix_seconds"] as? Double
        XCTAssertNotNil(retryAfter)
        XCTAssertEqual(retryAfter!, now.timeIntervalSince1970 + 120, accuracy: 1.0)
    }

    // MARK: - F4 Real Restore Failure Scenario

    func testCallbackBeforeFailedAccessRestoreFailureSuppressesNetwork() async {
        let networkAttempted = AtomicFlag()
        MockDesktopURLProtocol.setHandler { _ in
            networkAttempted.set()
            let resp = HTTPURLResponse(url: URL(string: "https://claude.ai")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        let mockSession = makeMockSession()
        let observedFlag = AtomicFlag()
        let setCallCount = AtomicCounter()
        let failOnRestore: SetInteractionFn = { _ in
            setCallCount.increment()
            if setCallCount.value == 2 {
                return errSecInternalComponent
            }
            return errSecSuccess
        }

        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            setInteractionFn: failOnRestore,
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            localCredentialObserved: { observedFlag.set() },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertTrue(observedFlag.isSet, "Local credentials must have been observed before restore failed")
        XCTAssertFalse(networkAttempted.isSet, "Zero network requests must be made when access restore fails")
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["kind"] as? String, "failure")
        XCTAssertEqual(json?["reason"] as? String, "interaction-restore-failed")
    }

    // MARK: - F3 Counting Clock and Alarm Re-Arm Proofs

    func testStage2DeadlineGuard() async {
        let countingClock = CountingClockHelper(sequence: [14.0, 14.0, 0.5])
        let fakeClock = HelperClock(
            wallNow: { Date() },
            continuousRemaining: { countingClock.nextRemaining() }
        )

        let reqCounter = AtomicCounter()
        let orgUUID = validOrgUUID
        MockDesktopURLProtocol.setHandler { request in
            reqCounter.increment()
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: fakeClock,
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertEqual(reqCounter.value, 1, "Only Stage 1 request should run before deadline guard stops Stage 2")
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "collect_deadline")
    }

    func testFinalEmissionDeadlineGuard() async {
        let countingClock = CountingClockHelper(sequence: [14.0, 14.0, 14.0, 0.0])
        let fakeClock = HelperClock(
            wallNow: { Date() },
            continuousRemaining: { countingClock.nextRemaining() }
        )

        let reqCounter = AtomicCounter()
        let orgUUID = validOrgUUID
        MockDesktopURLProtocol.setHandler { request in
            reqCounter.increment()
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"2026-09-13T20:00:00Z\",\"utilization\":46.0}}"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: fakeClock,
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertEqual(reqCounter.value, 2, "Both requests run, but final emission is rejected because remaining deadline is <= 0.0")
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "collect_deadline")
    }

    func testAlarmRearmedBeforeFirstRequest() async {
        let recorder = AlarmRecorder()
        let reqCounter = AtomicCounter()
        let orgUUID = validOrgUUID
        MockDesktopURLProtocol.setHandler { request in
            reqCounter.increment()
            XCTAssertFalse(recorder.recorded.isEmpty, "Alarm must have been armed before network request is dispatched")
            let json = "[{\"uuid\":\"\(orgUUID)\"}]"
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(json.utf8))
        }

        let mockSession = makeMockSession()
        _ = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { sec in
                recorder.record(sec)
                return 0
            },
            printOutput: { _ in }
        )

        let rearmed = recorder.recorded
        XCTAssertFalse(rearmed.isEmpty)
        XCTAssertTrue(rearmed.contains(where: { $0 == 13 || $0 == 14 }), "Must re-arm 13 or 14 before first request")
    }

    // The six Claude-only failures on 30 Sep 2026 could not be explained because the helper reported every
    // URLSession error as a bare "<stage>_transport" (scratch/transport-failures-2026-10-02/FINDINGS.md).
    func testOrganizationsTransportFailureCarriesDetail() async throws {
        MockDesktopURLProtocol.setHandler { _ in
            throw URLError(.notConnectedToInternet)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        let data = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), Set(["detail", "kind", "reason", "v"]))
        XCTAssertEqual(json["reason"] as? String, "organizations_transport")
        XCTAssertEqual(json["detail"] as? String, "Network request failed: offline (-1009)")

        // The app accepts the bytes the helper actually wrote, through its canonical-bytes check (Fable, code
        // review F2).
        var stdout = data
        stdout.append(0x0A)
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(
            SecurityExecutionOutput(termination: .exit(1), stdoutData: stdout, stderr: "")
        )
        XCTAssertEqual(
            outcome,
            .failure(reason: "organizations_transport", retryAfterUnixSeconds: nil, detail: "Network request failed: offline (-1009)")
        )
    }

    // MARK: - F6 HTTP Scenarios

    func testHTTP401Stage1() async {
        MockDesktopURLProtocol.setHandler { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data())
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "organizations_http_401")
    }

    func testHTTP403Stage1() async {
        MockDesktopURLProtocol.setHandler { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data())
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "organizations_http_403")
    }

    func testHTTP401Stage2() async {
        let orgUUID = validOrgUUID
        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data())
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "usage_http_401")
    }

    func testHTTP403Stage2() async {
        let orgUUID = validOrgUUID
        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data())
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "usage_http_403")
    }

    // A Cloudflare challenge is a 403 that signing in again cannot clear (VPN or datacenter networks). CodexBar tells
    // it apart by the `cf-mitigated: challenge` header (`ClaudeWebAPIFetcher.swift:673-690` at `cf828de7a`). We match
    // the header only, not its "Just a moment" body fallback, so a real sign-out is never read as a network fault.
    private func collectFailure(orgStatus: Int = 200, orgHeaders: [String: String]? = nil, orgBody: Data? = nil,
                                usageStatus: Int = 200, usageHeaders: [String: String]? = nil, usageBody: Data = Data()) async -> [String: Any]? {
        let orgUUID = validOrgUUID
        let orgData = orgBody ?? Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8)
        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: orgStatus, httpVersion: nil, headerFields: orgHeaders)!, orgData)
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                return (HTTPURLResponse(url: request.url!, statusCode: usageStatus, httpVersion: nil, headerFields: usageHeaders)!, usageBody)
            }
            throw URLError(.badURL)
        }
        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )
        XCTAssertEqual(exitCode, 1)
        return emittedData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func testCloudflareChallengeStage1() async {
        let json = await collectFailure(orgStatus: 403, orgHeaders: ["cf-mitigated": "challenge"])
        XCTAssertEqual(json?["reason"] as? String, "organizations_cloudflare_challenge")
        XCTAssertEqual(json.map { Set($0.keys) }, ["v", "kind", "reason"])
    }

    func testCloudflareChallengeStage2HeaderIsTrimmedAndCaseInsensitive() async {
        let json = await collectFailure(usageStatus: 403, usageHeaders: ["CF-Mitigated": " Challenge "])
        XCTAssertEqual(json?["reason"] as? String, "usage_cloudflare_challenge")
    }

    func testChallengeBodyWithoutHeaderStaysSignIn() async {
        let json = await collectFailure(orgStatus: 403, orgBody: Data("<html><title>Just a moment...</title></html>".utf8))
        XCTAssertEqual(json?["reason"] as? String, "organizations_http_403")
    }

    func testChallengeHeaderOnNon403StaysStatus() async {
        let json = await collectFailure(usageStatus: 503, usageHeaders: ["cf-mitigated": "challenge"])
        XCTAssertEqual(json?["reason"] as? String, "usage_http_503")
    }

    // A body over the cap is a payload failure, not a transport one: before the first good read a transport failure
    // gets the short startup retry (`UsageCoordinator.swift:338-346`), where a payload failure backs off.
    func testBodyOverCapStage1IsPayload() async {
        let json = await collectFailure(orgBody: Data(repeating: 0x20, count: maxHTTPResponseBodyBytes + 1))
        XCTAssertEqual(json?["reason"] as? String, "organizations_body_too_large")
        XCTAssertEqual(json.map { Set($0.keys) }, ["v", "kind", "reason"])
    }

    func testBodyOverCapStage2IsPayload() async {
        let json = await collectFailure(usageBody: Data(repeating: 0x20, count: maxHTTPResponseBodyBytes + 1))
        XCTAssertEqual(json?["reason"] as? String, "usage_body_too_large")
    }

    func testHTTP429UsageStage() async {
        let orgUUID = validOrgUUID
        let now = Date()
        let fakeClock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "45"])!
                return (resp, Data())
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: fakeClock,
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "rate_limited")
        let retryAfter = json?["retry_after_unix_seconds"] as? Double
        XCTAssertNotNil(retryAfter)
        XCTAssertEqual(retryAfter!, now.timeIntervalSince1970 + 45, accuracy: 1.0)
    }

    func testHTTP429Stage1MissingRetryAfter() async {
        let now = Date()
        let fakeClock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        MockDesktopURLProtocol.setHandler { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: [:])!
            return (resp, Data())
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: fakeClock,
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "rate_limited")
        let retryAfter = json?["retry_after_unix_seconds"] as? Double
        XCTAssertNotNil(retryAfter)
        XCTAssertEqual(retryAfter!, now.timeIntervalSince1970 + 300, accuracy: 1.0)
    }

    func testHTTP429Stage1UnparseableRetryAfter() async {
        let now = Date()
        let fakeClock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        MockDesktopURLProtocol.setHandler { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "garbage-date-value"])!
            return (resp, Data())
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: fakeClock,
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "rate_limited")
        let retryAfter = json?["retry_after_unix_seconds"] as? Double
        XCTAssertNotNil(retryAfter)
        XCTAssertEqual(retryAfter!, now.timeIntervalSince1970 + 300, accuracy: 1.0)
    }

    func testHTTP429Stage2MissingRetryAfter() async {
        let orgUUID = validOrgUUID
        let now = Date()
        let fakeClock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: [:])!
                return (resp, Data())
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: fakeClock,
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "rate_limited")
        let retryAfter = json?["retry_after_unix_seconds"] as? Double
        XCTAssertNotNil(retryAfter)
        XCTAssertEqual(retryAfter!, now.timeIntervalSince1970 + 300, accuracy: 1.0)
    }

    func testHTTP429Stage2UnparseableRetryAfter() async {
        let orgUUID = validOrgUUID
        let now = Date()
        let fakeClock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "not-valid"])!
                return (resp, Data())
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: fakeClock,
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "rate_limited")
        let retryAfter = json?["retry_after_unix_seconds"] as? Double
        XCTAssertNotNil(retryAfter)
        XCTAssertEqual(retryAfter!, now.timeIntervalSince1970 + 300, accuracy: 1.0)
    }

    func testUsagePayloadInvalid() async {
        let orgUUID = validOrgUUID
        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                // Invalid: missing resets_at
                let json = "{\"five_hour\":{\"utilization\":46.0}}"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["reason"] as? String, "usage_payload_invalid")
    }

    func testTwoWindowSuccess() async {
        let recorder = RequestRecorder()
        let orgUUID = validOrgUUID

        MockDesktopURLProtocol.setHandler { request in
            recorder.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = """
                {
                    "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
                    "seven_day": { "resets_at": "2026-09-14T20:00:00Z", "utilization": 80.0 }
                }
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        XCTAssertNotNil(emittedData)
        let json = try? JSONSerialization.jsonObject(with: emittedData!) as? [String: Any]
        XCTAssertEqual(json?["kind"] as? String, "success")
        let windows = json?["windows"] as? [[String: Any]]
        XCTAssertEqual(windows?.count, 2)
        let windowIDs = Set((windows ?? []).compactMap { $0["id"] as? String })
        XCTAssertTrue(windowIDs.contains("claude.five-hour"))
        XCTAssertTrue(windowIDs.contains("claude.seven-day"))
    }

    // MARK: - Fable Scoped Limits Tests (Tests 13–15)

    private func runWithUsagePayload(_ usageJSON: String) async -> (Int32, [String: Any]?) {
        let orgUUID = validOrgUUID
        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(usageJSON.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )
        let json = emittedData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (exitCode, json)
    }

    // Test 13: Red first. Response with Fable -> emits "v": 2 and scoped window with pool_display_name
    func testFablePoolEmittedWithProtocolV2AndDisplayName() async {
        let usage = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 31,
                    "scope": { "model": { "display_name": "Fable", "id": null } }
                }
            ]
        }
        """
        let (exitCode, json) = await runWithUsagePayload(usage)
        XCTAssertEqual(exitCode, 0)
        XCTAssertEqual(json?["kind"] as? String, "success")
        XCTAssertEqual(json?["v"] as? Int, 2)
        let windows = json?["windows"] as? [[String: Any]]
        XCTAssertEqual(windows?.count, 2)
        let scoped = windows?.first { ($0["id"] as? String)?.hasPrefix("claude.scoped.") == true }
        XCTAssertNotNil(scoped)
        XCTAssertEqual(scoped?["pool_display_name"] as? String, "Fable")
        XCTAssertEqual(scoped?["used"] as? Double, 31.0)
    }

    // Test 14: Red first. Distinct failure reasons from orchestrator
    func testCollectionOrchestratorDistinctFailureReasons() async {
        // limits: {} -> usage_limits_invalid
        let limitsInvalid = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "limits": {}
        }
        """
        let (code1, json1) = await runWithUsagePayload(limitsInvalid)
        XCTAssertEqual(code1, 1)
        XCTAssertEqual(json1?["kind"] as? String, "failure")
        XCTAssertEqual(json1?["reason"] as? String, "usage_limits_invalid")

        // Fable percent as string -> usage_scoped_limit_invalid
        let scopedInvalid = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": "31",
                    "scope": { "model": { "display_name": "Fable" } }
                }
            ]
        }
        """
        let (code2, json2) = await runWithUsagePayload(scopedInvalid)
        XCTAssertEqual(code2, 1)
        XCTAssertEqual(json2?["kind"] as? String, "failure")
        XCTAssertEqual(json2?["reason"] as? String, "usage_scoped_limit_invalid")

        // Five scoped entries -> usage_scoped_limit_count
        let fiveEntries = (1...5).map {
            "{\"kind\":\"weekly_scoped\",\"group\":\"weekly\",\"resets_at\":\"2026-09-28T23:34:16Z\",\"percent\":10,\"scope\":{\"model\":{\"display_name\":\"M\($0)\",\"id\":\"m\($0)\"}}}"
        }.joined(separator: ",")
        let countExceeded = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "limits": [ \(fiveEntries) ]
        }
        """
        let (code3, json3) = await runWithUsagePayload(countExceeded)
        XCTAssertEqual(code3, 1)
        XCTAssertEqual(json3?["kind"] as? String, "failure")
        XCTAssertEqual(json3?["reason"] as? String, "usage_scoped_limit_count")

        // Fable percent nested in 12 arrays -> usage_payload_too_deep
        let deepOpen = String(repeating: "[", count: 12)
        let deepClose = String(repeating: "]", count: 12)
        let deepPayload = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": \(deepOpen) 31 \(deepClose),
                    "scope": { "model": { "display_name": "Fable" } }
                }
            ]
        }
        """
        let (code4, json4) = await runWithUsagePayload(deepPayload)
        XCTAssertEqual(code4, 1)
        XCTAssertEqual(json4?["kind"] as? String, "failure")
        XCTAssertEqual(json4?["reason"] as? String, "usage_payload_too_deep")

        // Body of "{" -> usage_payload_invalid, not too deep
        let (code5, json5) = await runWithUsagePayload("{")
        XCTAssertEqual(code5, 1)
        XCTAssertEqual(json5?["kind"] as? String, "failure")
        XCTAssertEqual(json5?["reason"] as? String, "usage_payload_invalid")

        // Bad five_hour -> usage_payload_invalid
        let badFiveHour = """
        {
            "five_hour": "not_an_object"
        }
        """
        let (code6, json6) = await runWithUsagePayload(badFiveHour)
        XCTAssertEqual(code6, 1)
        XCTAssertEqual(json6?["kind"] as? String, "failure")
        XCTAssertEqual(json6?["reason"] as? String, "usage_payload_invalid")
    }

    // Test 15: Red first. Worst case round trip payload bounds
    func testWorstCaseRoundTripStdoutPayloadBound() async throws {
        let orgUUID = validOrgUUID
        func captureEmittedData(for usage: String) async -> Data? {
            MockDesktopURLProtocol.setHandler { request in
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (resp, Data(json.utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (resp, Data(usage.utf8))
                }
                throw URLError(.badURL)
            }
            let mockSession = makeMockSession()
            var emittedData: Data? = nil
            _ = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                sessionFactory: { mockSession },
                alarm: { _ in 0 },
                printOutput: { data in
                    var out = data
                    out.append(0x0A)
                    emittedData = out
                }
            )
            return emittedData
        }

        // (a) names of 64 "/" then 16 U+1D509 (80 Characters, 128 bytes, 192 bytes once JSON escapes each /)
        let nameA = String(repeating: "/", count: 64) + String(repeating: "\u{1D509}", count: 16)
        let entriesA = (1...4).map {
            "{\"kind\":\"weekly_scoped\",\"group\":\"weekly\",\"resets_at\":\"2026-09-28T23:34:16Z\",\"percent\":10,\"scope\":{\"model\":{\"display_name\":\"\(nameA)\",\"id\":\"model-a-\($0)\"}}}"
        }.joined(separator: ",")
        let usageA = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "seven_day": { "resets_at": "2026-09-14T20:00:00Z", "utilization": 50.0 },
            "limits": [ \(entriesA) ]
        }
        """

        let dataA = await captureEmittedData(for: usageA)
        let bytesA = try XCTUnwrap(dataA)
        XCTAssertLessThanOrEqual(bytesA.count, ClaudeDesktopIPC.maxStdoutPayloadBytes)
        let outputA = SecurityExecutionOutput(termination: .exit(0), stdoutData: bytesA, stderr: "")
        let outcomeA = try ClaudeDesktopIPC.decodeExecutionOutput(outputA)
        guard case .success(let windowsA, _, _, _, _) = outcomeA else { return XCTFail("Expected success A") }
        XCTAssertEqual(windowsA.count, 6)

        // (b) names of "F" followed by 700 U+0301
        let nameB = "F" + String(repeating: "\u{0301}", count: 700)
        let entriesB = (1...4).map {
            "{\"kind\":\"weekly_scoped\",\"group\":\"weekly\",\"resets_at\":\"2026-09-28T23:34:16Z\",\"percent\":10,\"scope\":{\"model\":{\"display_name\":\"\(nameB)\",\"id\":\"model-b-\($0)\"}}}"
        }.joined(separator: ",")
        let usageB = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "seven_day": { "resets_at": "2026-09-14T20:00:00Z", "utilization": 50.0 },
            "limits": [ \(entriesB) ]
        }
        """
        let dataB = await captureEmittedData(for: usageB)
        let bytesB = try XCTUnwrap(dataB)
        XCTAssertLessThanOrEqual(bytesB.count, ClaudeDesktopIPC.maxStdoutPayloadBytes)
        let outputB = SecurityExecutionOutput(termination: .exit(0), stdoutData: bytesB, stderr: "")
        let outcomeB = try ClaudeDesktopIPC.decodeExecutionOutput(outputB)
        guard case .success(let windowsB, _, _, _, _) = outcomeB else { return XCTFail("Expected success B") }
        XCTAssertEqual(windowsB.count, 6)
    }

    func testWorstCaseRoundTripWithSixWindowsAndCreditAtCapFitsAndDecodes() async throws {
        let orgUUID = validOrgUUID
        let name = String(repeating: "/", count: 64) + String(repeating: "\u{1D509}", count: 16)
        let entries = (1...4).map {
            "{\"kind\":\"weekly_scoped\",\"group\":\"weekly\",\"resets_at\":\"2026-09-28T23:34:16Z\",\"percent\":10,\"scope\":{\"model\":{\"display_name\":\"\(name)\",\"id\":\"model-\($0)\"}}}"
        }.joined(separator: ",")
        let usage = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "seven_day": { "resets_at": "2026-09-14T20:00:00Z", "utilization": 50.0 },
            "limits": [ \(entries) ],
            "iguana_necktie": {
                "limit_dollars": 1000000,
                "remaining_dollars": 1000000,
                "resets_at": "2026-11-05T07:59:00Z",
                "locked_reason": null
            }
        }
        """

        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(usage.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { data in
                var out = data
                out.append(0x0A)
                emittedData = out
            }
        )

        XCTAssertEqual(exitCode, 0)
        let bytes = try XCTUnwrap(emittedData)
        XCTAssertLessThanOrEqual(bytes.count, ClaudeDesktopIPC.maxStdoutPayloadBytes)
        let output = SecurityExecutionOutput(termination: .exit(exitCode), stdoutData: bytes, stderr: "")
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(output)
        guard case .success(let windows, let credit, _, _, _) = outcome else {
            return XCTFail("Expected success outcome, got \(outcome)")
        }
        XCTAssertEqual(windows.count, 6)
        let expectedExpiry = ISO8601DateFormatter().date(from: "2026-11-05T07:59:00Z")!
        XCTAssertEqual(credit, CloudCredit.granted(limitDollars: 1000000, remainingDollars: 1000000, expiresAt: expectedExpiry, locked: false))
    }

    func testHelperEmitsCloudCreditWithExactKeysAndValues() async throws {
        let orgUUID = validOrgUUID
        let usage = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "iguana_necktie": {
                "limit_dollars": 300,
                "remaining_dollars": 233.33147400000001,
                "resets_at": "2026-11-05T07:59:00Z",
                "locked_reason": null
            }
        }
        """

        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(usage.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        let bytes = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "success")
        let creditObj = try XCTUnwrap(json["cloud_credit"] as? [String: Any])
        XCTAssertEqual(Set(creditObj.keys), Set(["limit_dollars", "remaining_dollars", "expires_unix_seconds", "locked"]))
        XCTAssertEqual(creditObj["limit_dollars"] as? Double, 300.0)
        XCTAssertEqual(creditObj["remaining_dollars"] as? Double, 233.33147400000001)
        let expectedExpiryUnix = ISO8601DateFormatter().date(from: "2026-11-05T07:59:00Z")!.timeIntervalSince1970
        XCTAssertEqual(creditObj["expires_unix_seconds"] as? Double, expectedExpiryUnix)
        let lockedVal = try XCTUnwrap(creditObj["locked"])
        XCTAssertEqual(CFGetTypeID(lockedVal as CFTypeRef), CFBooleanGetTypeID(), "Locked value must be a CFBoolean, not a numeric 0 or 1")
        XCTAssertEqual(creditObj["locked"] as? Bool, false)
    }

    func testHelperEmitsNoCloudCreditKeyWhenCreditNullOrAbsent() async throws {
        let orgUUID = validOrgUUID
        let usageNull = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "iguana_necktie": null
        }
        """
        let usageAbsent = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 }
        }
        """

        for usage in [usageNull, usageAbsent] {
            MockDesktopURLProtocol.setHandler { request in
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (resp, Data(json.utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (resp, Data(usage.utf8))
                }
                throw URLError(.badURL)
            }

            let mockSession = makeMockSession()
            var emittedData: Data? = nil
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                sessionFactory: { mockSession },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )

            XCTAssertEqual(exitCode, 0)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["kind"] as? String, "success")
            XCTAssertNil(json["cloud_credit"])
        }
    }

    func testHelperEmitsCloudCreditInvalidWhenCreditMalformed() async throws {
        let orgUUID = validOrgUUID
        let usage = """
        {
            "five_hour": { "resets_at": "2026-09-13T20:00:00Z", "utilization": 46.0 },
            "iguana_necktie": {
                "limit_dollars": "not_a_number",
                "remaining_dollars": 100,
                "resets_at": "2026-11-05T07:59:00Z",
                "locked_reason": null
            }
        }
        """

        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                let json = "[{\"uuid\":\"\(orgUUID)\"}]"
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(usage.utf8))
            }
            throw URLError(.badURL)
        }

        let mockSession = makeMockSession()
        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            sessionFactory: { mockSession },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertNotEqual(exitCode, 0)
        let bytes = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "failure")
        XCTAssertEqual(json["reason"] as? String, "usage_cloud_credit_invalid")
    }

    // MARK: - Free Resets Helper Tests

    func testNoFiveHourWindowSkipsFreeResets() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        // Case 1: no five_hour in plain body
        let recorder = RequestRecorder()
        MockDesktopURLProtocol.setHandler { request in
            recorder.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"seven_day\":{\"resets_at\":\"2026-10-15T00:00:00Z\",\"utilization\":20.0}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        XCTAssertEqual(recorder.all.count, 2)
        let bytes = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["free_resets"] as? [String: String], ["unreadable": "Skipped: no five-hour window open"])

        // Case 2: five_hour.resets_at is null
        let recorder2 = RequestRecorder()
        MockDesktopURLProtocol.setHandler { request in
            recorder2.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"seven_day\":{\"resets_at\":\"2026-10-15T00:00:00Z\",\"utilization\":20.0},\"five_hour\":{\"resets_at\":null,\"utilization\":20.0}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        var emittedData2: Data? = nil
        let exitCode2 = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData2 = $0 }
        )

        XCTAssertEqual(exitCode2, 0)
        XCTAssertEqual(recorder2.all.count, 2)
        let bytes2 = try XCTUnwrap(emittedData2)
        let json2 = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes2) as? [String: Any])
        XCTAssertEqual(json2["free_resets"] as? [String: String], ["unreadable": "Skipped: no five-hour window open"])
    }

    func testWindowMarginBoundary() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        let testCases: [(offset: TimeInterval, expectedRequests: Int, expectedDetail: String?)] = [
            (60.0, 2, "Skipped: five-hour window closes within a minute"),
            (61.0, 4, nil),
            (0.0, 2, "Skipped: five-hour window already closed"),
            (-1.0, 2, "Skipped: five-hour window already closed")
        ]

        for tc in testCases {
            let recorder = RequestRecorder()
            let resetDate = now.addingTimeInterval(tc.offset)
            let resetISO = ISO8601DateFormatter().string(from: resetDate)

            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                    let json = "{\"cedar_ember\":{\"eligible\":true,\"grants\":[]}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                }
                throw URLError(.badURL)
            }

            var emittedData: Data? = nil
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )

            XCTAssertEqual(exitCode, 0, "offset \(tc.offset) must succeed")
            XCTAssertEqual(recorder.all.count, tc.expectedRequests, "offset \(tc.offset) request count")
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            if let expectedDetail = tc.expectedDetail {
                XCTAssertEqual(json["free_resets"] as? [String: String], ["unreadable": expectedDetail])
            } else {
                let freeResets = json["free_resets"] as? [String: Any]
                XCTAssertNotNil(freeResets?["expiries_unix_seconds"])
            }
        }
    }

    func testContinuousRemainingShort() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)

        // 6.9: two requests and "Skipped: collection time ran short"
        let recorder69 = RequestRecorder()
        MockDesktopURLProtocol.setHandler { request in
            recorder69.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                let json = "{\"cedar_ember\":{\"eligible\":true,\"grants\":[]}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        var emittedData69: Data? = nil
        let clock69 = HelperClock(wallNow: { now }, continuousRemaining: { 6.9 })
        let exitCode69 = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock69,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData69 = $0 }
        )

        XCTAssertEqual(exitCode69, 0)
        XCTAssertEqual(recorder69.all.count, 2)
        let bytes69 = try XCTUnwrap(emittedData69)
        let json69 = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes69) as? [String: Any])
        XCTAssertEqual(json69["free_resets"] as? [String: String], ["unreadable": "Skipped: collection time ran short"])

        // 7.0: three requests
        let recorder70 = RequestRecorder()
        MockDesktopURLProtocol.setHandler { request in
            recorder70.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                let json = "{\"cedar_ember\":{\"eligible\":true,\"grants\":[]}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        var emittedData70: Data? = nil
        let clock70 = HelperClock(wallNow: { now }, continuousRemaining: { 7.0 })
        let exitCode70 = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock70,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData70 = $0 }
        )

        XCTAssertEqual(exitCode70, 0)
        XCTAssertEqual(recorder70.all.count, 4)
        XCTAssertNotNil(emittedData70)
    }

    func testQueriedRequestHTTPStatusErrors() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        let statuses = [500, 403, 429]
        for status in statuses {
            let recorder = RequestRecorder()
            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                    let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json", "Retry-After": "120"])!
                    return (resp, Data("{}".utf8))
                }
                throw URLError(.badURL)
            }

            var emittedData: Data? = nil
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )

            XCTAssertEqual(exitCode, 0)
            XCTAssertEqual(recorder.all.count, 4)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["kind"] as? String, "success")
            let windows = try XCTUnwrap(json["windows"] as? [[String: Any]])
            XCTAssertEqual(windows.count, 1)
            XCTAssertEqual(windows[0]["used"] as? Double, 46.0)
            XCTAssertEqual(json["free_resets"] as? [String: String], ["unreadable": "HTTP \(status)"])
            if status == 429 {
                XCTAssertNil(json["retry_after_unix_seconds"], "free_resets 429 must not set retry_after_unix_seconds at root")
            }
        }
    }

    func testQueriedRequestNetworkError() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                throw URLError(.notConnectedToInternet)
            }
            throw URLError(.badURL)
        }

        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        let bytes = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "success")
        // transportDetail(for:) is internal to UsageBarRuntime, loadDataFailureDetail(for:) returns
        // "Unexpected error" for a raw URLError, and the IPC transport test checks this literal against the formatter.
        let expectedDetail = "Network request failed: offline (-1009)"
        XCTAssertEqual(json["free_resets"] as? [String: String], ["unreadable": expectedDetail])
    }

    func testQueriedRequestStatus1000() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        MockDesktopURLProtocol.setHandler { request in
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 1000, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data("{}".utf8))
            }
            throw URLError(.badURL)
        }

        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        let bytes = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["free_resets"] as? [String: String], ["unreadable": "Unexpected error"])
    }

    func testSequenceClockDeadlineResidual() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)
        let recorder = RequestRecorder()

        MockDesktopURLProtocol.setHandler { request in
            recorder.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                let json = "{\"cedar_ember\":{\"eligible\":true,\"grants\":[]}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let countingClock = CountingClockHelper(sequence: [10.0, 10.0, 10.0, 7.0, 0.0])
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { countingClock.nextRemaining() })

        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertEqual(recorder.all.count, 3, "Admitted third request before deadline failure")
        let bytes = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "failure")
        XCTAssertEqual(json["reason"] as? String, "collect_deadline")
    }

    func testQueriedBodyRejections() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        let testCases: [(body: String, expectedDetail: String)] = [
            ("{\"cedar_ember\":{\"eligible\":false}}", "Not eligible"),
            ("not json", "Invalid JSON"),
            ("{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":{\"a\":1}}}}}}}}}}}", "Invalid JSON: too deep")
        ]

        for tc in testCases {
            MockDesktopURLProtocol.setHandler { request in
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(tc.body.utf8))
                }
                throw URLError(.badURL)
            }

            var emittedData: Data? = nil
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )

            XCTAssertEqual(exitCode, 0)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["kind"] as? String, "success")
            XCTAssertEqual(json["free_resets"] as? [String: String], ["unreadable": tc.expectedDetail])
        }
    }

    func testPurchasedCreditSkips() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!

        // Case 1: no window
        do {
            let recorder = RequestRecorder()
            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let json = "{\"seven_day\":{\"resets_at\":\"2026-10-15T00:00:00Z\",\"utilization\":20.0}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                }
                throw URLError(.badURL)
            }
            var emittedData: Data? = nil
            let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )
            XCTAssertEqual(exitCode, 0)
            XCTAssertEqual(recorder.all.count, 2)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["purchased_credit"] as? [String: String], ["unreadable": "Skipped: no five-hour window open"])
        }

        // Case 2: reset 60 s after now
        do {
            let recorder = RequestRecorder()
            let resetISO = ISO8601DateFormatter().string(from: now.addingTimeInterval(60.0))
            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                }
                throw URLError(.badURL)
            }
            var emittedData: Data? = nil
            let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )
            XCTAssertEqual(exitCode, 0)
            XCTAssertEqual(recorder.all.count, 2)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["purchased_credit"] as? [String: String], ["unreadable": "Skipped: five-hour window closes within a minute"])
        }

        // Case 3: reset at now (already closed)
        do {
            let recorder = RequestRecorder()
            let resetISO = ISO8601DateFormatter().string(from: now)
            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                }
                throw URLError(.badURL)
            }
            var emittedData: Data? = nil
            let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )
            XCTAssertEqual(exitCode, 0)
            XCTAssertEqual(recorder.all.count, 2)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["purchased_credit"] as? [String: String], ["unreadable": "Skipped: five-hour window already closed"])
        }

        // Case 4: CountingClockHelper admits stage 3 and refuses stage 4
        do {
            let recorder = RequestRecorder()
            let resetISO = ISO8601DateFormatter().string(from: now.addingTimeInterval(7200))
            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                    let json = "{\"cedar_ember\":{\"eligible\":true,\"grants\":[]}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                }
                throw URLError(.badURL)
            }
            var emittedData: Data? = nil
            let countingClock = CountingClockHelper(sequence: [10.0, 10.0, 10.0, 7.0, 6.9, 6.9])
            let clock = HelperClock(wallNow: { now }, continuousRemaining: { countingClock.nextRemaining() })
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )
            XCTAssertEqual(exitCode, 0)
            XCTAssertEqual(recorder.all.count, 3, "Third stage admitted and fourth refused")
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["purchased_credit"] as? [String: String], ["unreadable": "Skipped: collection time ran short"])
        }
    }

    func testPurchasedCreditAdvancingClockSkips() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(60.5)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let resetISO = formatter.string(from: resetDate)
        let recorder = RequestRecorder()

        final class MutableWallClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(current: Date) { self.current = current }
            func advance(by interval: TimeInterval) {
                lock.lock()
                current = current.addingTimeInterval(interval)
                lock.unlock()
            }
            func now() -> Date {
                lock.lock()
                defer { lock.unlock() }
                return current
            }
        }

        let wallClock = MutableWallClock(current: now)

        MockDesktopURLProtocol.setHandler { request in
            recorder.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                // Wall clock advances 1 s during the queried request
                wallClock.advance(by: 1.0)
                let json = "{\"cedar_ember\":{\"eligible\":true,\"grants\":[]}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        var emittedData: Data? = nil
        let clock = HelperClock(wallNow: { wallClock.now() }, continuousRemaining: { 10.0 })
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 0)
        XCTAssertEqual(recorder.all.count, 3, "Fourth stage skipped after clock advancement")
        let bytes = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "success")
        XCTAssertEqual(json["purchased_credit"] as? [String: String], ["unreadable": "Skipped: five-hour window closes within a minute"])
    }

    func testPurchasedCreditHTTPAndOfflineErrors() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })

        let testCases: [(handler: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data), expectedDetail: String)] = [
            ({ req in (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data()) }, "HTTP 500"),
            ({ req in (HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!, Data()) }, "HTTP 403"),
            // The main stages name a challenge and an oversized body. This stage's detail keeps what it said before.
            ({ req in (HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: ["cf-mitigated": "challenge"])!, Data()) }, "HTTP 403"),
            ({ req in (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(repeating: 0x20, count: maxHTTPResponseBodyBytes + 1)) }, "Response body exceeded size limit"),
            ({ req in (HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!, Data()) }, "HTTP 429"),
            ({ _ in throw URLError(.notConnectedToInternet) }, "Network request failed: offline (-1009)")
        ]

        for tc in testCases {
            let recorder = RequestRecorder()
            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                    let json = "{\"cedar_ember\":{\"eligible\":true,\"grants\":[]}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/prepaid/credits" {
                    return try tc.handler(request)
                }
                throw URLError(.badURL)
            }

            var emittedData: Data? = nil
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )

            XCTAssertEqual(exitCode, 0)
            XCTAssertEqual(recorder.all.count, 4)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["kind"] as? String, "success")
            let windows = try XCTUnwrap(json["windows"] as? [[String: Any]])
            XCTAssertEqual(windows.count, 1)
            XCTAssertEqual(windows[0]["used"] as? Double, 46.0)
            XCTAssertEqual(json["purchased_credit"] as? [String: String], ["unreadable": tc.expectedDetail])
        }
    }

    func testPurchasedCreditDeadlineResidualAfterFourthStage() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)
        let recorder = RequestRecorder()

        MockDesktopURLProtocol.setHandler { request in
            recorder.append(request)
            let url = request.url!.absoluteString
            if url == "https://claude.ai/api/organizations" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage?cedar_ember=1" {
                let json = "{\"cedar_ember\":{\"eligible\":true,\"grants\":[]}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            } else if url == "https://claude.ai/api/organizations/\(orgUUID)/prepaid/credits" {
                let json = "{\"balance\":{\"money\":{\"amount_minor\":5492,\"exponent\":2,\"currency\":\"AUD\"}}}"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            throw URLError(.badURL)
        }

        let countingClock = CountingClockHelper(sequence: [10.0, 10.0, 10.0, 7.0, 7.0, 0.0])
        let clock = HelperClock(wallNow: { now }, continuousRemaining: { countingClock.nextRemaining() })

        var emittedData: Data? = nil
        let exitCode = await dispatchHelperCLI(
            args: ["claude-desktop-helper", "--collect"],
            cookiesPath: testCookiesPath,
            queryFn: mockKeychainQuery(),
            handlerInstaller: { true },
            clock: clock,
            sessionFactory: { self.makeMockSession() },
            alarm: { _ in 0 },
            printOutput: { emittedData = $0 }
        )

        XCTAssertEqual(exitCode, 1)
        XCTAssertEqual(recorder.all.count, 4, "Admitted fourth request before deadline residual failure")
        let bytes = try XCTUnwrap(emittedData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "failure")
        XCTAssertEqual(json["reason"] as? String, "collect_deadline")
    }

    func testExtraUsageRejectionsInPlainBody() async throws {
        let orgUUID = validOrgUUID
        let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")!
        let resetDate = now.addingTimeInterval(7200)
        let resetISO = ISO8601DateFormatter().string(from: resetDate)

        let testCases: [(extraUsageSnippet: String, expectedReason: String)] = [
            ("\"extra_usage\": \"not_an_object\"", "usage_extra_usage_invalid_object"),
            ("\"extra_usage\": {\"is_enabled\": \"yes\"}", "usage_extra_usage_invalid_enabled"),
            ("\"extra_usage\": {\"is_enabled\": true, \"monthly_limit\": 3500, \"used_credits\": 100, \"decimal_places\": 2, \"currency\": \"aud\"}", "usage_extra_usage_invalid_currency"),
            ("\"extra_usage\": {\"is_enabled\": true, \"monthly_limit\": 3500, \"used_credits\": 100, \"decimal_places\": -1, \"currency\": \"AUD\"}", "usage_extra_usage_invalid_scale"),
            ("\"extra_usage\": {\"is_enabled\": true, \"monthly_limit\": -1, \"used_credits\": 100, \"decimal_places\": 2, \"currency\": \"AUD\"}", "usage_extra_usage_invalid_limit"),
            ("\"extra_usage\": {\"is_enabled\": true, \"monthly_limit\": 3500, \"used_credits\": -1, \"decimal_places\": 2, \"currency\": \"AUD\"}", "usage_extra_usage_invalid_used")
        ]

        for tc in testCases {
            let recorder = RequestRecorder()
            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let json = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0}, \(tc.extraUsageSnippet)}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
                }
                throw URLError(.badURL)
            }

            var emittedData: Data? = nil
            let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )

            XCTAssertEqual(exitCode, 1)
            XCTAssertEqual(recorder.all.count, 2)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["kind"] as? String, "failure")
            XCTAssertEqual(json["reason"] as? String, tc.expectedReason)
        }

        // Duplicate key in plain body: exit 1, reason usage_duplicate_key, 2 requests
        do {
            let recorder = RequestRecorder()
            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let duplicateJSON = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0},\"extra_usage\":{\"is_enabled\":false,\"is_enabled\":true}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(duplicateJSON.utf8))
                }
                throw URLError(.badURL)
            }

            var emittedData: Data? = nil
            let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )

            XCTAssertEqual(exitCode, 1)
            XCTAssertEqual(recorder.all.count, 2)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["kind"] as? String, "failure")
            XCTAssertEqual(json["reason"] as? String, "usage_duplicate_key")
        }

        // Number past 30 significant digits in plain body (Codex P2 on PR #14): exit 1, reason usage_number_too_long
        do {
            let recorder = RequestRecorder()
            MockDesktopURLProtocol.setHandler { request in
                recorder.append(request)
                let url = request.url!.absoluteString
                if url == "https://claude.ai/api/organizations" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("[{\"uuid\":\"\(orgUUID)\"}]".utf8))
                } else if url == "https://claude.ai/api/organizations/\(orgUUID)/usage" {
                    let longJSON = "{\"five_hour\":{\"resets_at\":\"\(resetISO)\",\"utilization\":46.0},\"extra_usage\":{\"is_enabled\":true,\"monthly_limit\":3500,\"used_credits\":847.0000000000000000000000000000001,\"currency\":\"AUD\",\"decimal_places\":2}}"
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(longJSON.utf8))
                }
                throw URLError(.badURL)
            }

            var emittedData: Data? = nil
            let clock = HelperClock(wallNow: { now }, continuousRemaining: { 10.0 })
            let exitCode = await dispatchHelperCLI(
                args: ["claude-desktop-helper", "--collect"],
                cookiesPath: testCookiesPath,
                queryFn: mockKeychainQuery(),
                handlerInstaller: { true },
                clock: clock,
                sessionFactory: { self.makeMockSession() },
                alarm: { _ in 0 },
                printOutput: { emittedData = $0 }
            )

            XCTAssertEqual(exitCode, 1)
            XCTAssertEqual(recorder.all.count, 2)
            let bytes = try XCTUnwrap(emittedData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["kind"] as? String, "failure")
            XCTAssertEqual(json["reason"] as? String, "usage_number_too_long")
        }
    }
}
