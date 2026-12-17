import CryptoKit
import Network
import Security
import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

private final class ThreadSafeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func incrementAndGet() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

struct CapturedRequest: Sendable {
    let method: String
    let path: String
    let contentType: String?
    let connectVersion: String?
    let csrfToken: String?
    let body: Data
}

private final class LoopbackServer: @unchecked Sendable {
    let listener: NWListener
    private(set) var port: Int = 0
    private var _requestCount: Int = 0
    private var _capturedRequests: [CapturedRequest] = []
    private var _firstReceivedByte: UInt8?
    private var activeConnections: [NWConnection] = []
    private let lock = NSLock()
    private let fixtureJSONData: Data
    var customResponseHandler: (@Sendable (String, String, [String: String], Data) -> (status: Int, contentType: String, body: Data))?
    typealias CustomStreamingHandler = @Sendable (NWConnection, String, String, [String: String], Data) -> Void
    var customStreamingHandler: CustomStreamingHandler?

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCount
    }

    var capturedRequests: [CapturedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _capturedRequests
    }

    /// The first byte any connection delivered, before any parsing. A TLS client hello starts with `0x16`.
    var firstReceivedByte: UInt8? {
        lock.lock()
        defer { lock.unlock() }
        return _firstReceivedByte
    }

    convenience init(p12Data: Data, password: String, fixtureJSONData: Data) throws {
        var items: CFArray?
        let options = try memoryOnlyPKCS12ImportOptions(passphrase: password)
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            throw ProcessInspectionError.enumerationFailed("Failed to import test p12 identity")
        }

        let secIdentity = identityRef as! SecIdentity
        guard let identity = sec_identity_create(secIdentity) else {
            throw ProcessInspectionError.enumerationFailed("Failed to create sec_identity")
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, identity)

        try self.init(
            parameters: NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options()),
            fixtureJSONData: fixtureJSONData
        )
    }

    /// No TLS: plain HTTP, as `agy` 1.5.32 serves it (plan 2026-12-17-agy-child-plain-http.md).
    convenience init(plainTCPFixtureJSONData fixtureJSONData: Data) throws {
        try self.init(
            parameters: NWParameters(tls: nil, tcp: NWProtocolTCP.Options()),
            fixtureJSONData: fixtureJSONData
        )
    }

    private init(parameters params: NWParameters, fixtureJSONData: Data) throws {
        self.fixtureJSONData = fixtureJSONData
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 0)

        let newListener = try NWListener(using: params)
        self.listener = newListener

        let readyExpectation = XCTestExpectation(description: "Listener ready")
        var assignedPort: Int = 0

        newListener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let nwPort = newListener.port {
                    assignedPort = Int(nwPort.rawValue)
                    readyExpectation.fulfill()
                }
            default:
                break
            }
        }

        let queue = DispatchQueue(label: "dev.markma.test.tls-listener")
        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        newListener.start(queue: queue)

        _ = XCTWaiter.wait(for: [readyExpectation], timeout: 5.0)
        guard assignedPort > 0 else {
            throw ProcessInspectionError.enumerationFailed("Failed to get port from NWListener")
        }
        self.port = assignedPort
    }

    func stop() {
        listener.cancel()
        lock.lock()
        for conn in activeConnections {
            conn.cancel()
        }
        activeConnections.removeAll()
        lock.unlock()
    }

    private func handleConnection(_ connection: NWConnection) {
        lock.lock()
        activeConnections.append(connection)
        lock.unlock()

        connection.start(queue: .global())
        readHTTP(connection)
    }

    private func readHTTP(_ connection: NWConnection, accumulatedData: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, _ in
            guard let self else { return }
            var buffer = accumulatedData
            if let content, !content.isEmpty {
                buffer.append(content)
            }

            if let first = buffer.first {
                self.lock.lock()
                if self._firstReceivedByte == nil { self._firstReceivedByte = first }
                self.lock.unlock()
                // A TLS hello on the plain listener is not HTTP. Ending the connection after the byte is stored fails
                // the client at once, so a test that awaits the client's failure reads the byte safely.
                if first == 0x16 {
                    connection.cancel()
                    return
                }
            }

            guard !buffer.isEmpty else {
                if isComplete { connection.cancel() }
                return
            }

            guard let requestString = String(data: buffer, encoding: .utf8) else {
                if isComplete { connection.cancel() }
                return
            }

            let doubleCRLF = "\r\n\r\n"
            guard let range = requestString.range(of: doubleCRLF) else {
                if isComplete {
                    connection.cancel()
                } else {
                    self.readHTTP(connection, accumulatedData: buffer)
                }
                return
            }

            let headerSection = String(requestString[..<range.lowerBound])
            let bodyString = String(requestString[range.upperBound...])
            let bodyData = Data(bodyString.utf8)

            let lines = headerSection.components(separatedBy: "\r\n")
            guard let reqLine = lines.first else {
                connection.cancel()
                return
            }

            let parts = reqLine.split(separator: " ")
            guard parts.count >= 2 else {
                connection.cancel()
                return
            }

            let method = String(parts[0])
            let path = String(parts[1])

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces)
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key.lowercased()] = val
                }
            }

            let expectedContentLength = Int(headers["content-length"] ?? "0") ?? 0
            if bodyData.count < expectedContentLength && !isComplete {
                self.readHTTP(connection, accumulatedData: buffer)
                return
            }

            self.lock.lock()
            self._requestCount += 1
            let captured = CapturedRequest(
                method: method,
                path: path,
                contentType: headers["content-type"],
                connectVersion: headers["connect-protocol-version"],
                csrfToken: headers["x-codeium-csrf-token"],
                body: bodyData
            )
            self._capturedRequests.append(captured)
            let customHandler = self.customResponseHandler
            let streamingHandler = self.customStreamingHandler
            self.lock.unlock()

            if let streamingHandler {
                streamingHandler(connection, method, path, headers, bodyData)
                return
            }

            var responseData: Data
            if let customHandler {
                let res = customHandler(method, path, headers, bodyData)
                let http = "HTTP/1.1 \(res.status) OK\r\nContent-Type: \(res.contentType)\r\nContent-Length: \(res.body.count)\r\nConnection: close\r\n\r\n"
                responseData = http.data(using: .utf8)! + res.body
            } else if method == "POST" && path == "/exa.language_server_pb.LanguageServerService/GetUnleashData" {
                let http = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
                responseData = http.data(using: .utf8)!
            } else if method == "POST" && path == "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary" {
                let http = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(self.fixtureJSONData.count)\r\nConnection: close\r\n\r\n"
                responseData = http.data(using: .utf8)! + self.fixtureJSONData
            } else {
                let http = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found"
                responseData = http.data(using: .utf8)!
            }

            connection.send(content: responseData, completion: .contentProcessed({ _ in
                connection.cancel()
            }))
        }
    }
}

final class AntigravityNativeLoopbackTests: XCTestCase {

    private func loadTestP12Data() throws -> Data {
        let p12URL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-loopback-test-identity.p12")
        return try Data(contentsOf: p12URL)
    }

    private func loadFixtureJSON() throws -> Data {
        let jsonURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-quota-summary.json")
        return try Data(contentsOf: jsonURL)
    }

    private func loadProvenanceJSON() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/antigravity-loopback-test-identity.provenance.json")
        let data = try Data(contentsOf: url)
        return try JSONSerialization.jsonObject(with: data, options: []) as! [String: Any]
    }

    // MARK: - Native Loopback Proofs

    func testProofA_LiveListenerServesProbeAndQuotaViaScopedTLSClient() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        defer { server.stop() }

        let procEnum = DarwinProcessEnumerator()
        guard let currentHandle = try procEnum.currentProcessHandle() else {
            XCTFail("Could not get current process handle")
            return
        }

        let testExecPath = currentHandle.executablePath
        let customProcEnum = DarwinProcessEnumerator(
            pidsRunner: { [currentHandle.pid] },
            pidPathRunner: { _ in testExecPath },
            bsdInfoRunner: { _ in
                let sec = time_t(currentHandle.startTime.timeIntervalSince1970)
                let usec = Int32((currentHandle.startTime.timeIntervalSince1970 - Double(sec)) * 1_000_000)
                return (sec: sec, usec: usec)
            },
            sysctlArgsRunner: { _ in
                var data = Data()
                var argc = Int32(3).littleEndian
                data.append(Data(bytes: &argc, count: MemoryLayout<Int32>.size))
                data.append(Data(testExecPath.utf8)); data.append(0)
                data.append(contentsOf: [0, 0, 0])
                data.append(Data("test_app".utf8)); data.append(0)
                data.append(Data("--csrf_token".utf8)); data.append(0)
                data.append(Data("valid_test_token".utf8)); data.append(0)
                return data
            }
        )

        let portEnum = DarwinListeningPortEnumerator(processEnumerator: customProcEnum)
        let loopbackClient = AntigravityLoopbackHTTPClient(scheme: .https)

        // One hour before earliest reset (2026-08-21T05:29:20Z for gemini-5h) in antigravity-quota-summary.json, so scheduled reads do not force.
        let fixedClock = TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("native-loopback-empty-\(UUID().uuidString)")
        let source = AntigravityLoopbackSource(
            processEnumerator: customProcEnum,
            portEnumerator: portEnum,
            loopbackClient: loopbackClient,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: emptyDir),
            executablePaths: [testExecPath],
            wallClock: fixedClock
        )
        let reader = AntigravityUsageReader(sources: [source])

        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 2)
        XCTAssertGreaterThan(server.requestCount, 0, "Must have reached the live listener")

        let requests = server.capturedRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].path, AntigravityLoopbackHTTPClient.unleashPath)
        XCTAssertEqual(requests[0].path, "/exa.language_server_pb.LanguageServerService/GetUnleashData")
        XCTAssertEqual(requests[1].path, AntigravityLoopbackHTTPClient.quotaPath)
        XCTAssertEqual(requests[1].path, "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary")
        for req in requests {
            XCTAssertEqual(req.method, "POST")
            XCTAssertEqual(req.contentType, "application/json")
            XCTAssertEqual(req.connectVersion, "1")
            XCTAssertEqual(req.csrfToken, "valid_test_token")
            XCTAssertEqual(req.body, AntigravityLoopbackHTTPClient.fixedRequestBodyData)
        }
    }

    /// End-to-end forced-body proof: a .userInitiated read through real client and source
    /// against local TLS listener sends three requests (probe, cached quota, forced quota).
    func testProofA_UserInitiatedSendsThreeRequestsIncludingForcedBody() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        defer { server.stop() }

        let procEnum = DarwinProcessEnumerator()
        guard let currentHandle = try procEnum.currentProcessHandle() else {
            XCTFail("Could not get current process handle")
            return
        }

        let testExecPath = currentHandle.executablePath
        let customProcEnum = DarwinProcessEnumerator(
            pidsRunner: { [currentHandle.pid] },
            pidPathRunner: { _ in testExecPath },
            bsdInfoRunner: { _ in
                let sec = time_t(currentHandle.startTime.timeIntervalSince1970)
                let usec = Int32((currentHandle.startTime.timeIntervalSince1970 - Double(sec)) * 1_000_000)
                return (sec: sec, usec: usec)
            },
            sysctlArgsRunner: { _ in
                var data = Data()
                var argc = Int32(3).littleEndian
                data.append(Data(bytes: &argc, count: MemoryLayout<Int32>.size))
                data.append(Data(testExecPath.utf8)); data.append(0)
                data.append(contentsOf: [0, 0, 0])
                data.append(Data("test_app".utf8)); data.append(0)
                data.append(Data("--csrf_token".utf8)); data.append(0)
                data.append(Data("valid_test_token".utf8)); data.append(0)
                return data
            }
        )

        let portEnum = DarwinListeningPortEnumerator(processEnumerator: customProcEnum)
        let loopbackClient = AntigravityLoopbackHTTPClient(scheme: .https)

        // One hour before earliest reset (2026-08-21T05:29:20Z for gemini-5h) in antigravity-quota-summary.json, so scheduled reads do not force.
        let fixedClock = TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("native-loopback-empty-\(UUID().uuidString)")
        let source = AntigravityLoopbackSource(
            processEnumerator: customProcEnum,
            portEnumerator: portEnum,
            loopbackClient: loopbackClient,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: emptyDir),
            executablePaths: [testExecPath],
            wallClock: fixedClock
        )
        let reader = AntigravityUsageReader(sources: [source])

        let reading = try await reader.read(intent: .userInitiated)
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 2)
        XCTAssertGreaterThan(server.requestCount, 0, "Must have reached the live listener")

        let requests = server.capturedRequests
        XCTAssertEqual(requests.count, 3, "UserInitiated read must send probe, cached quota, and forced quota requests")
        guard requests.count == 3 else { return }
        XCTAssertEqual(requests[0].path, AntigravityLoopbackHTTPClient.unleashPath)
        XCTAssertEqual(requests[0].body, AntigravityLoopbackHTTPClient.fixedRequestBodyData)
        XCTAssertEqual(requests[1].path, AntigravityLoopbackHTTPClient.quotaPath)
        XCTAssertEqual(requests[1].body, AntigravityLoopbackHTTPClient.fixedRequestBodyData)
        XCTAssertEqual(requests[2].path, AntigravityLoopbackHTTPClient.quotaPath)
        XCTAssertEqual(requests[2].body, AntigravityLoopbackHTTPClient.forcedRequestBodyData)
        for req in requests {
            XCTAssertEqual(req.method, "POST")
            XCTAssertEqual(req.contentType, "application/json")
            XCTAssertEqual(req.connectVersion, "1")
            XCTAssertEqual(req.csrfToken, "valid_test_token")
        }
    }

    /// Proof (b): A stale handle whose start time no longer matches is refused with transport inspection failure.
    func testProofB_LiveListenerRefusesStaleHandleWhoseStartTimeNoLongerMatches() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        defer { server.stop() }

        let procEnum = DarwinProcessEnumerator()
        guard let currentHandle = try procEnum.currentProcessHandle() else {
            XCTFail("Could not get current process handle")
            return
        }

        let testExecPath = currentHandle.executablePath
        let bsdCounter = ThreadSafeCounter()
        let customProcEnum = DarwinProcessEnumerator(
            pidsRunner: { [currentHandle.pid] },
            pidPathRunner: { _ in testExecPath },
            bsdInfoRunner: { _ in
                let count = bsdCounter.incrementAndGet()
                if count == 1 {
                    return (sec: 1000, usec: 0)
                } else {
                    let sec = time_t(currentHandle.startTime.timeIntervalSince1970)
                    let usec = Int32((currentHandle.startTime.timeIntervalSince1970 - Double(sec)) * 1_000_000)
                    return (sec: sec, usec: usec)
                }
            },
            sysctlArgsRunner: { _ in
                var data = Data()
                var argc = Int32(3).littleEndian
                data.append(Data(bytes: &argc, count: MemoryLayout<Int32>.size))
                data.append(Data(testExecPath.utf8)); data.append(0)
                data.append(contentsOf: [0, 0, 0])
                data.append(Data("test_app".utf8)); data.append(0)
                data.append(Data("--csrf_token".utf8)); data.append(0)
                data.append(Data("valid_test_token".utf8)); data.append(0)
                return data
            }
        )

        let portEnum = DarwinListeningPortEnumerator(processEnumerator: customProcEnum)
        let loopbackClient = AntigravityLoopbackHTTPClient(scheme: .https)

        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("native-loopback-empty-\(UUID().uuidString)")
        let source = AntigravityLoopbackSource(
            processEnumerator: customProcEnum,
            portEnumerator: portEnum,
            loopbackClient: loopbackClient,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: emptyDir),
            executablePaths: [testExecPath]
        )
        let reader = AntigravityUsageReader(sources: [source])

        do {
            _ = try await reader.read()
            XCTFail("Stale handle must be rejected")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity process inspection failed")
        }

        XCTAssertEqual(server.requestCount, 0, "Stale handle must send zero HTTP requests to live listener")
    }

    func testProofE_DiscoveryRecordReachesLiveListenerWithoutProbe() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        defer { server.stop() }

        let procEnum = DarwinProcessEnumerator()
        guard let currentHandle = try procEnum.currentProcessHandle() else {
            XCTFail("Could not get current process handle")
            return
        }

        let testExecPath = currentHandle.executablePath
        let customProcEnum = DarwinProcessEnumerator(
            pidsRunner: { [currentHandle.pid] },
            pidPathRunner: { _ in testExecPath },
            bsdInfoRunner: { _ in
                let sec = time_t(currentHandle.startTime.timeIntervalSince1970)
                let usec = Int32((currentHandle.startTime.timeIntervalSince1970 - Double(sec)) * 1_000_000)
                return (sec: sec, usec: usec)
            },
            sysctlArgsRunner: { _ in
                var data = Data()
                var argc = Int32(1).littleEndian
                data.append(Data(bytes: &argc, count: MemoryLayout<Int32>.size))
                data.append(Data(testExecPath.utf8)); data.append(0)
                data.append(contentsOf: [0, 0, 0])
                data.append(Data("test_app".utf8)); data.append(0)
                return data
            }
        )

        let tempDir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("proof-e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(tempDir.path, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recordToken = "0f3c2a1e-9b8d-4c7a-8e6f-5d4c3b2a1f0e"
        let recordData = try JSONSerialization.data(withJSONObject: [
            "pid": Int(currentHandle.pid),
            "httpsPort": server.port,
            "csrfToken": recordToken
        ])
        let recordURL = tempDir.appendingPathComponent("hub_1.json")
        try recordData.write(to: recordURL)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: recordURL.path)
        XCTAssertEqual(chmod(recordURL.path, 0o600), 0)

        let portEnum = DarwinListeningPortEnumerator(processEnumerator: customProcEnum)
        let loopbackClient = AntigravityLoopbackHTTPClient(scheme: .https)

        // One hour before earliest reset (2026-08-21T05:29:20Z for gemini-5h) in antigravity-quota-summary.json, so scheduled reads do not force.
        let fixedClock = TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        let source = AntigravityLoopbackSource(
            processEnumerator: customProcEnum,
            portEnumerator: portEnum,
            loopbackClient: loopbackClient,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: tempDir),
            executablePaths: [testExecPath],
            wallClock: fixedClock
        )
        let reader = AntigravityUsageReader(sources: [source])

        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 2)

        let requests = server.capturedRequests
        XCTAssertEqual(requests.count, 1)
        guard let req = requests.first else { return }
        XCTAssertEqual(req.path, AntigravityLoopbackHTTPClient.quotaPath)
        XCTAssertEqual(req.csrfToken, recordToken)
    }

    /// Proof (c): The TLS exception applies to that connection and to no other URLSession.
    func testProofC_TLSExceptionAppliesToScopedClientAndToNoOtherURLSession() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        let csrf = SecretString("test_csrf_token")

        let probeOk = try await client.probeGetUnleashData(port: server.port, csrfToken: csrf)
        XCTAssertTrue(probeOk, "Scoped client must successfully probe live TLS listener on 127.0.0.1")

        let quotaData = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: csrf)
        XCTAssertFalse(quotaData.isEmpty)
        let reading = try AntigravityQuotaDecoder.decode(quotaData)
        XCTAssertEqual(reading.windows.count, 4)

        let standardConfig = URLSessionConfiguration.ephemeral
        let standardSession = URLSession(configuration: standardConfig)
        defer { standardSession.invalidateAndCancel() }

        let testURL = URL(string: "https://127.0.0.1:\(server.port)/exa.language_server_pb.LanguageServerService/GetUnleashData")!
        var request = URLRequest(url: testURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        do {
            _ = try await standardSession.data(for: request)
            XCTFail("Standard URLSession must reject self-signed certificate on 127.0.0.1")
        } catch {
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, NSURLErrorDomain)
            XCTAssertTrue(
                nsError.code == NSURLErrorServerCertificateUntrusted ||
                nsError.code == NSURLErrorSecureConnectionFailed ||
                nsError.code == NSURLErrorServerCertificateHasBadDate,
                "Expected certificate validation error, got code \(nsError.code)"
            )
        }
    }

    /// Proof (d): A non-loopback URL or mismatched host/port is refused outright even when non-nil serverTrust is present.
    func testProofD_NonLoopbackURLOrMismatchedChallengeRefusedOutright() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        let csrf = SecretString("test_csrf_token")

        do {
            _ = try await client.retrieveUserQuotaSummary(port: 0, csrfToken: csrf)
            XCTFail("Port 0 must be refused")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity port out of range")
        }

        var items: CFArray?
        let options = try memoryOnlyPKCS12ImportOptions(passphrase: "antigravity-loopback-test-identity")
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        XCTAssertEqual(status, errSecSuccess)
        let array = try XCTUnwrap(items as? [[String: Any]])
        let identityRef = try XCTUnwrap(array.first?[kSecImportItemIdentity as String] as! SecIdentity?)
        var cert: SecCertificate?
        _ = SecIdentityCopyCertificate(identityRef, &cert)
        var trust: SecTrust?
        _ = SecTrustCreateWithCertificates([cert!] as CFArray, SecPolicyCreateBasicX509(), &trust)

        let delegate = ScopedTLSDelegate(expectedPort: server.port, expectedPath: "/path") { _ in }
        let (session, task) = makeTask(url: URL(string: "https://127.0.0.1:\(server.port)/path")!)
        defer { session.invalidateAndCancel() }

        let foreignSpace = FakeProtectionSpaceWithTrust(
            host: "example.com",
            port: 443,
            authenticationMethod: NSURLAuthenticationMethodServerTrust,
            serverTrust: trust
        )
        let foreignChallenge = URLAuthenticationChallenge(
            protectionSpace: foreignSpace,
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: DummySender()
        )

        var returnedDisposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: foreignChallenge) { disposition, _ in
            returnedDisposition = disposition
        }

        XCTAssertEqual(returnedDisposition, .cancelAuthenticationChallenge, "Mismatched host/port challenge must be cancelled outright")
    }

    // MARK: - Provenance & Endpoint Behavior Edge Cases

    func testTestIdentityMatchesDocumentedProvenance() throws {
        let p12Data = try loadTestP12Data()
        let provenance = try loadProvenanceJSON()

        // 1. Verify actual .p12 file SHA-256 hash matches provenance
        let p12Hash = SHA256.hash(data: p12Data).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(p12Hash, provenance["p12Sha256"] as? String)

        // 2. Import SecIdentity and SecCertificate
        var items: CFArray?
        let options = try memoryOnlyPKCS12ImportOptions(passphrase: "antigravity-loopback-test-identity")
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        XCTAssertEqual(status, errSecSuccess)

        let array = try XCTUnwrap(items as? [[String: Any]])
        let first = try XCTUnwrap(array.first)
        let identityRef = try XCTUnwrap(first[kSecImportItemIdentity as String] as! SecIdentity?)
        var cert: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(identityRef, &cert), errSecSuccess)
        let certObj = try XCTUnwrap(cert)

        // 3. Verify actual Certificate DER SHA-256 fingerprint matches provenance
        let certData = SecCertificateCopyData(certObj) as Data
        let certFingerprint = SHA256.hash(data: certData).map { String(format: "%02X", $0) }.joined(separator: ":")
        XCTAssertEqual(certFingerprint, provenance["certSha256Fingerprint"] as? String)

        // 4. Verify Subject Summary
        guard let summary = SecCertificateCopySubjectSummary(certObj) as String? else {
            XCTFail("Missing subject summary")
            return
        }
        XCTAssertEqual(summary, "127.0.0.1")
        XCTAssertEqual(provenance["subject"] as? String, "/CN=127.0.0.1")
        XCTAssertEqual(provenance["password"] as? String, "antigravity-loopback-test-identity")

        // 5. Extract validity dates and SAN directly from SecCertificate (fail-closed)
        let oids: [CFString] = [
            kSecOIDX509V1ValidityNotBefore,
            kSecOIDX509V1ValidityNotAfter,
            kSecOIDSubjectAltName
        ]
        let valuesDict = try XCTUnwrap(
            SecCertificateCopyValues(certObj, oids as CFArray, nil) as? [String: [String: Any]],
            "SecCertificateCopyValues must return values dictionary"
        )
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        let notBeforeEntry = try XCTUnwrap(valuesDict[kSecOIDX509V1ValidityNotBefore as String], "Missing notBefore entry")
        let notBeforeNum = try XCTUnwrap(notBeforeEntry[kSecPropertyKeyValue as String] as? NSNumber, "notBefore must be NSNumber CFAbsoluteTime")
        let notBeforeDate = Date(timeIntervalSinceReferenceDate: notBeforeNum.doubleValue)
        let notBeforeStr = formatter.string(from: notBeforeDate)
        XCTAssertEqual(notBeforeStr, try XCTUnwrap(provenance["notBefore"] as? String))

        let notAfterEntry = try XCTUnwrap(valuesDict[kSecOIDX509V1ValidityNotAfter as String], "Missing notAfter entry")
        let notAfterNum = try XCTUnwrap(notAfterEntry[kSecPropertyKeyValue as String] as? NSNumber, "notAfter must be NSNumber CFAbsoluteTime")
        let notAfterDate = Date(timeIntervalSinceReferenceDate: notAfterNum.doubleValue)
        let notAfterStr = formatter.string(from: notAfterDate)
        XCTAssertEqual(notAfterStr, try XCTUnwrap(provenance["notAfter"] as? String))

        let sanEntry = try XCTUnwrap(valuesDict[kSecOIDSubjectAltName as String], "Missing subjectAltName entry")
        let sanArray = try XCTUnwrap(sanEntry[kSecPropertyKeyValue as String] as? [[String: Any]], "subjectAltName must be array of property dictionaries")
        let sanValues = sanArray.compactMap { $0[kSecPropertyKeyValue as String] as? String }
        XCTAssertTrue(sanValues.contains("127.0.0.1") || sanValues.contains("IP:127.0.0.1"), "SAN must contain 127.0.0.1")
        XCTAssertEqual(provenance["subjectAltName"] as? String, "IP:127.0.0.1")
    }

    func testLiveListenerRejectsInvalidJSONContentType() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        server.customResponseHandler = { method, path, _, _ in
            return (status: 200, contentType: "text/html", body: Data("<html></html>".utf8))
        }
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        do {
            _ = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("tok"))
            XCTFail("Expected invalidPayload Content-Type error")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Antigravity response Content-Type must be application/json")
        }
    }

    func testLiveListenerRejectsMalformedJSON() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        server.customResponseHandler = { method, path, _, _ in
            return (status: 200, contentType: "application/json", body: Data("{invalid json".utf8))
        }
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        do {
            _ = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("tok"))
            XCTFail("Expected invalidPayload error")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Antigravity response was not valid JSON")
        }
    }

    func testLiveListenerRejectsResponseExceeding1MiB() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        // Serve 1 MiB + 1 byte payload
        let oversizedBody = Data(repeating: UInt8(ascii: " "), count: 1024 * 1024 + 1)
        server.customResponseHandler = { method, path, _, _ in
            return (status: 200, contentType: "application/json", body: oversizedBody)
        }
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        do {
            _ = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("tok"))
            XCTFail("Expected invalidPayload for > 1 MiB response")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Antigravity response exceeded 1 MiB limit")
        }
    }

    func testLiveListenerRejectsChunkedOversizedResponseWithPromptCancellation() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        defer { server.stop() }

        let streamContext = StreamContext()

        server.customStreamingHandler = { connection, method, path, _, _ in
            let initialHeader = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n"
            connection.send(content: initialHeader.data(using: .utf8)!, completion: .contentProcessed({ error in
                if error != nil {
                    streamContext.markClientClosed()
                    return
                }

                @Sendable func sendNextChunk(index: Int) {
                    guard index < 30 else {
                        connection.send(content: "0\r\n\r\n".data(using: .utf8)!, completion: .contentProcessed({ _ in
                            connection.cancel()
                        }))
                        return
                    }

                    let chunkData = Data(repeating: UInt8(ascii: "a"), count: 64 * 1024)
                    let hexLen = String(chunkData.count, radix: 16)
                    let payload = "\(hexLen)\r\n".data(using: .utf8)! + chunkData + "\r\n".data(using: .utf8)!

                    connection.send(content: payload, completion: .contentProcessed({ sendErr in
                        if sendErr != nil {
                            streamContext.markClientClosed()
                            connection.cancel()
                            return
                        }
                        streamContext.recordChunk()
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
                            sendNextChunk(index: index + 1)
                        }
                    }))
                }

                sendNextChunk(index: 0)
            }))
        }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        do {
            _ = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("tok"))
            XCTFail("Expected invalidPayload for > 1 MiB response")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Antigravity response exceeded 1 MiB limit")
            XCTAssertLessThan(streamContext.chunksSent, 30, "Streaming must have been terminated promptly before 30 chunks")
        }
    }

    func testLiveListenerTimesOutAfter3SecondsWithoutParentCancellation() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        defer { server.stop() }

        // Stalled handler sleeps for 6.0s without sending HTTP response
        server.customResponseHandler = { _, _, _, _ in
            Thread.sleep(forTimeInterval: 6.0)
            return (status: 200, contentType: "application/json", body: Data("{}".utf8))
        }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        let start = Date()
        do {
            _ = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("tok"))
            XCTFail("Expected timeout transport error")
        } catch let ReadFailure.transport(msg) {
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertEqual(msg, "Antigravity request timed out")
            XCTAssertGreaterThanOrEqual(elapsed, 2.7, "Must wait for full 3.0s request timeout")
            XCTAssertLessThan(elapsed, 5.5, "Must abort around 3.0s timeout, not default 60.0s")
        }
    }

    func testLiveListenerTimeoutObserverReceivesNumericCodeBeforeTransportFailure() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        defer { server.stop() }

        server.customResponseHandler = { _, _, _, _ in
            Thread.sleep(forTimeInterval: 6.0)
            return (status: 200, contentType: "application/json", body: Data("{}".utf8))
        }

        let client: any AntigravityLoopbackClient = AntigravityLoopbackHTTPClient(scheme: .https)
        final class CodeBox: @unchecked Sendable {
            private var codes: [Int] = []
            private let lock = NSLock()
            func add(_ c: Int) {
                lock.lock()
                codes.append(c)
                lock.unlock()
            }
            func getResults() -> (count: Int, first: Int?) {
                lock.lock()
                defer { lock.unlock() }
                return (codes.count, codes.first)
            }
        }
        let box = CodeBox()
        let start = Date()
        do {
            _ = try await client.retrieveUserQuotaSummary(
                port: server.port,
                csrfToken: SecretString("tok"),
                onNetworkErrorCode: { code in box.add(code) }
            )
            XCTFail("Expected timeout transport error")
        } catch let ReadFailure.transport(msg) {
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertEqual(msg, "Antigravity request timed out")
            XCTAssertGreaterThanOrEqual(elapsed, 2.7, "Must wait for full 3.0s request timeout")
            let (count, firstCode) = box.getResults()
            XCTAssertEqual(count, 1, "Observer must be called exactly once")
            XCTAssertEqual(firstCode, NSURLErrorTimedOut, "Observer must receive NSURLErrorTimedOut (-1001)")
        }
    }

    func testLiveListenerRejectsResponseExceedingMaxJSONDepth() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        // Depth 11 nesting
        let depth11JSON = "{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":{\"f\":{\"g\":{\"h\":{\"i\":{\"j\":{\"k\":1}}}}}}}}}}}"
        server.customResponseHandler = { method, path, _, _ in
            return (status: 200, contentType: "application/json", body: Data(depth11JSON.utf8))
        }
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        do {
            _ = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("tok"))
            XCTFail("Expected invalidPayload for depth > 10 JSON")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Antigravity response exceeded maximum JSON nesting depth")
        }
    }

    func testLiveListenerRejectsHTTP500() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        server.customResponseHandler = { method, path, _, _ in
            return (status: 500, contentType: "application/json", body: Data("{}".utf8))
        }
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        do {
            _ = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("tok"))
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity quota request returned HTTP 500")
        }
    }

    func testLiveListenerCancelsClientTaskWhenParentTaskIsCancelled() async throws {
        let p12Data = try loadTestP12Data()
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(
            p12Data: p12Data,
            password: "antigravity-loopback-test-identity",
            fixtureJSONData: fixtureData
        )
        // Stalled handler that sleeps and never sends HTTP response
        server.customResponseHandler = { method, path, _, _ in
            Thread.sleep(forTimeInterval: 5.0)
            return (status: 200, contentType: "application/json", body: Data("{}".utf8))
        }
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        let task = Task {
            try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("tok"))
        }

        // Wait slightly for connection to start, then cancel parent task
        try await Task.sleep(nanoseconds: 50_000_000) // 50 ms
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Cancelled client task must throw CancellationError")
        } catch is CancellationError {
            // Expected
        }
    }

    // MARK: - Plain HTTP for Quota Finch's own agy child (plan 2026-12-17-agy-child-plain-http.md)

    /// T1. `agy` 1.5.32 answers only over plain HTTP. The `.http` client reaches a plain listener through the
    /// production executor and sends the same request the HTTPS client sends.
    func testPlainHTTPClientReadsQuotaFromPlainListener() async throws {
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(plainTCPFixtureJSONData: fixtureData)
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .http)
        let data = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("child-nonce"))

        XCTAssertEqual(data, fixtureData)
        let requests = server.capturedRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.method, "POST")
        XCTAssertEqual(requests.first?.path, AntigravityLoopbackHTTPClient.quotaPath)
        XCTAssertEqual(requests.first?.contentType, "application/json")
        XCTAssertEqual(requests.first?.csrfToken, "child-nonce")
        XCTAssertEqual(requests.first?.connectVersion, "1")
        XCTAssertEqual(requests.first?.body, AntigravityLoopbackHTTPClient.fixedRequestBodyData)
    }

    /// T2. The editor's `.https` client still opens TLS. The assertion is on the byte the listener received, not on the
    /// client's error, which can be -1200, -1005 or a timeout against a plain listener (agent.log, 17 Dec 2026).
    func testHTTPSClientSendsTLSHelloToPlainListener() async throws {
        let fixtureData = try loadFixtureJSON()
        let server = try LoopbackServer(plainTCPFixtureJSONData: fixtureData)
        defer { server.stop() }

        let client = AntigravityLoopbackHTTPClient(scheme: .https)
        do {
            _ = try await client.retrieveUserQuotaSummary(port: server.port, csrfToken: SecretString("tok"))
            XCTFail("An HTTPS client must not read from a plain listener")
        } catch {}

        XCTAssertEqual(server.firstReceivedByte, 0x16, "Expected a TLS handshake record")
        XCTAssertEqual(server.requestCount, 0)
    }

    /// Safe in-memory options test: validates that memoryOnlyPKCS12ImportOptions provides the
    /// kSecImportToMemoryOnly flag on macOS 15+ without invoking any Security framework import.
    func testMemoryOnlyPKCS12ImportOptionsIncludesMemoryOnlyFlag() throws {
        let options = try memoryOnlyPKCS12ImportOptions(passphrase: "test-passphrase")
        XCTAssertEqual(options[kSecImportExportPassphrase as String] as? String, "test-passphrase")
        if #available(macOS 15.0, *) {
            let memoryOnly = options[kSecImportToMemoryOnly as String] as? Bool
            XCTAssertEqual(memoryOnly, true, "kSecImportToMemoryOnly must be set to true to prevent writing to default keychain")
        }
    }
}

private final class StreamContext: @unchecked Sendable {
    private let lock = NSLock()
    private var _clientClosedEarly = false
    private var _chunksSent = 0

    var clientClosedEarly: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _clientClosedEarly
    }

    var chunksSent: Int {
        lock.lock()
        defer { lock.unlock() }
        return _chunksSent
    }

    func recordChunk() {
        lock.lock()
        defer { lock.unlock() }
        _chunksSent += 1
    }

    func markClientClosed() {
        lock.lock()
        defer { lock.unlock() }
        _clientClosedEarly = true
    }
}

private final class FakeProtectionSpaceWithTrust: URLProtectionSpace, @unchecked Sendable {
    private let stubbedServerTrust: SecTrust?

    init(host: String, port: Int, authenticationMethod: String, serverTrust: SecTrust?) {
        self.stubbedServerTrust = serverTrust
        super.init(host: host, port: port, protocol: "https", realm: nil, authenticationMethod: authenticationMethod)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var serverTrust: SecTrust? { stubbedServerTrust }
}

private final class DummySender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) {}
    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) {}
}

private func makeTask(url: URL, method: String = "POST") -> (URLSession, URLSessionDataTask) {
    let config = URLSessionConfiguration.ephemeral
    let session = URLSession(configuration: config)
    var request = URLRequest(url: url)
    request.httpMethod = method
    let task = session.dataTask(with: request)
    return (session, task)
}
