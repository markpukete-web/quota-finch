import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isSignaled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func signal() {
        lock.lock()
        isSignaled = true
        let toResume = continuations
        continuations.removeAll()
        lock.unlock()
        for cont in toResume {
            cont.resume()
        }
    }

    func wait() async {
        let alreadySignaled: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return isSignaled
        }()
        if alreadySignaled { return }

        await withCheckedContinuation { cont in
            lock.lock()
            if isSignaled {
                lock.unlock()
                cont.resume()
            } else {
                continuations.append(cont)
                lock.unlock()
            }
        }
    }
}

final class RecordingAntigravityLoopbackClient: AntigravityLoopbackClient, @unchecked Sendable {
    struct RecordedCall: Equatable, Sendable {
        let port: Int
        let forced: Bool
    }

    private let lock = NSLock()
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
    private var _calls: [RecordedCall] = []
    private var cachedQueue: [Result<Data, Error>] = []
    private var forcedQueue: [Result<Data, Error>] = []
    private var _defaultCachedData: Data = Data()
    private var _defaultForcedData: Data = Data()
    private var _probeResult: Bool = true
    private var onForcedSuspended: (@Sendable () -> Void)?
    private var forcedContinuation: CheckedContinuation<Result<Data, Error>, Never>?

    var defaultCachedData: Data {
        get { withLock { _defaultCachedData } }
        set { withLock { _defaultCachedData = newValue } }
    }

    var defaultForcedData: Data {
        get { withLock { _defaultForcedData } }
        set { withLock { _defaultForcedData = newValue } }
    }

    /// The protocol lets a forced request return no body. The production HTTP client never does.
    private var _forcedReturnsNil = false
    var forcedReturnsNil: Bool {
        get { withLock { _forcedReturnsNil } }
        set { withLock { _forcedReturnsNil = newValue } }
    }

    var probeResult: Bool {
        get { withLock { _probeResult } }
        set { withLock { _probeResult = newValue } }
    }

    var calls: [RecordedCall] {
        withLock { _calls }
    }

    func recordCall(port: Int, forced: Bool) {
        withLock { _calls.append(RecordedCall(port: port, forced: forced)) }
    }

    func enqueueCached(result: Result<Data, Error>) {
        withLock { cachedQueue.append(result) }
    }

    func enqueueForced(result: Result<Data, Error>) {
        withLock { forcedQueue.append(result) }
    }

    func setForcedSuspension(onSuspended: @escaping @Sendable () -> Void) {
        withLock { onForcedSuspended = onSuspended }
    }

    func resumeForced(with result: Result<Data, Error>) {
        let continuation = withLock { () -> CheckedContinuation<Result<Data, Error>, Never>? in
            let cont = self.forcedContinuation
            self.forcedContinuation = nil
            return cont
        }
        continuation?.resume(returning: result)
    }

    func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool {
        return withLock { _probeResult }
    }

    func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
        try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil, onHTTPStatus: nil)
    }

    func retrieveUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?,
        onNetworkErrorCode: (@Sendable (Int) -> Void)?
    ) async throws -> Data {
        try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: onNetworkErrorCode, onHTTPStatus: nil)
    }

    func retrieveUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?,
        onNetworkErrorCode: (@Sendable (Int) -> Void)?,
        onHTTPStatus: (@Sendable (Int) -> Void)?
    ) async throws -> Data {
        recordCall(port: port, forced: false)
        let next = withLock { cachedQueue.isEmpty ? nil : cachedQueue.removeFirst() }

        if let next {
            switch next {
            case .success(let data):
                return data
            case .failure(let error):
                throw error
            }
        }
        return withLock { _defaultCachedData }
    }

    func refreshUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data? {
        recordCall(port: port, forced: true)

        let suspendedHook = withLock { onForcedSuspended }
        if let suspendedHook {
            let result = await withCheckedContinuation { cont in
                withLock {
                    self.forcedContinuation = cont
                }
                suspendedHook()
            }
            switch result {
            case .success(let data):
                return data
            case .failure(let error):
                throw error
            }
        }

        let next = withLock { forcedQueue.isEmpty ? nil : forcedQueue.removeFirst() }

        if let next {
            switch next {
            case .success(let data):
                return data
            case .failure(let error):
                throw error
            }
        }
        return withLock { _forcedReturnsNil ? nil : _defaultForcedData }
    }
}

final class RecordingAntigravitySource: AntigravitySource, @unchecked Sendable {
    let sourceID: SourceID
    let sourceDisplayName: String
    private let lock = NSLock()
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
    private var _recordedStartedAt: [ContinuousClock.Instant] = []
    let shouldFail: Bool

    var recordedStartedAt: [ContinuousClock.Instant] {
        withLock { _recordedStartedAt }
    }

    init(id: String, name: String, shouldFail: Bool = false) {
        self.sourceID = try! SourceID(validating: id)
        self.sourceDisplayName = name
        self.shouldFail = shouldFail
    }

    func read(intent: Intent) async throws -> ProviderReading {
        fatalError("Should call read(intent:startedAt:)")
    }

    func read(intent: Intent, startedAt: ContinuousClock.Instant) async throws -> ProviderReading {
        withLock { _recordedStartedAt.append(startedAt) }

        if shouldFail {
            // Sleep slightly to guarantee clock advances if re-read inside loop
            try await Task.sleep(nanoseconds: 5_000_000)
            throw ReadFailure.unavailable(.providerNotRunning)
        }
        return ProviderReading(
            windows: [],
            pools: [],
            respondingSource: RespondingSource(id: sourceID, displayName: sourceDisplayName)
        )
    }
}

final class DiagnosticCollector: @unchecked Sendable {
    private let lock = NSLock()
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
    private var _lines: [String] = []

    var lines: [String] {
        withLock { _lines }
    }

    func record(_ line: String) {
        withLock { _lines.append(line) }
    }
}

final class TestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { self._value = value }
    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
    func mutate(_ transform: (inout T) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        transform(&_value)
    }
}

final class AntigravityForceRefreshTests: XCTestCase {
    private var tempDir: URL!
    private var binaryURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-fr-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        binaryURL = tempDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho ok\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    /// A reset of nil leaves the bucket's `resetTime` key out, as Antigravity does for an untouched bucket.
    private func makeQuotaJSON(
        gemini5hRemaining: Double = 0.9,
        gemini5hReset: Date? = Date().addingTimeInterval(3600),
        geminiWeeklyRemaining: Double = 0.95,
        geminiWeeklyReset: Date? = Date().addingTimeInterval(86400),
        threeP5hRemaining: Double = 1.0,
        threeP5hReset: Date? = Date().addingTimeInterval(3600),
        threePWeeklyRemaining: Double = 1.0,
        threePWeeklyReset: Date? = Date().addingTimeInterval(86400)
    ) -> Data {
        let formatter = ISO8601DateFormatter()
        func resetPart(_ reset: Date?) -> String {
            reset.map { ",\n                    \"resetTime\": \"\(formatter.string(from: $0))\"" } ?? ""
        }
        let g5hResetStr = resetPart(gemini5hReset)
        let gWResetStr = resetPart(geminiWeeklyReset)
        let t5hResetStr = resetPart(threeP5hReset)
        let tWResetStr = resetPart(threePWeeklyReset)
        let json = """
        {
          "response": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "buckets": [
                  {
                    "bucketId": "gemini-5h",
                    "displayName": "Five Hour Limit",
                    "window": "5h",
                    "remainingFraction": \(gemini5hRemaining)\(g5hResetStr)
                  },
                  {
                    "bucketId": "gemini-weekly",
                    "displayName": "Weekly Limit",
                    "window": "weekly",
                    "remainingFraction": \(geminiWeeklyRemaining)\(gWResetStr)
                  }
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {
                    "bucketId": "3p-5h",
                    "displayName": "Five Hour Limit",
                    "window": "5h",
                    "remainingFraction": \(threeP5hRemaining)\(t5hResetStr)
                  },
                  {
                    "bucketId": "3p-weekly",
                    "displayName": "Weekly Limit",
                    "window": "weekly",
                    "remainingFraction": \(threePWeeklyRemaining)\(tWResetStr)
                  }
                ]
              }
            ]
          }
        }
        """
        return json.data(using: .utf8)!
    }

    private final class ForceRefreshFakeProcessEnumerator: ProcessEnumerator, Sendable {
        let matchingProcesses: [ProcessHandle]
        let csrfToken: SecretString?

        init(matchingProcesses: [ProcessHandle] = [], csrfToken: SecretString? = SecretString("test-csrf")) {
            self.matchingProcesses = matchingProcesses
            self.csrfToken = csrfToken
        }

        func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
            return matchingProcesses
        }

        func isAlive(_ process: ProcessHandle) throws -> Bool {
            return true
        }

        func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? {
            return csrfToken
        }
    }

    private func makeLoopbackSetup(
        client: RecordingAntigravityLoopbackClient,
        wallClock: any WallClock = TestWallClock(Date()),
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) -> AntigravityLoopbackSource {
        let handle = ProcessHandle(pid: 1234, startTime: Date(), startTimeMicros: 1000, executablePath: "/bin/sh")
        let procEnum = ForceRefreshFakeProcessEnumerator(matchingProcesses: [handle])

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("force-refresh-empty-\(UUID().uuidString)")
        return AntigravityLoopbackSource(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: emptyDir),
            executablePaths: ["/bin/sh"],
            wallClock: wallClock,
            onDiagnostic: onDiagnostic
        )
    }

    private struct SupervisorHarness {
        let supervisor: AgyChildSupervisor
        let launcher: FakeProcessLauncher
        let signals: SignalCollector
        let store: FakeChildOwnershipStore
    }

    /// The child is fake, so the signal sender records and never calls `kill`: PID 9999 could be a real process, and
    /// since 4 Oct a forced failure ends the warm child (Codex plan review F1, plan
    /// 2026-10-04-antigravity-wake-held-copy.md). SIGTERM marks the fake child dead, so cleanup returns at its first
    /// liveness check even on a frozen clock; each launch marks it alive again.
    private func makeSupervisorHarness(
        client: RecordingAntigravityLoopbackClient,
        wallClock: any WallClock = TestWallClock(Date()),
        sleeper: any Sleeper = SystemSleeper(),
        ports: [Int] = [50001],
        onPortDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) -> SupervisorHarness {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true
        launcher.onLaunch = { procEnum.aliveMap[handle] = true }

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = ports

        let signals = SignalCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            wallClock: wallClock,
            sleeper: sleeper,
            readinessTimeout: 2.0,
            signalSender: { pid, signal in
                signals.record(pid: pid, signal: signal)
                if signal == SIGTERM {
                    procEnum.aliveMap[handle] = false
                }
                return 0
            },
            onPortDiagnostic: onPortDiagnostic
        )
        return SupervisorHarness(supervisor: supervisor, launcher: launcher, signals: signals, store: store)
    }

    // MARK: - Test 1: Request boundary

    func test1_RequestBoundary_MakeRequestWithCachedBodyIsByteIdenticalToFixedRequestBodyData() throws {
        let req = try AntigravityLoopbackHTTPClient.makeRequest(
            scheme: .https,
            port: 50001,
            path: "/test",
            csrfToken: nil,
            body: AntigravityLoopbackHTTPClient.fixedRequestBodyData
        )
        XCTAssertEqual(req.httpBody, AntigravityLoopbackHTTPClient.fixedRequestBodyData)
    }

    func test1_RequestBoundary_MakeRequestWithForcedBodyHasForceRefreshTrue() throws {
        let req = try AntigravityLoopbackHTTPClient.makeRequest(
            scheme: .https,
            port: 50001,
            path: "/test",
            csrfToken: nil,
            body: AntigravityLoopbackHTTPClient.forcedRequestBodyData
        )
        guard let body = req.httpBody else {
            XCTFail("Missing httpBody")
            return
        }
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(json["forceRefresh"] as? Bool, true)
        XCTAssertEqual(json["ideName"] as? String, "antigravity")
        XCTAssertEqual(json["extensionName"] as? String, "antigravity")
        XCTAssertEqual(json["locale"] as? String, "en")
        XCTAssertEqual(json["ideVersion"] as? String, "unknown")
    }

    func test1_RequestBoundary_ExistentialDispatchHandsCachedBytesToCachedOverloadsAndForcedBytesToRefresh() async throws {
        let validJSON = makeQuotaJSON()
        let capturedBodies = TestBox<[Data]>([])
        let rawClient = AntigravityLoopbackHTTPClient(postExecutor: { port, path, csrfToken, body, onNetworkErrorCode in
            capturedBodies.mutate { $0.append(body) }
            return (status: 200, contentType: "application/json", data: validJSON)
        })
        let client: any AntigravityLoopbackClient = rawClient

        // Cached overload 1
        _ = try await client.retrieveUserQuotaSummary(port: 50001, csrfToken: nil)
        XCTAssertEqual(capturedBodies.value.count, 1)
        XCTAssertEqual(capturedBodies.value[0], AntigravityLoopbackHTTPClient.fixedRequestBodyData)

        // Cached overload 2 (probe)
        _ = try await client.probeGetUnleashData(port: 50001, csrfToken: nil)
        XCTAssertEqual(capturedBodies.value.count, 2)
        XCTAssertEqual(capturedBodies.value[1], AntigravityLoopbackHTTPClient.fixedRequestBodyData)

        // Forced overload
        let forcedData = try await client.refreshUserQuotaSummary(port: 50001, csrfToken: nil)
        XCTAssertNotNil(forcedData)
        XCTAssertEqual(capturedBodies.value.count, 3)
        if capturedBodies.value.count > 2 {
            XCTAssertEqual(capturedBodies.value[2], AntigravityLoopbackHTTPClient.forcedRequestBodyData)
        }
    }

    private func assertUsed(_ reading: ProviderReading, id: String = "antigravity.gemini-5h", expected: Double, file: StaticString = #file, line: UInt = #line) {
        guard let window = reading.windows.first(where: { $0.id.rawValue == id }) else {
            XCTFail("Missing window \(id)", file: file, line: line)
            return
        }
        XCTAssertEqual(window.used.used, expected, accuracy: 0.001, file: file, line: line)
    }

    // MARK: - Test 2: Decision rule at each call site

    func test2_Decision_LoopbackSource_ScheduledFutureReset_OneCachedCall() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hReset: fixedDate.addingTimeInterval(3600))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.1)

        let source = makeLoopbackSetup(client: client, wallClock: clock)
        let reading = try await source.read(intent: .scheduled)

        XCTAssertEqual(client.calls, [RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false)])
        assertUsed(reading, expected: 10.0)
    }

    func test2_Decision_LoopbackSource_UserInitiated_CachedThenForcedReturnsForcedValues() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(3600))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.5, gemini5hReset: fixedDate.addingTimeInterval(3600))

        let source = makeLoopbackSetup(client: client, wallClock: clock)
        let reading = try await source.read(intent: .userInitiated)

        XCTAssertEqual(client.calls, [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        assertUsed(reading, expected: 50.0)
    }

    func test2_Decision_LoopbackSource_Wake_CachedThenForcedReturnsForcedValues() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(3600))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.4, gemini5hReset: fixedDate.addingTimeInterval(3600))

        let source = makeLoopbackSetup(client: client, wallClock: clock)
        let reading = try await source.read(intent: .wake)

        XCTAssertEqual(client.calls, [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        assertUsed(reading, expected: 60.0)
    }

    func test2_Decision_LoopbackSource_ScheduledPassedReset_Forced() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        // Window expired at fixedDate - 1s
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(-1))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.3, gemini5hReset: fixedDate.addingTimeInterval(3600))

        let source = makeLoopbackSetup(client: client, wallClock: clock)
        let reading = try await source.read(intent: .scheduled)

        XCTAssertEqual(client.calls, [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        assertUsed(reading, expected: 70.0)
    }

    func test2_Decision_WarmRead_ScheduledFutureReset_OneCachedCall() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hReset: fixedDate.addingTimeInterval(3600))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.2)

        let supervisor = makeSupervisorHarness(client: client, wallClock: clock).supervisor
        // Cold read
        _ = try await supervisor.read(intent: .scheduled)

        // Warm read
        let reading = try await supervisor.read(intent: .scheduled)
        XCTAssertEqual(client.calls.filter { $0.port == 50001 }.suffix(1), [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false)
        ])
        assertUsed(reading, expected: 10.0)
    }

    func test2_Decision_WarmRead_UserInitiated_CachedThenForcedReturnsForcedValues() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(3600))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.5, gemini5hReset: fixedDate.addingTimeInterval(3600))

        let supervisor = makeSupervisorHarness(client: client, wallClock: clock).supervisor
        _ = try await supervisor.read(intent: .scheduled) // Cold read

        let reading = try await supervisor.read(intent: .userInitiated)
        XCTAssertEqual(client.calls.suffix(2), [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        assertUsed(reading, expected: 50.0)
    }

    func test2_Decision_WarmRead_Wake_CachedThenForcedReturnsForcedValues() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(3600))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.4, gemini5hReset: fixedDate.addingTimeInterval(3600))

        let supervisor = makeSupervisorHarness(client: client, wallClock: clock).supervisor
        _ = try await supervisor.read(intent: .scheduled) // Cold read

        let reading = try await supervisor.read(intent: .wake)
        XCTAssertEqual(client.calls.suffix(2), [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        assertUsed(reading, expected: 60.0)
    }

    func test2_Decision_WarmRead_ScheduledPassedReset_Forced() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(-1))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.3, gemini5hReset: fixedDate.addingTimeInterval(3600))

        let supervisor = makeSupervisorHarness(client: client, wallClock: clock).supervisor
        _ = try await supervisor.read(intent: .scheduled) // Cold read

        let reading = try await supervisor.read(intent: .scheduled)
        XCTAssertEqual(client.calls.suffix(2), [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        assertUsed(reading, expected: 70.0)
    }

    func test2_Decision_ReadinessProbe_ScheduledFutureReset_OneCachedCall() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hReset: fixedDate.addingTimeInterval(3600))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.2)

        let supervisor = makeSupervisorHarness(client: client, wallClock: clock).supervisor
        let reading = try await supervisor.read(intent: .scheduled)

        XCTAssertEqual(client.calls, [RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false)])
        assertUsed(reading, expected: 10.0)
    }

    func test2_Decision_ReadinessProbe_UserInitiated_CachedThenForcedReturnsForcedValues() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(3600))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.5, gemini5hReset: fixedDate.addingTimeInterval(3600))

        let supervisor = makeSupervisorHarness(client: client, wallClock: clock).supervisor
        let reading = try await supervisor.read(intent: .userInitiated)

        XCTAssertEqual(client.calls, [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        assertUsed(reading, expected: 50.0)
    }

    func test2_Decision_ReadinessProbe_Wake_CachedThenForcedReturnsForcedValues() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(3600))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.4, gemini5hReset: fixedDate.addingTimeInterval(3600))

        let supervisor = makeSupervisorHarness(client: client, wallClock: clock).supervisor
        let reading = try await supervisor.read(intent: .wake)

        XCTAssertEqual(client.calls, [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        assertUsed(reading, expected: 60.0)
    }

    func test2_Decision_ReadinessProbe_ScheduledPassedReset_Forced() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(-1))
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.3, gemini5hReset: fixedDate.addingTimeInterval(3600))

        let supervisor = makeSupervisorHarness(client: client, wallClock: clock).supervisor
        let reading = try await supervisor.read(intent: .scheduled)

        XCTAssertEqual(client.calls, [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        assertUsed(reading, expected: 70.0)
    }

    // MARK: - Test 3: Forced failure ends the read (4 Oct 2026, plan 2026-10-04-antigravity-wake-held-copy.md)

    /// Runs `read`, which must throw `AntigravityForcedRefreshFailure`, and returns the failure it carries.
    private func forcedFailure(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ read: () async throws -> ProviderReading
    ) async -> ReadFailure? {
        do {
            _ = try await read()
            XCTFail("Expected AntigravityForcedRefreshFailure, got a reading", file: file, line: line)
        } catch let forced as AntigravityForcedRefreshFailure {
            return forced.failure
        } catch {
            XCTFail("Expected AntigravityForcedRefreshFailure, got \(error)", file: file, line: line)
        }
        return nil
    }

    private static let cachedThenForced = [
        RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
        RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
    ]

    func test3_ForcedFailure_HTTP500_FailsReadAndLogsDiagnostic() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.enqueueForced(result: .failure(ReadFailure.transport("Antigravity quota request returned HTTP 500")))

        let collector = DiagnosticCollector()
        let source = makeLoopbackSetup(client: client, onDiagnostic: { collector.record($0) })
        let failure = await forcedFailure { try await source.read(intent: .userInitiated) }

        XCTAssertEqual(failure, .transport("Antigravity quota request returned HTTP 500"))
        XCTAssertEqual(collector.lines.count, 1)
        if let line = collector.lines.first {
            XCTAssertTrue(line.contains("HTTP 500"), line)
            XCTAssertTrue(line.hasSuffix("the read fails"), line)
        }
        XCTAssertEqual(client.calls, Self.cachedThenForced)
    }

    func test3_ForcedFailure_Timeout_FailsReadAndLogsDiagnostic() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.enqueueForced(result: .failure(ReadFailure.transport("Antigravity request timed out")))

        let collector = DiagnosticCollector()
        let source = makeLoopbackSetup(client: client, onDiagnostic: { collector.record($0) })
        let failure = await forcedFailure { try await source.read(intent: .userInitiated) }

        XCTAssertEqual(failure, .transport("Antigravity request timed out"))
        XCTAssertEqual(collector.lines.count, 1)
        if let line = collector.lines.first {
            XCTAssertTrue(line.contains("timed out"), line)
            XCTAssertTrue(line.hasSuffix("the read fails"), line)
        }
        XCTAssertEqual(client.calls, Self.cachedThenForced)
    }

    func test3_ForcedFailure_InvalidPayload_FailsReadAndLogsDiagnostic() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.enqueueForced(result: .failure(ReadFailure.invalidPayload("Antigravity response was not valid JSON")))

        let collector = DiagnosticCollector()
        let source = makeLoopbackSetup(client: client, onDiagnostic: { collector.record($0) })
        let failure = await forcedFailure { try await source.read(intent: .userInitiated) }

        XCTAssertEqual(failure, .invalidPayload("Antigravity response was not valid JSON"))
        XCTAssertEqual(collector.lines.count, 1)
        if let line = collector.lines.first {
            XCTAssertTrue(line.contains("not valid JSON"), line)
            XCTAssertTrue(line.hasSuffix("the read fails"), line)
        }
        XCTAssertEqual(client.calls, Self.cachedThenForced)
    }

    func test3_ForcedFailure_MalformedJSONPayload_FailsReadAndLogsDiagnosticNamingPayloadFailure() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.defaultForcedData = Data("{}".utf8) // Valid JSON object, but missing required quota fields

        let collector = DiagnosticCollector()
        let source = makeLoopbackSetup(client: client, onDiagnostic: { collector.record($0) })
        let failure = await forcedFailure { try await source.read(intent: .userInitiated) }

        // The decoder's own failure reaches the coordinator unchanged.
        XCTAssertEqual(failure, .invalidPayload("Payload missing or invalid 'response' object"))
        XCTAssertEqual(collector.lines.count, 1)
        if let line = collector.lines.first {
            XCTAssertTrue(line.contains("failed:"), "Diagnostic must indicate failure: \(line)")
            XCTAssertTrue(line.contains("invalidPayload"), "Diagnostic must name invalidPayload: \(line)")
            XCTAssertTrue(line.contains("Payload missing or invalid") && line.contains("response"), "Diagnostic must name decoder error: \(line)")
            XCTAssertTrue(line.hasSuffix("the read fails"), line)
        }
        XCTAssertEqual(client.calls, Self.cachedThenForced)
    }

    func test3_ForcedFailure_WarmRead_FailsReadAndEndsWarmChildSafely() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)

        let harness = makeSupervisorHarness(client: client)
        _ = try await harness.supervisor.read(intent: .scheduled) // Cold read
        XCTAssertEqual(harness.launcher.launchCount, 1)

        client.enqueueForced(result: .failure(ReadFailure.transport("Antigravity quota request returned HTTP 500")))
        let failure = await forcedFailure { try await harness.supervisor.read(intent: .userInitiated) }
        XCTAssertEqual(failure, .transport("Antigravity quota request returned HTTP 500"))

        // The warm child was ended through the recording sender: one SIGTERM, no SIGKILL, ownership cleared.
        XCTAssertEqual(harness.signals.recorded.map { $0.0 }, [harness.launcher.launchedPid])
        XCTAssertEqual(harness.signals.recorded.map { $0.1 }, [SIGTERM])
        XCTAssertNil(harness.store.load())

        let next = try await harness.supervisor.read(intent: .scheduled)
        XCTAssertEqual(harness.launcher.launchCount, 2)
        assertUsed(next, expected: 10.0)
    }

    func test3_ForcedCancellation_LoopbackSource_ThrowsCancellationError() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON()
        client.enqueueForced(result: .failure(CancellationError()))

        let source = makeLoopbackSetup(client: client)
        do {
            _ = try await source.read(intent: .userInitiated)
            XCTFail("Must rethrow CancellationError")
        } catch is CancellationError {
            // expected
        }
    }

    func test3_ForcedCancellation_WarmRead_ThrowsCancellationError() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON()

        let supervisor = makeSupervisorHarness(client: client).supervisor
        _ = try await supervisor.read(intent: .scheduled) // Cold read

        client.enqueueForced(result: .failure(CancellationError()))
        do {
            _ = try await supervisor.read(intent: .userInitiated)
            XCTFail("Must rethrow CancellationError")
        } catch is CancellationError {
            // expected
        }
    }

    func test3_ForcedCancellation_ReadinessProbe_ThrowsCancellationError() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON()
        client.enqueueForced(result: .failure(CancellationError()))

        let supervisor = makeSupervisorHarness(client: client).supervisor
        do {
            _ = try await supervisor.read(intent: .userInitiated)
            XCTFail("Must rethrow CancellationError")
        } catch is CancellationError {
            // expected
        }
    }

    func test3_Cancellation_LoopbackSource_SuspendedForcedResumesSuccess_ThrowsCancellationError() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        let gate = AsyncGate()
        client.setForcedSuspension { gate.signal() }

        let source = makeLoopbackSetup(client: client)
        let outcome = TestBox<Result<ProviderReading, Error>?>(nil)
        let task = Task {
            do {
                let reading = try await source.read(intent: .userInitiated)
                outcome.mutate { $0 = .success(reading) }
            } catch {
                outcome.mutate { $0 = .failure(error) }
            }
        }

        await gate.wait()
        task.cancel()
        client.resumeForced(with: .success(makeQuotaJSON(gemini5hRemaining: 0.5)))

        _ = await task.result
        guard let result = outcome.value else {
            XCTFail("Task did not complete")
            return
        }
        switch result {
        case .success(let reading):
            XCTFail("Cancelled read must throw CancellationError, but returned reading: \(reading)")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Error must be CancellationError, got: \(error)")
        }
    }

    func test3_Cancellation_LoopbackSource_SuspendedForcedResumesTransportError_ThrowsCancellationError() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        let gate = AsyncGate()
        client.setForcedSuspension { gate.signal() }

        let source = makeLoopbackSetup(client: client)
        let outcome = TestBox<Result<ProviderReading, Error>?>(nil)
        let task = Task {
            do {
                let reading = try await source.read(intent: .userInitiated)
                outcome.mutate { $0 = .success(reading) }
            } catch {
                outcome.mutate { $0 = .failure(error) }
            }
        }

        await gate.wait()
        task.cancel()
        client.resumeForced(with: .failure(ReadFailure.transport("transport error after cancel")))

        _ = await task.result
        guard let result = outcome.value else {
            XCTFail("Task did not complete")
            return
        }
        switch result {
        case .success(let reading):
            XCTFail("Cancelled read must throw CancellationError, but returned cached reading: \(reading)")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Error must be CancellationError, got: \(error)")
        }
    }

    func test3_Cancellation_WarmRead_SuspendedForcedResumesSuccess_ThrowsCancellationError() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)

        let supervisor = makeSupervisorHarness(client: client).supervisor
        _ = try await supervisor.read(intent: .scheduled) // Cold read

        let gate = AsyncGate()
        client.setForcedSuspension { gate.signal() }

        let outcome = TestBox<Result<ProviderReading, Error>?>(nil)
        let task = Task {
            do {
                let reading = try await supervisor.read(intent: .userInitiated)
                outcome.mutate { $0 = .success(reading) }
            } catch {
                outcome.mutate { $0 = .failure(error) }
            }
        }

        await gate.wait()
        task.cancel()
        client.resumeForced(with: .success(makeQuotaJSON(gemini5hRemaining: 0.5)))

        _ = await task.result
        guard let result = outcome.value else {
            XCTFail("Task did not complete")
            return
        }
        switch result {
        case .success(let reading):
            XCTFail("Cancelled read must throw CancellationError, but returned reading: \(reading)")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Error must be CancellationError, got: \(error)")
        }
    }

    func test3_Cancellation_WarmRead_SuspendedForcedResumesTransportError_ThrowsCancellationError() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)

        let supervisor = makeSupervisorHarness(client: client).supervisor
        _ = try await supervisor.read(intent: .scheduled) // Cold read

        let gate = AsyncGate()
        client.setForcedSuspension { gate.signal() }

        let outcome = TestBox<Result<ProviderReading, Error>?>(nil)
        let task = Task {
            do {
                let reading = try await supervisor.read(intent: .userInitiated)
                outcome.mutate { $0 = .success(reading) }
            } catch {
                outcome.mutate { $0 = .failure(error) }
            }
        }

        await gate.wait()
        task.cancel()
        client.resumeForced(with: .failure(ReadFailure.transport("transport error after cancel")))

        _ = await task.result
        guard let result = outcome.value else {
            XCTFail("Task did not complete")
            return
        }
        switch result {
        case .success(let reading):
            XCTFail("Cancelled read must throw CancellationError, but returned cached reading: \(reading)")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Error must be CancellationError, got: \(error)")
        }
    }

    func test3_Cancellation_ReadinessProbe_SuspendedForcedResumesSuccess_ThrowsCancellationError() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)

        let supervisor = makeSupervisorHarness(client: client).supervisor
        let gate = AsyncGate()
        client.setForcedSuspension { gate.signal() }

        let outcome = TestBox<Result<ProviderReading, Error>?>(nil)
        let task = Task {
            do {
                let reading = try await supervisor.read(intent: .userInitiated)
                outcome.mutate { $0 = .success(reading) }
            } catch {
                outcome.mutate { $0 = .failure(error) }
            }
        }

        await gate.wait()
        task.cancel()
        client.resumeForced(with: .success(makeQuotaJSON(gemini5hRemaining: 0.5)))

        _ = await task.result
        guard let result = outcome.value else {
            XCTFail("Task did not complete")
            return
        }
        switch result {
        case .success(let reading):
            XCTFail("Cancelled read must throw CancellationError, but returned reading: \(reading)")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Error must be CancellationError, got: \(error)")
        }
    }

    func test3_Cancellation_ReadinessProbe_SuspendedForcedResumesTransportError_ThrowsCancellationError() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)

        let supervisor = makeSupervisorHarness(client: client).supervisor
        let gate = AsyncGate()
        client.setForcedSuspension { gate.signal() }

        let outcome = TestBox<Result<ProviderReading, Error>?>(nil)
        let task = Task {
            do {
                let reading = try await supervisor.read(intent: .userInitiated)
                outcome.mutate { $0 = .success(reading) }
            } catch {
                outcome.mutate { $0 = .failure(error) }
            }
        }

        await gate.wait()
        task.cancel()
        client.resumeForced(with: .failure(ReadFailure.transport("transport error after cancel")))

        _ = await task.result
        guard let result = outcome.value else {
            XCTFail("Task did not complete")
            return
        }
        switch result {
        case .success(let reading):
            XCTFail("Cancelled read must throw CancellationError, but returned cached reading: \(reading)")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Error must be CancellationError, got: \(error)")
        }
    }

    // MARK: - Test 4: One per read across fallback chain

    func test4_OnePerRead_LoopbackFails500ChildPort1Fails500Port2UserInitiatedSendsOneForcedCallToPort2() async throws {
        // App source loopback client fails cached 500
        let loopbackFakeClient = RecordingAntigravityLoopbackClient()
        loopbackFakeClient.defaultCachedData = makeQuotaJSON()
        loopbackFakeClient.enqueueCached(result: .failure(ReadFailure.transport("HTTP 500")))

        let loopbackSource = makeLoopbackSetup(client: loopbackFakeClient)

        // Supervisor fake client: port 1 fails cached 500, port 2 succeeds cached and forced
        let childFakeClient = RecordingAntigravityLoopbackClient()
        childFakeClient.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        childFakeClient.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.4)

        let supervisor = makeSupervisorHarness(client: childFakeClient, ports: [50001, 50002]).supervisor
        // Pre-warm child with cold read
        _ = try await supervisor.read(intent: .scheduled)

        // Reset recorded calls on childFakeClient
        _ = childFakeClient.calls

        // Configure next warm read: port 50001 fails cached 500, port 50002 succeeds cached then forced
        childFakeClient.enqueueCached(result: .failure(ReadFailure.transport("HTTP 500 on port 50001")))
        childFakeClient.enqueueCached(result: .success(makeQuotaJSON(gemini5hRemaining: 0.9)))
        childFakeClient.enqueueForced(result: .success(makeQuotaJSON(gemini5hRemaining: 0.4)))

        let childSource = AgyChildSource(supervisor: supervisor)
        let compositeReader = AntigravityUsageReader(sources: [loopbackSource, childSource])

        let reading = try await compositeReader.read(intent: .userInitiated)
        assertUsed(reading, expected: 60.0)

        // Verify loopback sent NO forced request
        XCTAssertFalse(loopbackFakeClient.calls.contains { $0.forced }, "Failed cached loopback must never force")

        // Verify child sent exactly ONE forced request, strictly to port 50002
        let forcedCalls = childFakeClient.calls.filter { $0.forced }
        XCTAssertEqual(forcedCalls.count, 1, "Must send exactly one forced request across read")
        XCTAssertEqual(forcedCalls.first?.port, 50002)
    }

    // MARK: - Test 6: Which reads end at a forced failure (4 Oct 2026, plan 2026-10-04-antigravity-wake-held-copy.md)

    func test6_Wake_LoopbackSource_ForcedTimeoutFailsRead() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.enqueueForced(result: .failure(ReadFailure.transport("Antigravity request timed out")))

        let collector = DiagnosticCollector()
        let source = makeLoopbackSetup(client: client, onDiagnostic: { collector.record($0) })
        let failure = await forcedFailure { try await source.read(intent: .wake) }

        XCTAssertEqual(failure, .transport("Antigravity request timed out"))
        XCTAssertEqual(collector.lines.count, 1)
        if let line = collector.lines.first {
            XCTAssertTrue(line.hasSuffix("the read fails"), line)
        }
    }

    func test6_Scheduled_PassedReset_LoopbackSource_ForcedFailureFailsRead() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)
        let client = RecordingAntigravityLoopbackClient()
        // Window expired at fixedDate - 1s, so a scheduled read forces.
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9, gemini5hReset: fixedDate.addingTimeInterval(-1))
        client.enqueueForced(result: .failure(ReadFailure.transport("Antigravity quota request returned HTTP 500")))

        let collector = DiagnosticCollector()
        let source = makeLoopbackSetup(client: client, wallClock: clock, onDiagnostic: { collector.record($0) })
        let failure = await forcedFailure { try await source.read(intent: .scheduled) }

        XCTAssertEqual(failure, .transport("Antigravity quota request returned HTTP 500"))
        XCTAssertEqual(client.calls, Self.cachedThenForced)
        XCTAssertEqual(collector.lines.count, 1)
        if let line = collector.lines.first {
            XCTAssertTrue(line.hasSuffix("the read fails"), line)
        }
    }

    func test6_Wake_FreshChild_ForcedFailureKeepsCachedReading() async throws {
        let clock = TestWallClock(Date())
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.defaultForcedData = Data("{}".utf8) // Every forced request fails to decode.

        let collector = DiagnosticCollector()
        let harness = makeSupervisorHarness(
            client: client,
            wallClock: clock,
            sleeper: PollingAdvanceSleeper(clock: clock),
            onPortDiagnostic: { collector.record($0) }
        )
        let reading = try await harness.supervisor.read(intent: .wake)

        assertUsed(reading, expected: 10.0)
        XCTAssertEqual(client.calls.filter { $0.forced }.count, 1)
        let forcedLines = collector.lines.filter { $0.contains("forced refresh") }
        XCTAssertEqual(forcedLines.count, 1)
        if let line = forcedLines.first {
            XCTAssertTrue(line.hasSuffix("keeping the cached reading"), line)
        }
    }

    // MARK: - Withheld limits (plan 2027-01-01-antigravity-disabled-bucket.md, D5)

    /// A reply that marks `gemini-5h` as disabled, with its reset or without.
    private func disablingGemini5h(_ data: Data, keepsReset: Bool) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var response = try XCTUnwrap(root["response"] as? [String: Any])
        var groups = try XCTUnwrap(response["groups"] as? [[String: Any]])
        var buckets = try XCTUnwrap(groups[0]["buckets"] as? [[String: Any]])
        XCTAssertEqual(buckets[0]["bucketId"] as? String, "gemini-5h")
        buckets[0]["disabled"] = true
        if !keepsReset { buckets[0]["resetTime"] = nil }
        groups[0]["buckets"] = buckets
        response["groups"] = groups
        root["response"] = response
        return try JSONSerialization.data(withJSONObject: root)
    }

    /// The server's own copy says 80% used. The forced answer is newer: it disables that limit, and the week is used up.
    private func makeDisablingClient(at date: Date, keepsReset: Bool) throws -> RecordingAntigravityLoopbackClient {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(
            gemini5hRemaining: 0.2, gemini5hReset: date.addingTimeInterval(3600),
            geminiWeeklyReset: date.addingTimeInterval(86400))
        client.defaultForcedData = try disablingGemini5h(makeQuotaJSON(
            gemini5hRemaining: 0.9, gemini5hReset: date.addingTimeInterval(3600),
            geminiWeeklyRemaining: 0, geminiWeeklyReset: date.addingTimeInterval(86400)), keepsReset: keepsReset)
        return client
    }

    private func assertGemini5hIsWithheld(_ reading: ProviderReading, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(reading.windows.contains { $0.id.rawValue == "antigravity.gemini-5h" }, file: file, line: line)
        XCTAssertEqual(reading.withheld?.map(\.id.rawValue), ["antigravity.gemini-5h"], file: file, line: line)
        XCTAssertEqual(reading.withheld?.map(\.reason), [.weeklyLimitReached], file: file, line: line)
        assertUsed(reading, id: "antigravity.gemini-weekly", expected: 100, file: file, line: line)
    }

    func testForcedAnswerThatDisablesALimitReplacesTheCachedNumber_AttachedServer() async throws {
        let date = Date(timeIntervalSince1970: 1000)
        for keepsReset in [true, false] {
            let client = try makeDisablingClient(at: date, keepsReset: keepsReset)
            let source = makeLoopbackSetup(client: client, wallClock: TestWallClock(date))
            assertGemini5hIsWithheld(try await source.read(intent: .userInitiated))
            XCTAssertEqual(client.calls, Self.cachedThenForced)
        }
    }

    func testForcedAnswerThatDisablesALimitReplacesTheCachedNumber_FreshChild() async throws {
        let date = Date(timeIntervalSince1970: 1000)
        for keepsReset in [true, false] {
            let client = try makeDisablingClient(at: date, keepsReset: keepsReset)
            let harness = makeSupervisorHarness(client: client, wallClock: TestWallClock(date))
            assertGemini5hIsWithheld(try await harness.supervisor.read(intent: .wake))
            XCTAssertEqual(client.calls.filter { $0.forced }.count, 1)
        }
    }

    func testForcedAnswerThatDisablesALimitReplacesTheCachedNumber_WarmChild() async throws {
        let date = Date(timeIntervalSince1970: 1000)
        for keepsReset in [true, false] {
            let client = try makeDisablingClient(at: date, keepsReset: keepsReset)
            let supervisor = makeSupervisorHarness(client: client, wallClock: TestWallClock(date)).supervisor
            assertUsed(try await supervisor.read(intent: .scheduled), expected: 80) // Cold read, not forced.
            assertGemini5hIsWithheld(try await supervisor.read(intent: .userInitiated))
        }
    }

    // MARK: - Untouched windows (plan 2026-11-25-antigravity-untouched-window.md, T9 and T9b)

    // T9. An untouched window has no reset, so it never makes a scheduled read force. A passed reset beside it still does.
    func testScheduledRead_UntouchedWindowsDoNotForce_APassedResetBesideThemDoes() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1000)
        let clock = TestWallClock(fixedDate)

        let quiet = RecordingAntigravityLoopbackClient()
        quiet.defaultCachedData = makeQuotaJSON(
            gemini5hReset: fixedDate.addingTimeInterval(3600), geminiWeeklyReset: fixedDate.addingTimeInterval(86400),
            threeP5hReset: nil, threePWeeklyReset: nil)
        quiet.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.2)
        let quietReading = try await makeLoopbackSetup(client: quiet, wallClock: clock).read(intent: .scheduled)
        XCTAssertEqual(quiet.calls, [RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false)])
        assertUsed(quietReading, expected: 10.0)

        let passed = RecordingAntigravityLoopbackClient()
        passed.defaultCachedData = makeQuotaJSON(
            gemini5hReset: fixedDate.addingTimeInterval(-1), geminiWeeklyReset: fixedDate.addingTimeInterval(86400),
            threeP5hReset: nil, threePWeeklyReset: nil)
        passed.defaultForcedData = makeQuotaJSON(
            gemini5hRemaining: 0.3, gemini5hReset: fixedDate.addingTimeInterval(3600),
            threeP5hReset: nil, threePWeeklyReset: nil)
        let passedReading = try await makeLoopbackSetup(client: passed, wallClock: clock).read(intent: .scheduled)
        XCTAssertEqual(passed.calls, Self.cachedThenForced)
        assertUsed(passedReading, expected: 70.0)
    }

    /// The 25 Nov 2026 capture, whose two 3p buckets are untouched and have no resetTime.
    private func untouched3pCapture(editing edit: ((inout [String: Any]) -> Void)? = nil) throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/antigravity-quota-summary-untouched-3p.json")
        let data = try Data(contentsOf: url)
        guard let edit else { return data }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        edit(&root)
        return try JSONSerialization.data(withJSONObject: root)
    }

    // T9b. On a fresh child the cached copy says untouched, and the forced answer says the same limit is in use with no
    // reset. The decoder rejects that answer. Keeping the cached copy would show 0% after a newer answer said otherwise,
    // so the read ends, and the cold readiness loop does not try again (Codex P1, plan Design 3).
    func testFreshChild_ForcedAnswerUsedWithNoResetEndsTheReadWhenTheCachedCopyIsUntouched() async throws {
        let clock = TestWallClock(try ProviderTimestamp.parse("2026-11-25T08:20:00Z"))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = try untouched3pCapture()
        client.defaultForcedData = try untouched3pCapture { root in
            var response = root["response"] as! [String: Any]
            var groups = response["groups"] as! [[String: Any]]
            var buckets = groups[1]["buckets"] as! [[String: Any]]
            precondition(buckets[0]["bucketId"] as? String == "3p-weekly")
            buckets[0]["remainingFraction"] = 0.5
            groups[1]["buckets"] = buckets
            response["groups"] = groups
            root["response"] = response
        }

        let collector = DiagnosticCollector()
        let harness = makeSupervisorHarness(
            client: client,
            wallClock: clock,
            sleeper: PollingAdvanceSleeper(clock: clock),
            onPortDiagnostic: { collector.record($0) }
        )
        let failure = await forcedFailure { try await harness.supervisor.read(intent: .wake) }

        XCTAssertEqual(failure, .invalidPayload("Bucket '3p-weekly' has no resetTime but is in use (remainingFraction 0.5)"))
        XCTAssertEqual(client.calls, Self.cachedThenForced, "one cached and one forced request, and no second attempt")
        let forcedLines = collector.lines.filter { $0.contains("forced refresh") }
        XCTAssertEqual(forcedLines.count, 1)
        if let line = forcedLines.first {
            XCTAssertTrue(line.hasSuffix("the cached reading has an untouched window, so the read fails"), line)
        }

        // The child goes too. Kept, it would serve the same cached 0% to the next scheduled read, which does not force
        // (Codex code review, 25 Nov 2026). One SIGTERM, ownership cleared, and the next read starts a new child.
        XCTAssertEqual(harness.signals.recorded.map { $0.0 }, [harness.launcher.launchedPid])
        XCTAssertEqual(harness.signals.recorded.map { $0.1 }, [SIGTERM])
        XCTAssertNil(harness.store.load())
        _ = try? await harness.supervisor.read(intent: .scheduled)
        XCTAssertEqual(harness.launcher.launchCount, 2, "the next read must not reuse the child that held the rejected copy")
    }

    // T9d. An attached server cannot be ended, so it can serve the contradicted cached copy again. After a rejected
    // forced answer beside an untouched window, every scheduled read forces. A forced answer that decodes does not end
    // that while the unforced copy is still the untouched one (Codex re-reviews, 25 Nov 2026).
    func testAttachedServer_ScheduledReadForcesAfterAForcedAnswerContradictedTheUntouchedCopy() async throws {
        let clock = TestWallClock(try ProviderTimestamp.parse("2026-11-25T08:20:00Z"))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = try untouched3pCapture()
        let source = makeLoopbackSetup(client: client, wallClock: clock)

        client.enqueueForced(result: .failure(ReadFailure.invalidPayload("Bucket '3p-weekly' has no resetTime but is in use (remainingFraction 0.5)")))
        let first = await forcedFailure { try await source.read(intent: .wake) }
        XCTAssertEqual(first, .invalidPayload("Bucket '3p-weekly' has no resetTime but is in use (remainingFraction 0.5)"))

        client.enqueueForced(result: .failure(ReadFailure.transport("Antigravity quota request returned HTTP 500")))
        let second = await forcedFailure { try await source.read(intent: .scheduled) }
        XCTAssertEqual(second, .transport("Antigravity quota request returned HTTP 500"), "a scheduled read forces, and its failure ends the read")

        // The forced answer now says 3p weekly is half used, with a reset. The unforced copy is unchanged.
        client.defaultForcedData = makeQuotaJSON(threePWeeklyRemaining: 0.5)
        for read in ["third", "fourth"] {
            let reading = try await source.read(intent: .scheduled)
            let used = reading.windows.first { $0.id.rawValue == "antigravity.3p-weekly" }?.used.used
            XCTAssertEqual(used, 50.0, "the \(read) read must show the forced 50%, never the cached 0%")
        }
        XCTAssertEqual(client.calls.map(\.forced), [false, true, false, true, false, true, false, true],
                       "every read forces while the unforced copy is the contradicted one")
    }

    // T9e. While the contradiction holds, a read that cannot force fails with the rejection rather than serve the cached
    // 0%. A cached copy with no untouched window ends the contradiction, so a later untouched copy is trusted again.
    func testAttachedServer_ContradictedCopyIsNotAFallback_AndADatedCopyEndsTheContradiction() async throws {
        // The capture's Gemini resets are dated. On the real clock they passed on 1 Dec 2026, and the last read then
        // forced on a passed reset, not on the contradiction under test. A clock before them keeps the test about that.
        let clock = TestWallClock(try ProviderTimestamp.parse("2026-11-25T08:20:00Z"))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = try untouched3pCapture()
        let source = makeLoopbackSetup(client: client, wallClock: clock)
        let rejection = ReadFailure.invalidPayload("Bucket '3p-weekly' has no resetTime but is in use (remainingFraction 0.5)")

        client.enqueueForced(result: .failure(rejection))
        _ = await forcedFailure { try await source.read(intent: .wake) }

        // Past the 10 s force budget, so the forced request is skipped.
        let late = await forcedFailure {
            try await source.read(intent: .scheduled, startedAt: ContinuousClock.now - .seconds(11))
        }
        XCTAssertEqual(late, rejection, "a skipped forced request must not fall back to the contradicted copy")

        // A forced request with no body fails with the same rejection, not a transport failure.
        client.forcedReturnsNil = true
        let empty = await forcedFailure { try await source.read(intent: .scheduled) }
        XCTAssertEqual(empty, rejection, "a forced request with no body must not fall back to the contradicted copy")
        client.forcedReturnsNil = false

        client.defaultCachedData = makeQuotaJSON()
        _ = try await source.read(intent: .scheduled)
        client.defaultCachedData = try untouched3pCapture()
        _ = try await source.read(intent: .scheduled)
        XCTAssertEqual(client.calls.map(\.forced), [false, true, false, false, true, false, false],
                       "only the wake forced; the dated copy ended the contradiction, so the last read did not force")
    }

    // T9c. A cold read held at its forced request across a switch Off and On fails late. Its cleanup must end only its
    // own child, not the one started after it (Codex re-review, 25 Nov 2026).
    func testFreshChild_LateForcedFailureDoesNotEndTheChildStartedAfterIt() async throws {
        let clock = TestWallClock(try ProviderTimestamp.parse("2026-11-25T08:20:00Z"))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = try untouched3pCapture()
        let harness = makeSupervisorHarness(client: client, wallClock: clock, sleeper: PollingAdvanceSleeper(clock: clock))
        let gate = AsyncGate()
        client.setForcedSuspension { gate.signal() }

        let readA = Task { try await harness.supervisor.read(intent: .wake) }
        await gate.wait()

        // Off ends child A. On, and a scheduled read starts child B, which does not force.
        await harness.supervisor.suspend()
        harness.supervisor.resume()
        _ = try await harness.supervisor.read(intent: .scheduled)
        XCTAssertEqual(harness.launcher.launchCount, 2)
        let signalsBeforeRelease = harness.signals.recorded.count

        client.resumeForced(with: .failure(ReadFailure.invalidPayload("rejected forced answer")))
        _ = await readA.result

        XCTAssertEqual(harness.signals.recorded.count, signalsBeforeRelease, "read A's cleanup must not signal child B")
        XCTAssertNotNil(harness.store.load(), "child B keeps its ownership record")
        _ = try await harness.supervisor.read(intent: .scheduled)
        XCTAssertEqual(harness.launcher.launchCount, 2, "child B is still the warm child")
    }

    func test6_Wake_WarmChild_TwoPorts_StopsAtForcedFailure() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)

        let harness = makeSupervisorHarness(client: client, ports: [50001, 50002])
        _ = try await harness.supervisor.read(intent: .scheduled) // Cold read answers on 50001
        let callsBeforeWarmRead = client.calls.count

        client.enqueueForced(result: .failure(ReadFailure.transport("Antigravity request timed out")))
        let failure = await forcedFailure { try await harness.supervisor.read(intent: .wake) }

        XCTAssertEqual(failure, .transport("Antigravity request timed out"))
        // Port 50002 is never asked: a second port would mean a second forced request in one read.
        XCTAssertEqual(Array(client.calls.dropFirst(callsBeforeWarmRead)), Self.cachedThenForced)
        XCTAssertEqual(harness.signals.recorded.map { $0.1 }, [SIGTERM])
    }

    func test6_Reader_AttachForcedFailureDoesNotTryChild() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.enqueueForced(result: .failure(ReadFailure.transport("Antigravity request timed out")))

        let attachSource = makeLoopbackSetup(client: client)
        let secondSource = RecordingAntigravitySource(id: "s2", name: "Source 2", shouldFail: false)
        let reader = AntigravityUsageReader(sources: [attachSource, secondSource])

        do {
            _ = try await reader.read(intent: .wake)
            XCTFail("Expected the attach path's forced failure")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .transport("Antigravity request timed out"))
        }
        XCTAssertEqual(secondSource.recordedStartedAt.count, 0, "No source is tried after a forced failure")
    }

    func test6_Reader_AttachCachedFailureThenChildForcedFailureReportsAttachFailure() async throws {
        let client = RecordingAntigravityLoopbackClient()
        client.enqueueCached(result: .failure(ReadFailure.transport("Antigravity loopback connection failed")))

        let attachSource = makeLoopbackSetup(client: client)
        let childSource = FakeAntigravitySource(
            sourceID: "child",
            sourceDisplayName: "Child",
            result: .failure(AntigravityForcedRefreshFailure(failure: .transport("Antigravity request timed out")))
        )
        let reader = AntigravityUsageReader(sources: [attachSource, childSource])

        do {
            _ = try await reader.read(intent: .wake)
            XCTFail("Expected the attach path's earlier failure")
        } catch let failure as ReadFailure {
            // Decision 7: the earlier source's failure is reported.
            XCTAssertEqual(failure, .transport("Antigravity loopback connection failed"))
        }
    }

    // MARK: - Test 5: Age limit

    func test5_AgeLimit_LoopbackSource_Age10SecondsSkipsForcedAndLogsDiagnostic() async throws {
        // Wall clock set 1 day AHEAD of real time
        let futureWallClock = TestWallClock(Date().addingTimeInterval(86400))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.3)

        let collector = DiagnosticCollector()
        let source = makeLoopbackSetup(client: client, wallClock: futureWallClock, onDiagnostic: { collector.record($0) })

        let tenSecAgo = ContinuousClock.now - .seconds(10)
        let reading = try await source.read(intent: .userInitiated, startedAt: tenSecAgo)

        // Cached reading returned
        assertUsed(reading, expected: 10.0)
        // No forced call made
        XCTAssertEqual(client.calls, [RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false)])
        // Diagnostic logged saying skipped for age
        XCTAssertEqual(collector.lines.count, 1)
        if !collector.lines.isEmpty {
            XCTAssertTrue(collector.lines[0].contains("skipped") && collector.lines[0].contains("age"))
        }
    }

    func test5_AgeLimit_LoopbackSource_Age5SecondsForces() async throws {
        let futureWallClock = TestWallClock(Date().addingTimeInterval(86400))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.3)

        let collector = DiagnosticCollector()
        let source = makeLoopbackSetup(client: client, wallClock: futureWallClock, onDiagnostic: { collector.record($0) })

        let fiveSecAgo = ContinuousClock.now - .seconds(5)
        let reading = try await source.read(intent: .userInitiated, startedAt: fiveSecAgo)

        // Forced reading returned
        assertUsed(reading, expected: 70.0)
        // Forced call made
        XCTAssertEqual(client.calls, [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
        XCTAssertTrue(collector.lines.isEmpty)
    }

    func test5_AgeLimit_WarmRead_Age10SecondsSkipsForcedAndLogsDiagnostic() async throws {
        let futureWallClock = TestWallClock(Date().addingTimeInterval(86400))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.3)

        let collector = DiagnosticCollector()
        let supervisor = makeSupervisorHarness(client: client, wallClock: futureWallClock, onPortDiagnostic: { collector.record($0) }).supervisor
        _ = try await supervisor.read(intent: .scheduled) // Cold read

        let tenSecAgo = ContinuousClock.now - .seconds(10)
        let reading = try await supervisor.read(intent: .userInitiated, startedAt: tenSecAgo)

        assertUsed(reading, expected: 10.0)
        XCTAssertEqual(client.calls.suffix(1), [RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false)])
        XCTAssertTrue(collector.lines.contains { $0.contains("skipped") && $0.contains("age") })
    }

    func test5_AgeLimit_WarmRead_Age5SecondsForces() async throws {
        let futureWallClock = TestWallClock(Date().addingTimeInterval(86400))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.3)

        let supervisor = makeSupervisorHarness(client: client, wallClock: futureWallClock).supervisor
        _ = try await supervisor.read(intent: .scheduled) // Cold read

        let fiveSecAgo = ContinuousClock.now - .seconds(5)
        let reading = try await supervisor.read(intent: .userInitiated, startedAt: fiveSecAgo)

        assertUsed(reading, expected: 70.0)
        XCTAssertEqual(client.calls.suffix(2), [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
    }

    func test5_AgeLimit_ReadinessProbe_Age10SecondsSkipsForcedAndLogsDiagnostic() async throws {
        let futureWallClock = TestWallClock(Date().addingTimeInterval(86400))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.3)

        let collector = DiagnosticCollector()
        let supervisor = makeSupervisorHarness(client: client, wallClock: futureWallClock, onPortDiagnostic: { collector.record($0) }).supervisor

        let tenSecAgo = ContinuousClock.now - .seconds(10)
        let reading = try await supervisor.read(intent: .userInitiated, startedAt: tenSecAgo)

        assertUsed(reading, expected: 10.0)
        XCTAssertEqual(client.calls, [RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false)])
        XCTAssertTrue(collector.lines.contains { $0.contains("skipped") && $0.contains("age") })
    }

    func test5_AgeLimit_ReadinessProbe_Age5SecondsForces() async throws {
        let futureWallClock = TestWallClock(Date().addingTimeInterval(86400))
        let client = RecordingAntigravityLoopbackClient()
        client.defaultCachedData = makeQuotaJSON(gemini5hRemaining: 0.9)
        client.defaultForcedData = makeQuotaJSON(gemini5hRemaining: 0.3)

        let supervisor = makeSupervisorHarness(client: client, wallClock: futureWallClock).supervisor

        let fiveSecAgo = ContinuousClock.now - .seconds(5)
        let reading = try await supervisor.read(intent: .userInitiated, startedAt: fiveSecAgo)

        assertUsed(reading, expected: 70.0)
        XCTAssertEqual(client.calls, [
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: false),
            RecordingAntigravityLoopbackClient.RecordedCall(port: 50001, forced: true)
        ])
    }

    func test5_AgeLimit_ReaderPassesIdenticalInstantToAllSources() async throws {
        let source1 = RecordingAntigravitySource(id: "s1", name: "Source 1", shouldFail: true)
        let source2 = RecordingAntigravitySource(id: "s2", name: "Source 2", shouldFail: false)

        let reader = AntigravityUsageReader(sources: [source1, source2])
        _ = try await reader.read(intent: .userInitiated)

        XCTAssertEqual(source1.recordedStartedAt.count, 1)
        XCTAssertEqual(source2.recordedStartedAt.count, 1)
        XCTAssertEqual(source1.recordedStartedAt[0], source2.recordedStartedAt[0], "Both sources must receive the identical startedAt instant captured once by the reader")
    }
}
