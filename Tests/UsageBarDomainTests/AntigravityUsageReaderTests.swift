import Darwin
import os
import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

private final class FakeProcessEnumerator: ProcessEnumerator, @unchecked Sendable {
    var processesResult: Result<[ProcessHandle], Error> = .success([])
    var secretFlags: [ProcessHandle: Result<SecretString?, Error>] = [:]
    var isAliveResults: [ProcessHandle: Result<Bool, Error>] = [:]

    private(set) var processesCallCount = 0
    private(set) var secretFlagCallCount = 0
    private(set) var isAliveCallCount = 0
    private(set) var observedExecutablePaths: [String] = []

    func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
        processesCallCount += 1
        observedExecutablePaths.append(path)
        switch processesResult {
        case .success(let handles): return handles.filter { $0.executablePath == path }
        case .failure(let error): throw error
        }
    }

    func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? {
        secretFlagCallCount += 1
        if let res = secretFlags[process] {
            switch res {
            case .success(let secret): return secret
            case .failure(let error): throw error
            }
        }
        return nil
    }

    func isAlive(_ process: ProcessHandle) throws -> Bool {
        isAliveCallCount += 1
        if let res = isAliveResults[process] {
            switch res {
            case .success(let alive): return alive
            case .failure(let error): throw error
            }
        }
        return true
    }
}

private final class FakeListeningPortEnumerator: ListeningPortEnumerator, @unchecked Sendable {
    var portResults: [ProcessHandle: Result<[Int], Error>] = [:]
    var portResultSequence: [Result<[Int], Error>] = []
    private(set) var callCount = 0
    private(set) var requestedHandles: [ProcessHandle] = []

    func listeningTCPPorts(for process: ProcessHandle) throws -> [Int] {
        callCount += 1
        requestedHandles.append(process)
        if !portResultSequence.isEmpty {
            let next = portResultSequence.removeFirst()
            return try next.get()
        }
        if let res = portResults[process] {
            switch res {
            case .success(let ports): return ports
            case .failure(let error): throw error
            }
        }
        return []
    }
}

private final class FakeAntigravityLoopbackClient: AntigravityLoopbackClient, @unchecked Sendable {
    private let stateLock = NSLock()

    var probeResults: [Int: Result<Bool, Error>] = [:]
    var quotaResults: [Int: Result<Data, Error>] = [:]
    var quotaResultSequence: [Int: [Result<Data, Error>]] = [:]
    var refreshResults: [Int: Result<Data?, Error>] = [:]

    private var _probedPorts: [Int] = []
    private var _probedTokens: [SecretString?] = []
    private var _quotaPorts: [Int] = []
    private var _quotaTokens: [SecretString?] = []
    private var _refreshedPorts: [Int] = []

    var probedPorts: [Int] { stateLock.withLock { _probedPorts } }
    var probedTokens: [SecretString?] { stateLock.withLock { _probedTokens } }
    var quotaPorts: [Int] { stateLock.withLock { _quotaPorts } }
    var quotaTokens: [SecretString?] { stateLock.withLock { _quotaTokens } }
    var refreshedPorts: [Int] { stateLock.withLock { _refreshedPorts } }

    var onProbe: ((Int) async -> Void)?
    var onQuota: ((Int) async -> Void)?
    var onRefresh: ((Int) async -> Void)?

    func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool {
        let (hook, res): (((Int) async -> Void)?, Result<Bool, Error>?) = stateLock.withLock {
            _probedPorts.append(port)
            _probedTokens.append(csrfToken)
            return (onProbe, probeResults[port])
        }
        if let hook { await hook(port) }
        if let res {
            return try res.get()
        }
        return false
    }

    func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
        let (hook, res): (((Int) async -> Void)?, Result<Data, Error>?) = stateLock.withLock {
            _quotaPorts.append(port)
            _quotaTokens.append(csrfToken)
            let scripted: Result<Data, Error>?
            if var seq = quotaResultSequence[port], !seq.isEmpty {
                scripted = seq.removeFirst()
                quotaResultSequence[port] = seq
            } else {
                scripted = quotaResults[port]
            }
            return (onQuota, scripted)
        }
        if let hook { await hook(port) }
        if let res {
            return try res.get()
        }
        throw ReadFailure.transport("Antigravity quota request returned HTTP 500")
    }

    func refreshUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data? {
        let hook: ((Int) async -> Void)? = stateLock.withLock {
            _refreshedPorts.append(port)
            return onRefresh
        }
        if let hook { await hook(port) }
        let res: Result<Data?, Error>? = stateLock.withLock { refreshResults[port] }
        if let res {
            return try res.get()
        }
        return nil
    }
}

final class AntigravityUsageReaderTests: XCTestCase {
    private func makeLoopbackSource(
        processEnumerator: any ProcessEnumerator,
        portEnumerator: any ListeningPortEnumerator,
        loopbackClient: any AntigravityLoopbackClient,
        discoveryFileReader: AntigravityDiscoveryFileReader? = nil,
        sleeper: any Sleeper = SystemSleeper(),
        executablePaths: [String] = AntigravityLoopbackSource.defaultExecutablePaths,
        hubExecutablePath: String = AntigravityLoopbackSource.defaultHubExecutablePath,
        wallClock: any WallClock = SystemWallClock(),
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) -> AntigravityLoopbackSource {
        let reader = discoveryFileReader ?? AntigravityDiscoveryFileReader(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("reader-empty-\(UUID().uuidString)")
        )
        return AntigravityLoopbackSource(
            processEnumerator: processEnumerator,
            portEnumerator: portEnumerator,
            loopbackClient: loopbackClient,
            discoveryFileReader: reader,
            sleeper: sleeper,
            executablePaths: executablePaths,
            hubExecutablePath: hubExecutablePath,
            wallClock: wallClock,
            onDiagnostic: onDiagnostic
        )
    }

    private func makeReader(
        processEnumerator: any ProcessEnumerator,
        portEnumerator: any ListeningPortEnumerator,
        loopbackClient: any AntigravityLoopbackClient,
        discoveryFileReader: AntigravityDiscoveryFileReader? = nil,
        sleeper: any Sleeper = SystemSleeper(),
        executablePaths: [String] = AntigravityLoopbackSource.defaultExecutablePaths,
        hubExecutablePath: String = AntigravityLoopbackSource.defaultHubExecutablePath,
        wallClock: any WallClock = SystemWallClock(),
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) -> AntigravityUsageReader {
        let source = makeLoopbackSource(
            processEnumerator: processEnumerator,
            portEnumerator: portEnumerator,
            loopbackClient: loopbackClient,
            discoveryFileReader: discoveryFileReader,
            sleeper: sleeper,
            executablePaths: executablePaths,
            hubExecutablePath: hubExecutablePath,
            wallClock: wallClock,
            onDiagnostic: onDiagnostic
        )
        return AntigravityUsageReader(sources: [source])
    }

    private let sampleValidQuotaJSON = """
    {
      "response": {
        "groups": [
          {
            "displayName": "Gemini Models",
            "buckets": [
              {
                "bucketId": "gemini-5h",
                "window": "5h",
                "remainingFraction": 0.85,
                "resetTime": "2026-08-21T18:00:00Z"
              },
              {
                "bucketId": "gemini-weekly",
                "window": "weekly",
                "remainingFraction": 0.70,
                "resetTime": "2026-08-24T00:00:00Z"
              }
            ]
          },
          {
            "displayName": "Claude and GPT models",
            "buckets": [
              {
                "bucketId": "3p-5h",
                "window": "5h",
                "remainingFraction": 0.50,
                "resetTime": "2026-08-21T18:00:00Z"
              },
              {
                "bucketId": "3p-weekly",
                "window": "weekly",
                "remainingFraction": 0.25,
                "resetTime": "2026-08-24T00:00:00Z"
              }
            ]
          }
        ]
      }
    }
    """.data(using: .utf8)!

    func testDescriptorValues() {
        let reader = AntigravityUsageReader(sources: [])
        XCTAssertEqual(reader.descriptor.provider, .antigravity)
        XCTAssertEqual(reader.descriptor.source.rawValue, "antigravity.local.quota-summary")
        XCTAssertEqual(reader.descriptor.sourceDisplayName, "Antigravity Language Server")
        XCTAssertEqual(reader.descriptor.cost, .free)
        XCTAssertEqual(reader.descriptor.pollInterval, 300)
        XCTAssertEqual(reader.descriptor.minimumInterval, 5)
        XCTAssertFalse(reader.descriptor.retainsLastGoodOnFailure)
        XCTAssertEqual(reader.descriptor.presentation.compactLabel, "AG")
        XCTAssertEqual(reader.descriptor.presentation.displayName, "Antigravity")
        XCTAssertEqual(reader.descriptor.presentation.accessibilityName, "Antigravity")
    }

    func testZeroMatchingProcessesReturnsProviderNotRunningWithoutInspectingArgvOrPortsOrHTTP() async throws {
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([])
        let portEnum = FakeListeningPortEnumerator()
        let client = FakeAntigravityLoopbackClient()

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected providerNotRunning")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .providerNotRunning)
        }

        XCTAssertEqual(procEnum.processesCallCount, 2)
        XCTAssertEqual(procEnum.secretFlagCallCount, 0, "Must not inspect argv when no process found")
        XCTAssertEqual(portEnum.callCount, 0, "Must not inspect ports when no process found")
        XCTAssertEqual(client.probedPorts.count, 0, "Must not call HTTP when no process found")
    }

    func testProcessEnumerationErrorThrowsTransportWithoutCollapsingToNotRunning() async throws {
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .failure(ProcessInspectionError.enumerationFailed("libproc failed"))
        let portEnum = FakeListeningPortEnumerator()
        let client = FakeAntigravityLoopbackClient()

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity process inspection failed")
            XCTAssertFalse(msg.contains("libproc"), "Must not interpolate raw underlying error")
        }
    }

    func testMoreThanEightProcessesThrowsProcessInspectionFailed() async throws {
        let procEnum = FakeProcessEnumerator()
        let handles = (1...9).map { i in
            ProcessHandle(pid: Int32(i * 100), startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        }
        procEnum.processesResult = .success(handles)
        let portEnum = FakeListeningPortEnumerator()
        let client = FakeAntigravityLoopbackClient()

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error for > 8 processes")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity process inspection failed")
        }
    }

    func testMissingCSRFFlagSkipsHandleAndReturnsEndpointNotFound() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 1234, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(nil)

        let portEnum = FakeListeningPortEnumerator()
        let client = FakeAntigravityLoopbackClient()

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected endpointNotFound")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .endpointNotFound)
        }

        XCTAssertEqual(portEnum.callCount, 0, "Must not query ports if CSRF token is missing")
    }

    func testSecretFlagThrowingThrowsTransportInspectionFailed() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 1234, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .failure(ProcessInspectionError.duplicateFlag)

        let portEnum = FakeListeningPortEnumerator()
        let client = FakeAntigravityLoopbackClient()

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity process inspection failed")
        }
    }

    func testNoListeningPortsSkipsHandleAndReturnsEndpointNotFound() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 1234, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_secret"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([])
        let client = FakeAntigravityLoopbackClient()

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected endpointNotFound")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .endpointNotFound)
        }

        XCTAssertEqual(client.probedPorts.count, 0)
    }

    func testSecretFlagThrowingProcessGoneThrowsTransportInspectionFailed() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 1234, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .failure(ProcessInspectionError.processGone)

        let portEnum = FakeListeningPortEnumerator()
        let client = FakeAntigravityLoopbackClient()

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity process inspection failed")
        }
    }

    func testPortEnumerationThrowingProcessGoneThrowsTransportInspectionFailed() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 1234, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_secret"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .failure(ProcessInspectionError.processGone)
        let client = FakeAntigravityLoopbackClient()

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity process inspection failed")
        }
    }

    func testMoreThanSixteenPortsThrowsProcessInspectionFailed() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 1234, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_secret"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success(Array(50001...50017))
        let client = FakeAntigravityLoopbackClient()

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error for > 16 ports")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity process inspection failed")
        }
    }

    func testFirstPortFailsProbeSecondPortSucceedsProbeAndReadsQuota() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 1234, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_val"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50002, 50001]) // Unordered: must sort to 50001 then 50002

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(false)
        client.probeResults[50002] = .success(true)
        client.quotaResults[50002] = .success(sampleValidQuotaJSON)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 2)
        XCTAssertEqual(client.probedPorts, [50001, 50002])
        XCTAssertEqual(client.quotaPorts, [50002])
        XCTAssertEqual(client.quotaTokens[0]?.reveal(), "csrf_val")
    }

    func testMultipleHandlesSortedByPIDSelectsLowestPIDFirst() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle200 = ProcessHandle(pid: 200, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        let handle100 = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        let handle300 = ProcessHandle(pid: 300, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")

        // Input out of order
        procEnum.processesResult = .success([handle200, handle300, handle100])
        procEnum.secretFlags[handle100] = .success(SecretString("csrf_100"))
        procEnum.secretFlags[handle200] = .success(SecretString("csrf_200"))
        procEnum.secretFlags[handle300] = .success(SecretString("csrf_300"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle100] = .success([50001])
        portEnum.portResults[handle200] = .success([50002])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.quotaResults[50001] = .success(sampleValidQuotaJSON)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(client.probedPorts, [50001], "Must probe lowest PID (100) first and stop when valid")
        XCTAssertEqual(client.quotaPorts, [50001])
    }

    func testProbeSucceedsButIsAliveReturnsFalseAbandonsCandidateAndContinues() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle1 = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        let handle2 = ProcessHandle(pid: 200, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")

        procEnum.processesResult = .success([handle1, handle2])
        procEnum.secretFlags[handle1] = .success(SecretString("csrf_1"))
        procEnum.secretFlags[handle2] = .success(SecretString("csrf_2"))

        procEnum.isAliveResults[handle1] = .success(false) // Stale / died right after probe
        procEnum.isAliveResults[handle2] = .success(true)

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle1] = .success([50001])
        portEnum.portResults[handle2] = .success([50002])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.probeResults[50002] = .success(true)
        client.quotaResults[50002] = .success(sampleValidQuotaJSON)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(client.quotaPorts, [50002], "Must NOT call quota on handle1 because isAlive was false")
    }

    func testAllCandidatesFailProbeReturnsEndpointNotFound() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001, 50002])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(false)
        client.probeResults[50002] = .failure(ReadFailure.transport("Connection refused"))

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected endpointNotFound")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .endpointNotFound)
        }

        XCTAssertEqual(client.quotaPorts.count, 0)
    }

    func testSelectedQuotaFailsWithNon200IsTerminalAndDoesNotTryLaterCandidate() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001, 50002])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.quotaResults[50001] = .failure(ReadFailure.transport("Antigravity quota request returned HTTP 500"))

        client.probeResults[50002] = .success(true)
        client.quotaResults[50002] = .success(sampleValidQuotaJSON)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected terminal transport error from selected port")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity quota request returned HTTP 500")
        }

        XCTAssertEqual(client.probedPorts, [50001], "Must NOT probe later port 50002 after selected endpoint fails quota")
        XCTAssertEqual(client.quotaPorts, [50001])
    }

    func testSelectedQuotaReturnsInvalidJSONThrowsInvalidPayload() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.quotaResults[50001] = .success("<html>Invalid</html>".data(using: .utf8)!)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected invalidPayload error")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertTrue(msg.contains("valid JSON dictionary"))
        }
    }

    func testCapturedFixtureReachesDecoderAndReturnsFourWindows() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001])

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Support
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .appendingPathComponent("Fixtures/antigravity-quota-summary.json")
        let fixtureData = try Data(contentsOf: fixtureURL)

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.quotaResults[50001] = .success(fixtureData)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 2)
        XCTAssertEqual(Set(reading.windows.map { $0.id.rawValue }), [
            "antigravity.gemini-5h",
            "antigravity.gemini-weekly",
            "antigravity.3p-5h",
            "antigravity.3p-weekly"
        ])
    }

    func testDiscoveryTimeoutExceeding15SecondsThrowsDiscoveryTimedOut() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001])

        let sleeper = TestSleeper()

        let client = FakeAntigravityLoopbackClient()
        client.onProbe = { _ in
            // Simulate slow probe that lets the 15-second timeout elapse
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            sleeper: sleeper
        )

        // Run reader and immediately advance sleeper past 15 seconds
        let task = Task {
            try await reader.read()
        }

        // Give the task group a moment to start sleeping
        try? await Task.sleep(nanoseconds: 10_000_000)
        sleeper.advance(by: .seconds(16))

        do {
            _ = try await task.value
            XCTFail("Expected timeout error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity discovery timed out")
        }
    }

    func testTaskCancellationDuringProbeThrowsCancellationError() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001, 50002])

        let probeStarted = expectation(description: "Probe started")
        let client = FakeAntigravityLoopbackClient()
        client.onProbe = { _ in
            probeStarted.fulfill()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        let task = Task {
            try await reader.read()
        }

        await fulfillment(of: [probeStarted], timeout: 5.0)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Success
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(client.probedPorts, [50001], "Must not continue to probe later ports after cancellation")
        XCTAssertEqual(client.quotaPorts.count, 0, "Must not proceed to quota after cancellation")
    }

    func testTaskCancellationDuringQuotaThrowsCancellationError() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001])

        let quotaStarted = expectation(description: "Quota started")
        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.quotaResults[50001] = .success(sampleValidQuotaJSON)
        client.onQuota = { _ in
            quotaStarted.fulfill()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        let task = Task {
            try await reader.read()
        }

        await fulfillment(of: [quotaStarted], timeout: 5.0)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Success
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testClientResumingAfterParentCancellationThrowsCancellationError() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001])

        let probeStarted = expectation(description: "Probe started")
        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.onProbe = { _ in
            probeStarted.fulfill()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            // Client finishes normally after cancellation
        }

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        let task = Task {
            try await reader.read()
        }

        await fulfillment(of: [probeStarted], timeout: 5.0)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Success
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(client.quotaPorts.count, 0, "Must not proceed to quota if parent task was cancelled")
    }

    func testClientProbeThrowsCancellationErrorPropagatesWithoutTranslating() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001, 50002])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .failure(CancellationError())

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Success
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(client.probedPorts, [50001], "Must not continue to later ports when probe is cancelled")
    }

    func testClientQuotaThrowsCancellationErrorPropagatesWithoutTranslating() async throws {
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("csrf_1"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.quotaResults[50001] = .failure(CancellationError())

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Success
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testSentinelCSRFAndSentinelArgvNeverAppearInThrownErrorMessages() async throws {
        let sentinelToken = "SUPER_SECRET_CSRF_SENTINEL_XYZ_98765"
        let procEnum = FakeProcessEnumerator()
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1000), startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString(sentinelToken))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.quotaResults[50001] = .failure(ReadFailure.transport("Antigravity quota request returned HTTP 500"))

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected failure")
        } catch {
            let desc = String(describing: error)
            XCTAssertFalse(desc.contains(sentinelToken), "Sentinel CSRF must never appear in error description")
        }
    }

    // MARK: - Decision 7 Reducer Tests

    func testReducerReturnsFirstSuccessImmediatelyWithoutCallingSecondSource() async throws {
        let reading = ProviderReading(windows: [], pools: [])
        let source1 = FakeAntigravitySource(sourceID: "src1", sourceDisplayName: "Source 1", result: .success(reading))
        let source2 = FakeAntigravitySource(sourceID: "src2", sourceDisplayName: "Source 2", result: .failure(ReadFailure.unavailable(.providerNotRunning)))

        let reader = AntigravityUsageReader(sources: [source1, source2])
        let result = try await reader.read()
        XCTAssertEqual(source1.readCount, 1)
        XCTAssertEqual(source2.readCount, 0, "Second source must not be called when first source succeeds")
        XCTAssertEqual(result.windows.count, 0)
    }

    func testReducerAppClosedAndAgyMissingYieldsAgyBinaryMissing() async throws {
        let source1 = FakeAntigravitySource(sourceID: "src1", sourceDisplayName: "Source 1", result: .failure(ReadFailure.unavailable(.providerNotRunning)))
        let source2 = FakeAntigravitySource(sourceID: "src2", sourceDisplayName: "Source 2", result: .failure(ReadFailure.unavailable(.providerBinaryMissing)))

        let reader = AntigravityUsageReader(sources: [source1, source2])
        do {
            _ = try await reader.read()
            XCTFail("Expected providerBinaryMissing")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .providerBinaryMissing)
        }
    }

    func testReducerAppTransportErrorAndAgyMissingYieldsAppTransportError() async throws {
        let source1 = FakeAntigravitySource(sourceID: "src1", sourceDisplayName: "Source 1", result: .failure(ReadFailure.transport("HTTP 500")))
        let source2 = FakeAntigravitySource(sourceID: "src2", sourceDisplayName: "Source 2", result: .failure(ReadFailure.unavailable(.providerBinaryMissing)))

        let reader = AntigravityUsageReader(sources: [source1, source2])
        do {
            _ = try await reader.read()
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "HTTP 500")
        }
    }

    func testReducerAppClosedAndAgyNotReadyYieldsAgyNotReady() async throws {
        let source1 = FakeAntigravitySource(sourceID: "src1", sourceDisplayName: "Source 1", result: .failure(ReadFailure.unavailable(.providerNotRunning)))
        let source2 = FakeAntigravitySource(sourceID: "src2", sourceDisplayName: "Source 2", result: .failure(ReadFailure.unavailable(.providerNotReady)))

        let reader = AntigravityUsageReader(sources: [source1, source2])
        do {
            _ = try await reader.read()
            XCTFail("Expected providerNotReady")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .providerNotReady)
        }
    }

    func testReducerAllSourcesAbsentYieldsProviderNotRunning() async throws {
        let source1 = FakeAntigravitySource(sourceID: "src1", sourceDisplayName: "Source 1", result: .failure(ReadFailure.unavailable(.providerNotRunning)))
        let source2 = FakeAntigravitySource(sourceID: "src2", sourceDisplayName: "Source 2", result: .failure(ReadFailure.unavailable(.providerNotRunning)))

        let reader = AntigravityUsageReader(sources: [source1, source2])
        do {
            _ = try await reader.read()
            XCTFail("Expected providerNotRunning")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .providerNotRunning)
        }
    }

    func testReducerCancellationShortCircuitsImmediatelyWithoutCallingNextSource() async throws {
        let source1 = FakeAntigravitySource(sourceID: "src1", sourceDisplayName: "Source 1", result: .failure(CancellationError()))
        let source2 = FakeAntigravitySource(sourceID: "src2", sourceDisplayName: "Source 2", result: .failure(ReadFailure.unavailable(.providerBinaryMissing)))

        let reader = AntigravityUsageReader(sources: [source1, source2])
        do {
            _ = try await reader.read()
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(source1.readCount, 1)
        XCTAssertEqual(source2.readCount, 0, "Second source must not be invoked after CancellationError")
    }

    // MARK: - Native Field Notes Transitions

    @MainActor
    func testAntigravityTransitionThroughCoordinatorIntoProjectionAndFieldNotes() async throws {
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let procEnum = FakeProcessEnumerator()
        let portEnum = FakeListeningPortEnumerator()
        let loopClient = FakeAntigravityLoopbackClient()

        let handle = ProcessHandle(
            pid: 1234,
            startTime: Date(timeIntervalSince1970: 1000),
            startTimeMicros: 1_000_000_000,
            executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        )
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("tok_csrf"))
        portEnum.portResults[handle] = .success([4000])
        loopClient.probeResults[4000] = .success(true)

        // Step 1: 4 windows: Gemini (15% used, 30% used) + 3p (0% used idle rolling, 0% used idle rolling)
        let jsonIdleRolling = """
        {
          "response": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "buckets": [
                  {
                    "bucketId": "gemini-5h",
                    "window": "5h",
                    "remainingFraction": 0.85,
                    "resetTime": "2026-08-21T18:00:00Z"
                  },
                  {
                    "bucketId": "gemini-weekly",
                    "window": "weekly",
                    "remainingFraction": 0.70,
                    "resetTime": "2026-08-24T00:00:00Z"
                  }
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {
                    "bucketId": "3p-5h",
                    "window": "5h",
                    "remainingFraction": 1.0,
                    "resetTime": "2026-08-21T18:00:00Z"
                  },
                  {
                    "bucketId": "3p-weekly",
                    "window": "weekly",
                    "remainingFraction": 1.0,
                    "resetTime": "2026-08-28T13:00:00Z"
                  }
                ]
              }
            ]
          }
        }
        """.data(using: .utf8)!

        loopClient.quotaResults[4000] = .success(jsonIdleRolling)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: loopClient,
            sleeper: sleeper
        )
        let registry = try ProviderRegistry(readers: [reader], pinned: [.antigravity])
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
        // Step 1: Gemini core + 3p secondary idle rolling
        // -------------------------------------------------------------
        await coordinator.refresh(.antigravity, intent: .userInitiated)
        let states1 = await coordinator.states()
        statusItem.updateUI(states: states1)

        let providers1 = statusItem.popoverProviders()
        XCTAssertEqual(providers1.count, 1)
        let p1 = providers1[0]
        XCTAssertEqual(p1.provider, ProviderID.antigravity)
        XCTAssertEqual(p1.coreWindows.count, 2, "Gemini subscription pool must map to core grid")
        XCTAssertEqual(p1.secondaryPools.count, 1, "3p pool must map to secondary pools")
        let sec1 = p1.secondaryPools[0]
        XCTAssertEqual(sec1.displayName, "Claude / GPT models")
        XCTAssertTrue(sec1.windows.allSatisfy { CoordinatorStatusItem.formatConciseReset(window: $0, now: wallClock.now) == "No usage reported; window rolls while idle" })
        XCTAssertNil(sec1.collapsedBadge, "0% usage has no severity badge")

        // -------------------------------------------------------------
        // Step 2: 3p has usage -> fixedBoundary and a concise fixed reset
        // -------------------------------------------------------------
        wallClock.advance(by: 10) // Antigravity min interval is 5s
        let jsonWithUsage = """
        {
          "response": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "buckets": [
                  {
                    "bucketId": "gemini-5h",
                    "window": "5h",
                    "remainingFraction": 0.85,
                    "resetTime": "2026-08-21T18:00:00Z"
                  },
                  {
                    "bucketId": "gemini-weekly",
                    "window": "weekly",
                    "remainingFraction": 0.70,
                    "resetTime": "2026-08-24T00:00:00Z"
                  }
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {
                    "bucketId": "3p-5h",
                    "window": "5h",
                    "remainingFraction": 0.40,
                    "resetTime": "2026-08-21T18:00:00Z"
                  },
                  {
                    "bucketId": "3p-weekly",
                    "window": "weekly",
                    "remainingFraction": 0.10,
                    "resetTime": "2026-08-24T00:00:00Z"
                  }
                ]
              }
            ]
          }
        }
        """.data(using: .utf8)!

        loopClient.quotaResults[4000] = .success(jsonWithUsage)

        await coordinator.refresh(.antigravity, intent: .userInitiated)
        let states2 = await coordinator.states()
        statusItem.updateUI(states: states2)

        let providers2 = statusItem.popoverProviders()
        let p2 = providers2[0]
        let sec2 = p2.secondaryPools[0]
        XCTAssertTrue(sec2.windows.allSatisfy { CoordinatorStatusItem.formatConciseReset(window: $0, now: wallClock.now)?.hasPrefix("Resets in ") == true })
        XCTAssertEqual(sec2.collapsedBadge, "Low", "90% used (0.10 remaining) must show Low severity badge")

        // -------------------------------------------------------------
        // Step 3: Process terminates -> Antigravity clears lastGood on failure
        // -------------------------------------------------------------
        // 90 s, not 10: under a minute every clock reads "Less than 1m ago", so a header reading the wrong time
        // (`lastCompleted`, or now) would pass. "1m ago" can only come from the step 2 success.
        wallClock.advance(by: 90)
        procEnum.processesResult = .success([]) // No running Antigravity process
        let successAt = try XCTUnwrap(states2[.antigravity]?.lastGood?.readAt)
        let successSource = try XCTUnwrap(states2[.antigravity]?.lastGood?.sourceDisplayName)

        await coordinator.refresh(.antigravity, intent: .userInitiated)
        let states3 = await coordinator.states()
        statusItem.updateUI(states: states3)
        XCTAssertNil(states3[.antigravity]?.lastGood, "Antigravity withdraws its numbers on failure")
        XCTAssertEqual(
            states3[.antigravity]?.lastSuccess,
            ProviderSuccessRecord(at: successAt, sourceDisplayName: successSource),
            "The time and source of the last good read survive the withdrawal"
        )

        let providers3 = statusItem.popoverProviders()
        let p3 = providers3[0]
        XCTAssertNotNil(p3.statusBlock)
        XCTAssertEqual(p3.statusBlock?.title, "Not running")
        // Numbers withdrawn, and because retainsLastGoodOnFailure == false, lastGood is nil
        XCTAssertTrue(p3.coreWindows.isEmpty, "Core windows withdrawn on process exit")
        XCTAssertTrue(p3.secondaryPools.isEmpty, "Secondary pools withdrawn on process exit")
        // Until 7 Oct 2026 this asserted nil, pinning the defect in Mark's Wi-Fi-off screenshots: the numbers are
        // withdrawn, but the time of the last good read is still true.
        XCTAssertEqual(p3.headerAgeText, "Last successful read 1m ago")

        let settings = statusItem.settingsConnection(for: .antigravity, now: wallClock.now)
        XCTAssertEqual(settings.lastSuccessfulSource, successSource)
        XCTAssertEqual(settings.lastSuccessfulRead, "1m ago")

        // The next read starting: no numbers on the card, so "Updated 1m ago" would claim a current reading.
        var refreshing = try XCTUnwrap(states3[.antigravity])
        refreshing.status = .refreshing
        statusItem.updateUI(states: [.antigravity: refreshing])
        XCTAssertEqual(statusItem.popoverProviders()[0].headerAgeText, "Last successful read 1m ago")
    }

    /// The 16 Oct 2026 capture, with the "Gemini 4 Argon" group, goes through the real decoder, the coordinator and the
    /// popover projection. Argon must come out as a weekly-only secondary pool below "Claude / GPT models", with no
    /// invented 5h row, and a reordered payload must not reorder the card.
    @MainActor
    func testArgonPoolReachesPopoverAsWeeklyOnlySecondarySection() async throws {
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_792_104_960)) // 2026-10-15T22:56:00Z
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let procEnum = FakeProcessEnumerator()
        let portEnum = FakeListeningPortEnumerator()
        let loopClient = FakeAntigravityLoopbackClient()

        let handle = ProcessHandle(
            pid: 1234,
            startTime: Date(timeIntervalSince1970: 1000),
            startTimeMicros: 1_000_000_000,
            executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        )
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("tok_csrf"))
        portEnum.portResults[handle] = .success([4000])
        loopClient.probeResults[4000] = .success(true)

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-quota-summary-argon.json")
        let capturedBytes = try Data(contentsOf: fixtureURL)
        loopClient.quotaResults[4000] = .success(capturedBytes)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: loopClient,
            sleeper: sleeper
        )
        let registry = try ProviderRegistry(readers: [reader], pinned: [.antigravity])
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
        // Step 1: the capture's bytes
        // -------------------------------------------------------------
        await coordinator.refresh(.antigravity, intent: .userInitiated)
        let states1 = await coordinator.states()
        statusItem.updateUI(states: states1)

        let providers1 = statusItem.popoverProviders()
        XCTAssertEqual(providers1.count, 1)
        let p1 = try XCTUnwrap(providers1.first)
        XCTAssertEqual(p1.provider, ProviderID.antigravity)
        XCTAssertNil(p1.statusBlock, "A decoded five-window payload must not leave a failure block")
        XCTAssertEqual(p1.secondaryPools.map(\.displayName), ["Claude / GPT models", "Gemini 4 Argon"])

        XCTAssertEqual(p1.coreWindows.count, 2, "Only the two Gemini windows belong to the core grid")
        let coreWindowIDs: [String] = p1.coreWindows.compactMap { row in
            if case .active(let window) = row { return window.id.rawValue }
            return nil
        }
        XCTAssertEqual(coreWindowIDs.sorted(), ["antigravity.gemini-5h", "antigravity.gemini-weekly"], "Both core rows must be .active, with no placeholder")

        let argon1 = try XCTUnwrap(p1.secondaryPools.last)
        XCTAssertEqual(argon1.windows.count, 1, "Argon has one weekly window and no invented 5h row")
        let argonWindow1 = try XCTUnwrap(argon1.windows.first)
        XCTAssertEqual(argonWindow1.period, .weekly)
        XCTAssertEqual(argonWindow1.semantics, .idleRolling)
        XCTAssertEqual(argon1.collapsedTitle, "Gemini 4 Argon · 100% left")

        // -------------------------------------------------------------
        // Step 2: the same payload with its groups reversed
        // -------------------------------------------------------------
        wallClock.advance(by: 10) // Antigravity min interval is 5s
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: capturedBytes) as? [String: Any])
        var response = try XCTUnwrap(root["response"] as? [String: Any])
        let groups = try XCTUnwrap(response["groups"] as? [[String: Any]])
        response["groups"] = Array(groups.reversed())
        root["response"] = response
        loopClient.quotaResults[4000] = .success(try JSONSerialization.data(withJSONObject: root))

        await coordinator.refresh(.antigravity, intent: .userInitiated)
        let states2 = await coordinator.states()
        statusItem.updateUI(states: states2)

        let providers2 = statusItem.popoverProviders()
        XCTAssertEqual(providers2.count, 1)
        let p2 = try XCTUnwrap(providers2.first)
        XCTAssertNil(p2.statusBlock)
        XCTAssertEqual(p2.secondaryPools.map(\.displayName), ["Claude / GPT models", "Gemini 4 Argon"], "Payload group order must not change the card's section order")
    }

    // MARK: - Discovery File Path & Hub Tests

    private var discoveryToken: String { "0f3c2a1e-9b8d-4c7a-8e6f-5d4c3b2a1f0e" }

    private var untouchedQuotaJSON: Data {
        """
        {
          "response": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "buckets": [
                  {
                    "bucketId": "gemini-5h",
                    "window": "5h",
                    "remainingFraction": 0.85,
                    "resetTime": "2026-08-21T18:00:00Z"
                  },
                  {
                    "bucketId": "gemini-weekly",
                    "window": "weekly",
                    "remainingFraction": 0.70,
                    "resetTime": "2026-08-24T00:00:00Z"
                  }
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {
                    "bucketId": "3p-5h",
                    "window": "5h",
                    "remainingFraction": 1.0
                  },
                  {
                    "bucketId": "3p-weekly",
                    "window": "weekly",
                    "remainingFraction": 1.0,
                    "resetTime": "2026-08-28T13:00:00Z"
                  }
                ]
              }
            ]
          }
        }
        """.data(using: .utf8)!
    }

    private func makeTempDiscoveryDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("ag-reader-discovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        return dir
    }

    private func writeDiscoveryFile(
        in dir: URL,
        name: String,
        pid: Int32,
        httpsPort: Int?,
        token: String? = nil,
        mtime: Date
    ) throws {
        var obj: [String: Any] = [
            "pid": Int(pid),
            "csrfToken": token ?? discoveryToken
        ]
        if let httpsPort {
            obj["httpsPort"] = httpsPort
        }
        let data = try JSONSerialization.data(withJSONObject: obj)
        let file = dir.appendingPathComponent(name)
        try data.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
    }

    func testNoArgvTokenReadsRecordPortWithoutProbe() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([57234, 57235, 57253])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .success(sampleValidQuotaJSON)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )
        let reading = try await reader.read()

        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(client.probedPorts, [])
        XCTAssertEqual(client.quotaPorts, [57234])
        XCTAssertEqual(client.refreshedPorts, [])
        XCTAssertEqual(client.quotaTokens.first??.reveal(), discoveryToken)
    }

    func testHubExecutableIsMatched() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57127.json", pid: 4609, httpsPort: 57129, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 4609, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultHubExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([57129])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57129] = .success(sampleValidQuotaJSON)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )
        let reading = try await reader.read()

        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(procEnum.observedExecutablePaths, AntigravityLoopbackSource.defaultExecutablePaths)
        XCTAssertEqual(procEnum.secretFlagCallCount, 0)
        XCTAssertEqual(client.refreshedPorts, [])
    }

    func testOwnedChildAtHubPathIsNotRead() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        let handle = ProcessHandle(pid: 58104, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultHubExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("owned-child-argv-token"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([62036])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[62036] = .success(true)
        client.quotaResults[62036] = .success(sampleValidQuotaJSON)

        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected endpointNotFound")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .endpointNotFound)
        }

        XCTAssertEqual(client.probedPorts, [])
        XCTAssertEqual(client.quotaPorts, [])
        XCTAssertEqual(procEnum.secretFlagCallCount, 0)
        XCTAssertTrue(diagnostics.withLock { $0.contains { $0.contains("no discovery record: noRecordForProcess") } })
    }

    func testRecordPortNotListeningSendsNoRequest() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([57235])

        let client = FakeAntigravityLoopbackClient()
        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected endpointNotFound")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .endpointNotFound)
        }

        XCTAssertEqual(client.probedPorts, [])
        XCTAssertEqual(client.quotaPorts, [])
        XCTAssertTrue(diagnostics.withLock { $0.contains("Antigravity discovery record port not listening") })
    }

    func testRecordButProcessDiedSendsNoRequest() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])
        procEnum.isAliveResults[handle] = .success(false)

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([57234])

        let client = FakeAntigravityLoopbackClient()
        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected endpointNotFound")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .endpointNotFound)
        }

        XCTAssertEqual(client.quotaPorts, [])
        XCTAssertTrue(diagnostics.withLock { $0.contains("Antigravity server exited before quota read") })
    }

    func testPortScanProcessGoneIsExitNotInspectionFailure() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .failure(ProcessInspectionError.processGone)

        let client = FakeAntigravityLoopbackClient()
        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected endpointNotFound")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .endpointNotFound)
        }

        XCTAssertTrue(diagnostics.withLock { $0.contains("Antigravity server exited before quota read") })
    }

    func testNoRecordSkipsHandle() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        let client = FakeAntigravityLoopbackClient()
        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected endpointNotFound")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .endpointNotFound)
        }

        XCTAssertEqual(portEnum.callCount, 0)
        XCTAssertEqual(client.probedPorts, [])
        XCTAssertEqual(client.quotaPorts, [])
        XCTAssertTrue(diagnostics.withLock { $0.contains { $0.hasSuffix("noRecordForProcess") } })
    }

    func testStaleRecordSkipsHandleWithItsOwnReason() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(-1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        let client = FakeAntigravityLoopbackClient()
        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected endpointNotFound")
        } catch let ReadFailure.unavailable(reason) {
            XCTAssertEqual(reason, .endpointNotFound)
        }

        XCTAssertTrue(diagnostics.withLock { $0.contains { $0.hasSuffix("onlyStaleRecords") } })
    }

    func testRejectedFileIsRethrownWhenNoHandleAnswers() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let badFile = dir.appendingPathComponent("hub_1.json")
        try Data("{".utf8).write(to: badFile)
        XCTAssertEqual(chmod(badFile.path, 0o600), 0)

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        let client = FakeAntigravityLoopbackClient()
        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity discovery file rejected: malformed")
        }

        XCTAssertEqual(client.quotaPorts, [])
        XCTAssertTrue(diagnostics.withLock { $0.contains("Antigravity discovery file rejected: malformed") })
    }

    func testRejectedFileDoesNotBlockAnotherServer() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let badFile = dir.appendingPathComponent("hub_1.json")
        try Data("{".utf8).write(to: badFile)
        XCTAssertEqual(chmod(badFile.path, 0o600), 0)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle1 = ProcessHandle(pid: 5010, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let handle2 = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle1, handle2])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle2] = .success([57234])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .success(sampleValidQuotaJSON)

        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )
        let reading = try await reader.read()

        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(client.quotaPorts, [57234])
        XCTAssertTrue(diagnostics.withLock { $0.contains("Antigravity discovery file rejected: malformed") })
    }

    func testLaterTerminalFailureWinsOverEarlierRejection() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let badFile = dir.appendingPathComponent("hub_1.json")
        try Data("{".utf8).write(to: badFile)
        XCTAssertEqual(chmod(badFile.path, 0o600), 0)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))
        try writeDiscoveryFile(in: dir, name: "hub_57236.json", pid: 5012, httpsPort: 57236, mtime: start.addingTimeInterval(1))

        let handle1 = ProcessHandle(pid: 5010, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let handle2 = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let handle3 = ProcessHandle(pid: 5012, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle1, handle2, handle3])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle2] = .success([57234])
        portEnum.portResults[handle3] = .success([57236])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .failure(ReadFailure.transport("Antigravity quota request returned HTTP 500"))
        client.quotaResults[57236] = .success(sampleValidQuotaJSON)

        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected HTTP 500 failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity quota request returned HTTP 500")
        }

        XCTAssertEqual(client.quotaPorts, [57234])
        XCTAssertTrue(diagnostics.withLock { $0.contains("Antigravity discovery file rejected: malformed") })
    }

    func testFirstOfTwoRejectionsIsThrown() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let badFile = dir.appendingPathComponent("hub_1.json")
        try Data("{".utf8).write(to: badFile)
        XCTAssertEqual(chmod(badFile.path, 0o600), 0)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: nil, mtime: start.addingTimeInterval(1))

        let handle1 = ProcessHandle(pid: 5010, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let handle2 = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle1, handle2])

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: FakeListeningPortEnumerator(),
            loopbackClient: FakeAntigravityLoopbackClient(),
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir)
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected first rejection to be thrown")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity discovery file rejected: malformed")
        }
    }

    func testRecordWithoutHTTPSPortIsLoggedAndThrown() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: nil, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: FakeListeningPortEnumerator(),
            loopbackClient: FakeAntigravityLoopbackClient(),
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected noHTTPSPort failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity discovery file rejected: noHTTPSPort")
        }

        XCTAssertTrue(diagnostics.withLock { $0.contains("Antigravity discovery file rejected: noHTTPSPort") })
    }

    func testDuplicateRecordIsRethrownAndDistinct() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_1.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))
        try writeDiscoveryFile(in: dir, name: "ls_1.json", pid: 5011, httpsPort: 57236, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: FakeListeningPortEnumerator(),
            loopbackClient: FakeAntigravityLoopbackClient(),
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir)
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected duplicate conflict failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity discovery records conflict")
        }
    }

    func testRejectedRecordStillLetsOwnedChildAnswer() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let badFile = dir.appendingPathComponent("hub_1.json")
        try Data("{".utf8).write(to: badFile)
        XCTAssertEqual(chmod(badFile.path, 0o600), 0)

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let loopback = AntigravityLoopbackSource(
            processEnumerator: procEnum,
            portEnumerator: FakeListeningPortEnumerator(),
            loopbackClient: FakeAntigravityLoopbackClient(),
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )
        let expectedReading = try AntigravityQuotaDecoder.decode(sampleValidQuotaJSON)
        let childSource = FakeAntigravitySource(sourceID: "antigravity.agy.quota-summary", sourceDisplayName: "Agy", result: .success(expectedReading))

        let reader = AntigravityUsageReader(sources: [loopback, childSource])
        let reading = try await reader.read()

        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(childSource.readCount, 1)
        XCTAssertTrue(diagnostics.withLock { $0.contains("Antigravity discovery file rejected: malformed") })
    }

    func testArgvTokenPresentNeverReadsDiscoveryFiles() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let badFile = dir.appendingPathComponent("hub_1.json")
        try Data("{".utf8).write(to: badFile)
        XCTAssertEqual(chmod(badFile.path, 0o600), 0)

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])
        procEnum.secretFlags[handle] = .success(SecretString("argv-csrf-token"))

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([50001])

        let client = FakeAntigravityLoopbackClient()
        client.probeResults[50001] = .success(true)
        client.quotaResults[50001] = .success(sampleValidQuotaJSON)

        let hookStages = OSAllocatedUnfairLock<[AntigravityDiscoveryFileReader.Stage]>(initialState: [])
        let discoveryReader = AntigravityDiscoveryFileReader(directory: dir, expectedOwner: geteuid()) { stage in
            hookStages.withLock { $0.append(stage) }
        }

        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: discoveryReader,
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )
        let reading = try await reader.read()

        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(client.probedPorts.count, 1)
        XCTAssertFalse(hookStages.withLock { $0.contains(.directoryOpened) })
        XCTAssertFalse(diagnostics.withLock { $0.contains { $0.contains("discovery") } })
    }

    func testBothServersRunningReadsLowestPIDOnly() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))
        try writeDiscoveryFile(in: dir, name: "hub_57127.json", pid: 4609, httpsPort: 57129, mtime: start.addingTimeInterval(1))

        let lsHandle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let hubHandle = ProcessHandle(pid: 4609, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultHubExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([lsHandle, hubHandle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[lsHandle] = .success([57234])
        portEnum.portResults[hubHandle] = .success([57129])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .success(sampleValidQuotaJSON)
        client.quotaResults[57129] = .success(sampleValidQuotaJSON)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )
        let reading = try await reader.read()

        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(client.quotaPorts, [57129])
        XCTAssertEqual(client.refreshedPorts, [])
    }

    func testNineHandlesAcrossBothPathsFails() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let lsHandles = (1...5).map { i in
            ProcessHandle(pid: Int32(100 + i), startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        }
        let hubHandles = (1...4).map { i in
            ProcessHandle(pid: Int32(200 + i), startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultHubExecutablePath)
        }
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success(lsHandles + hubHandles)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: FakeListeningPortEnumerator(),
            loopbackClient: FakeAntigravityLoopbackClient()
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected transport error for 9 handles")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity process inspection failed")
        }
    }

    func testContradictionSurvivesAnotherServer() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5020, httpsPort: 57234, mtime: start.addingTimeInterval(1))
        try writeDiscoveryFile(in: dir, name: "hub_57127.json", pid: 5010, httpsPort: 57129, mtime: start.addingTimeInterval(1))

        let handleA = ProcessHandle(pid: 5020, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let handleB = ProcessHandle(pid: 5010, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultHubExecutablePath)
        let procEnum = FakeProcessEnumerator()
        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handleA] = .success([57234])
        portEnum.portResults[handleB] = .success([57129])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .success(untouchedQuotaJSON)
        client.quotaResults[57129] = .success(sampleValidQuotaJSON)
        client.refreshResults[57234] = .success(Data("{".utf8))

        let clock = TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: clock
        )

        // Read 1: A's cache has an untouched window and forced answer is invalid -> A holds contradiction.
        procEnum.processesResult = .success([handleA])
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected invalidPayload")
        } catch ReadFailure.invalidPayload {
        }

        // Read 2: B answers with a fully dated cache (older process list with B only).
        procEnum.processesResult = .success([handleB])
        _ = try await reader.read(intent: .scheduled)

        // Read 3: A again, scheduled, cache unchanged -> must force (not return A's cached 0%).
        procEnum.processesResult = .success([handleA])
        client.refreshResults[57234] = .success(sampleValidQuotaJSON)
        let reading3 = try await reader.read(intent: .scheduled)

        XCTAssertEqual(client.refreshedPorts, [57234, 57234])
        XCTAssertTrue(reading3.windows.allSatisfy { $0.resetsAt != nil })
    }

    func testNewGenerationDoesNotInheritRejection() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5020, httpsPort: 57234, mtime: t2.addingTimeInterval(1))

        let gen1 = ProcessHandle(pid: 5020, startTime: t1, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let gen2 = ProcessHandle(pid: 5020, startTime: t2, startTimeMicros: 1_100_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[gen1] = .success([57234])
        portEnum.portResults[gen2] = .success([57234])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .success(untouchedQuotaJSON)
        client.refreshResults[57234] = .success(Data("{".utf8))

        let clock = TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: clock
        )

        procEnum.processesResult = .success([gen1])
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected invalidPayload")
        } catch ReadFailure.invalidPayload {
        }

        procEnum.processesResult = .success([gen2])
        let reading2 = try await reader.read(intent: .scheduled)

        XCTAssertEqual(client.refreshedPorts, [57234])
        XCTAssertTrue(reading2.windows.contains { $0.resetsAt == nil })
    }

    func testForcedReadRevalidatesServer() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResultSequence = [.success([57234]), .success([])]

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .success(sampleValidQuotaJSON)
        client.refreshResults[57234] = .success(sampleValidQuotaJSON)

        let loopback = AntigravityLoopbackSource(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )
        let spy = RecordingAntigravitySourceSpy(wrapping: loopback)
        let fallbackReading = try AntigravityQuotaDecoder.decode(sampleValidQuotaJSON)
        let childSpy = FakeAntigravitySource(sourceID: "antigravity.agy.quota-summary", sourceDisplayName: "Agy", result: .success(fallbackReading))

        let reader = AntigravityUsageReader(sources: [spy, childSpy])
        _ = try await reader.read(intent: .userInitiated)

        XCTAssertEqual(spy.recordedError as? ReadFailure, .transport("Antigravity server changed before forced read"))
        XCTAssertEqual(client.quotaPorts, [57234])
        XCTAssertEqual(client.refreshedPorts, [])
        XCTAssertEqual(childSpy.readCount, 1)
    }

    func testForcedRevalidationPassesThenForces() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([57234])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .success(untouchedQuotaJSON)
        client.refreshResults[57234] = .success(sampleValidQuotaJSON)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )
        let reading = try await reader.read(intent: .userInitiated)

        XCTAssertEqual(portEnum.callCount, 2)
        XCTAssertEqual(procEnum.isAliveCallCount, 2)
        XCTAssertEqual(client.refreshedPorts, [57234])
        XCTAssertTrue(reading.windows.allSatisfy { $0.resetsAt != nil })
    }

    func testForcedRevalidationInspectionErrorIsDistinct() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResultSequence = [.success([57234]), .failure(ProcessInspectionError.enumerationFailed("libproc failed"))]

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .success(sampleValidQuotaJSON)
        client.refreshResults[57234] = .success(sampleValidQuotaJSON)

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )

        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected inspection failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity process inspection failed")
        }

        XCTAssertEqual(client.refreshedPorts, [])
    }

    func testForcedRevalidationCancellationShortCircuits() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResultSequence = [.success([57234]), .failure(CancellationError())]

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .success(sampleValidQuotaJSON)
        client.refreshResults[57234] = .success(sampleValidQuotaJSON)

        let loopback = AntigravityLoopbackSource(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )
        let fallbackReading = try AntigravityQuotaDecoder.decode(sampleValidQuotaJSON)
        let childSpy = FakeAntigravitySource(sourceID: "antigravity.agy.quota-summary", sourceDisplayName: "Agy", result: .success(fallbackReading))

        let reader = AntigravityUsageReader(sources: [loopback, childSpy])
        do {
            _ = try await reader.read(intent: .userInitiated)
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
        }

        XCTAssertEqual(childSpy.readCount, 0)
    }

    func testRecordTokenNeverInErrorMessages() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let sentinel = "deadbeef-0000-4000-8000-00000000cafe"
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, token: sentinel, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])

        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([57234])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResults[57234] = .failure(ReadFailure.transport("Antigravity quota request returned HTTP 500"))

        let diagnostics = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            onDiagnostic: { msg in diagnostics.withLock { $0.append(msg) } }
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected HTTP 500 error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity quota request returned HTTP 500")
            XCTAssertFalse(msg.contains(sentinel))
        }

        XCTAssertEqual(client.quotaTokens.map { $0?.reveal() }, [sentinel])
        for msg in diagnostics.withLock({ $0 }) {
            XCTAssertFalse(msg.contains(sentinel))
        }
    }

    func testOlderReadCannotClearNewerRejection() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])
        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([57234])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResultSequence[57234] = [
            .success(sampleValidQuotaJSON),
            .success(untouchedQuotaJSON),
            .success(untouchedQuotaJSON)
        ]
        client.refreshResults[57234] = .success(Data("{".utf8))

        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        client.onQuota = { _ in
            enteredCont.yield()
            for await _ in releaseStream { break }
        }

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )

        let taskA = Task {
            defer { enteredCont.finish() }
            return try await reader.read(intent: .scheduled)
        }
        let entered = await waitForHookEntry(enteredStream)
        client.onQuota = nil
        guard entered else {
            releaseCont.yield()
            releaseCont.finish()
            taskA.cancel()
            _ = try? await taskA.value
            return
        }

        do {
            do {
                _ = try await reader.read(intent: .userInitiated)
                XCTFail("Expected invalidPayload")
            } catch ReadFailure.invalidPayload {
            }
        } catch {
            releaseCont.yield()
            releaseCont.finish()
            _ = try? await taskA.value
            throw error
        }

        releaseCont.yield()
        releaseCont.finish()
        _ = try await taskA.value

        client.refreshResults[57234] = .success(sampleValidQuotaJSON)
        _ = try await reader.read(intent: .scheduled)
        XCTAssertEqual(client.refreshedPorts.count, 2)
    }

    func testOlderRejectionCannotOverwriteNewerClear() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])
        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([57234])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResultSequence[57234] = [
            .success(untouchedQuotaJSON),
            .success(sampleValidQuotaJSON),
            .success(untouchedQuotaJSON)
        ]
        client.refreshResults[57234] = .success(Data("{".utf8))

        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        client.onRefresh = { _ in
            enteredCont.yield()
            for await _ in releaseStream { break }
        }

        let reader = makeReader(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )

        let taskA = Task {
            defer { enteredCont.finish() }
            return try await reader.read(intent: .userInitiated)
        }
        let entered = await waitForHookEntry(enteredStream)
        client.onRefresh = nil
        guard entered else {
            releaseCont.yield()
            releaseCont.finish()
            taskA.cancel()
            _ = try? await taskA.value
            return
        }

        do {
            _ = try await reader.read(intent: .scheduled)
        } catch {
            releaseCont.yield()
            releaseCont.finish()
            _ = try? await taskA.value
            throw error
        }

        releaseCont.yield()
        releaseCont.finish()
        do {
            _ = try await taskA.value
            XCTFail("Expected invalidPayload")
        } catch ReadFailure.invalidPayload {
        }

        let readingC = try await reader.read(intent: .scheduled)
        XCTAssertEqual(client.refreshedPorts.count, 1)
        XCTAssertTrue(readingC.windows.contains { $0.resetsAt == nil })
    }

    func testReplayedRejectionDoesNotRewriteState() async throws {
        let dir = try makeTempDiscoveryDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try writeDiscoveryFile(in: dir, name: "hub_57235.json", pid: 5011, httpsPort: 57234, mtime: start.addingTimeInterval(1))

        let handle = ProcessHandle(pid: 5011, startTime: start, startTimeMicros: 1_000_000_000, executablePath: AntigravityLoopbackSource.defaultExecutablePath)
        let procEnum = FakeProcessEnumerator()
        procEnum.processesResult = .success([handle])
        let portEnum = FakeListeningPortEnumerator()
        portEnum.portResults[handle] = .success([57234])

        let client = FakeAntigravityLoopbackClient()
        client.quotaResultSequence[57234] = [
            .success(untouchedQuotaJSON),
            .success(sampleValidQuotaJSON),
            .success(untouchedQuotaJSON),
            .success(untouchedQuotaJSON)
        ]
        client.refreshResults[57234] = .success(Data("{".utf8))

        let source = makeLoopbackSource(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: dir),
            wallClock: TestWallClock(ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!)
        )

        // 1. Read 1 (.userInitiated): untouched copy, forced answer "{". Fails and records rejection.
        do {
            _ = try await source.read(intent: .userInitiated, startedAt: ContinuousClock.now)
            XCTFail("Expected AntigravityForcedRefreshFailure(.invalidPayload)")
        } catch let forced as AntigravityForcedRefreshFailure {
            guard case .invalidPayload = forced.failure else {
                XCTFail("Expected invalidPayload, got \(forced.failure)")
                return
            }
        }
        XCTAssertEqual(client.refreshedPorts.count, 1)

        // 2. Read 2 (.scheduled): fully dated copy, held in onQuota.
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        client.onQuota = { _ in
            enteredCont.yield()
            for await _ in releaseStream { break }
        }
        let read2 = Task {
            defer { enteredCont.finish() }
            return try await source.read(intent: .scheduled, startedAt: ContinuousClock.now)
        }
        let read2Entered = await waitForHookEntry(enteredStream)
        client.onQuota = nil
        guard read2Entered else {
            releaseCont.yield()
            releaseCont.finish()
            read2.cancel()
            _ = try? await read2.value
            return
        }

        // 3. Read 3 (.userInitiated with expired startedAt): untouched copy; replays held rejection without forcing.
        do {
            do {
                _ = try await source.read(intent: .userInitiated, startedAt: ContinuousClock.now - .seconds(11))
                XCTFail("Expected AntigravityForcedRefreshFailure(.invalidPayload)")
            } catch let forced as AntigravityForcedRefreshFailure {
                guard case .invalidPayload = forced.failure else {
                    XCTFail("Expected invalidPayload, got \(forced.failure)")
                    throw forced
                }
            }
        } catch {
            releaseCont.yield()
            releaseCont.finish()
            _ = try? await read2.value
            throw error
        }
        XCTAssertEqual(client.refreshedPorts.count, 1)

        // 4. Release read 2: returns dated reading and clears the rejection.
        releaseCont.yield()
        releaseCont.finish()
        let reading2 = try await read2.value
        XCTAssertFalse(reading2.windows.contains { $0.resetsAt == nil })

        // 5. Read 4 (.scheduled): untouched copy; no forced call expected.
        client.refreshResults[57234] = .success(sampleValidQuotaJSON)
        let reading4 = try await source.read(intent: .scheduled, startedAt: ContinuousClock.now)
        XCTAssertTrue(reading4.windows.contains { $0.resetsAt == nil })
        XCTAssertEqual(client.refreshedPorts.count, 1)
    }

    private func waitForHookEntry(
        _ enteredStream: AsyncStream<Void>,
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in enteredStream {
                    return true
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let entered = await group.next() ?? false
            group.cancelAll()
            if !entered {
                XCTFail("read A never reached its hook", file: file, line: line)
            }
            return entered
        }
    }
}

private final class RecordingAntigravitySourceSpy: AntigravitySource {
    private let wrapped: any AntigravitySource
    private let errorLock = OSAllocatedUnfairLock<Error?>(initialState: nil)

    var sourceID: SourceID { wrapped.sourceID }
    var sourceDisplayName: String { wrapped.sourceDisplayName }
    var recordedError: Error? { errorLock.withLock { $0 } }

    init(wrapping wrapped: any AntigravitySource) {
        self.wrapped = wrapped
    }

    func read(intent: Intent) async throws -> ProviderReading {
        try await read(intent: intent, startedAt: ContinuousClock.now)
    }

    func read(intent: Intent, startedAt: ContinuousClock.Instant) async throws -> ProviderReading {
        do {
            return try await wrapped.read(intent: intent, startedAt: startedAt)
        } catch {
            errorLock.withLock { $0 = error }
            throw error
        }
    }
}

final class FakeAntigravitySource: AntigravitySource, @unchecked Sendable {
    let sourceID: SourceID
    let sourceDisplayName: String
    var result: Result<ProviderReading, Error>
    private(set) var readCount = 0

    init(sourceID: String, sourceDisplayName: String, result: Result<ProviderReading, Error>) {
        self.sourceID = try! SourceID(validating: sourceID)
        self.sourceDisplayName = sourceDisplayName
        self.result = result
    }

    func read(intent: Intent) async throws -> ProviderReading {
        readCount += 1
        return try result.get()
    }
}
