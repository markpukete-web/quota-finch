import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

private final class GraphFakeCredentialSource: ReadOnlyCredentialSource, @unchecked Sendable {
    let credential: ObservedAccessCredential
    private let lock = NSLock()
    private var _callCount = 0

    init(credential: ObservedAccessCredential) { self.credential = credential }

    var callCount: Int {
        lock.lock(); defer { lock.unlock() }; return _callCount
    }

    func currentCredential(intent: Intent = .scheduled) throws -> ObservedAccessCredential {
        lock.lock(); _callCount += 1; lock.unlock()
        return credential
    }
}

private final class GraphFakeTransport: ClaudeUsageTransport, @unchecked Sendable {
    let response: ClaudeUsageResponse
    private let lock = NSLock()
    private var _callCount = 0

    init(response: ClaudeUsageResponse) { self.response = response }

    var callCount: Int {
        lock.lock(); defer { lock.unlock() }; return _callCount
    }

    func getUsage(bearer: SecretString) async throws -> ClaudeUsageResponse {
        lock.lock(); _callCount += 1; lock.unlock()
        return response
    }
}

private final class GraphFakeProcessEnumerator: ProcessEnumerator, @unchecked Sendable {
    var handles: [ProcessHandle]
    var csrfToken: SecretString?
    var alive: Bool

    init(handles: [ProcessHandle] = [], csrfToken: SecretString? = nil, alive: Bool = true) {
        self.handles = handles
        self.csrfToken = csrfToken
        self.alive = alive
    }

    func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
        handles.filter { $0.executablePath == path }
    }

    func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? {
        csrfToken
    }

    func isAlive(_ process: ProcessHandle) throws -> Bool {
        alive
    }
}

private final class GraphFakePortEnumerator: ListeningPortEnumerator, @unchecked Sendable {
    var ports: [Int]
    init(ports: [Int] = []) { self.ports = ports }
    func listeningTCPPorts(for process: ProcessHandle) throws -> [Int] { ports }
}

private final class GraphFakeAntigravityLoopbackClient: AntigravityLoopbackClient, @unchecked Sendable {
    var probeResult: Bool
    var quotaData: Data
    private(set) var probeCallCount = 0
    private(set) var quotaCallCount = 0
    private(set) var quotaPorts: [Int] = []
    private(set) var quotaTokens: [SecretString?] = []

    init(probeResult: Bool = true, quotaData: Data = Data()) {
        self.probeResult = probeResult
        self.quotaData = quotaData
    }

    func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool {
        probeCallCount += 1
        return probeResult
    }

    func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
        quotaCallCount += 1
        quotaPorts.append(port)
        quotaTokens.append(csrfToken)
        return quotaData
    }
}

private final class GraphFakeCodexCredentialSource: CodexCredentialSource, @unchecked Sendable {
    private let credential: CodexCredentialObservation

    init(credential: CodexCredentialObservation) {
        self.credential = credential
    }

    func currentCredential(intent: Intent) throws -> CodexCredentialObservation {
        credential
    }
}

private final class GraphFakeCodexTransport: CodexUsageTransport, @unchecked Sendable {
    let response: CodexUsageResponse
    private(set) var requestCallCount = 0

    init(response: CodexUsageResponse) {
        self.response = response
    }

    func getUsage(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse {
        requestCallCount += 1
        return response
    }

    func getResetCredits(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-rate-limit-reset-credits.json")
        let data = try Data(contentsOf: fixtureURL)
        return CodexUsageResponse(status: 200, body: data)
    }
}

private final class GraphRecordingSleeper: Sleeper, @unchecked Sendable {
    private let lock = NSLock()
    private var _sleepDurations: [Duration] = []

    var sleepDurations: [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return _sleepDurations
    }

    func sleep(for duration: Duration) async throws {
        record(duration)
        while !Task.isCancelled {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw CancellationError()
    }

    private func record(_ duration: Duration) {
        lock.lock()
        defer { lock.unlock() }
        _sleepDurations.append(duration)
    }
}

private final class GraphFakeRuntimeDiagnostics: RuntimeDiagnostics, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [CoordinatorDiagnosticEvent] = []
    private var _infoMessages: [String] = []

    var events: [CoordinatorDiagnosticEvent] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }

    var infoMessages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _infoMessages
    }

    func record(_ event: CoordinatorDiagnosticEvent) {
        lock.lock()
        defer { lock.unlock() }
        _events.append(event)
    }

    func logInfo(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        _infoMessages.append(message)
    }
}

private final class GraphFakeProcessLauncher: AgyProcessLaunching, @unchecked Sendable {
    func launch(
        request: AgyLaunchRequest,
        resolver: AgyBinaryResolver,
        processEnumerator: any ProcessEnumerator
    ) throws -> AgyLaunchedChild {
        throw ReadFailure.unavailable(.providerNotRunning)
    }
}

private final class GraphFakeChildOwnershipStore: AgyChildOwnershipStoring, @unchecked Sendable {
    func save(_ record: AgyChildRecord) throws {}
    func load() -> AgyChildRecord? { nil }
    func delete() {}
}

private func makeFakeAgyComposition(
    sources: [any AntigravitySource]? = nil,
    supervisor: AgyChildSupervisor? = nil,
    discoveryFileReader: AntigravityDiscoveryFileReader? = nil
) -> AntigravityComposition {
    let reader = discoveryFileReader ?? AntigravityDiscoveryFileReader(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent("pg-empty-\(UUID().uuidString)")
    )
    return .components(
        resolver: AgyBinaryResolver(injectedExecutablePath: "/dev/null/nonexistent", searchPaths: []),
        launcher: GraphFakeProcessLauncher(),
        ownershipStore: GraphFakeChildOwnershipStore(),
        discoveryFileReader: reader,
        supervisor: supervisor,
        sources: sources
    )
}

final class ProductionGraphTests: XCTestCase {
    private var antigravityFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-quota-summary.json")
        return try! Data(contentsOf: url)
    }

    private var codexFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-oauth-usage.json")
        return try! Data(contentsOf: url)
    }

    func testGraphWiresClaudeReaderAndProcessesRefresh() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let validBody = """
        {
            "five_hour": {
                "utilization": 42.0,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let token = SecretString("sk-ant-test-token")
        let cred = ObservedAccessCredential(accessToken: token, expiresAt: nil)
        let credSource = GraphFakeCredentialSource(credential: cred)
        let transport = GraphFakeTransport(response: ClaudeUsageResponse(status: 200, body: validBody))

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let graph = try ProductionGraph(
            credentialSource: credSource,
            transport: transport,
            agyComposition: .disabled,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        XCTAssertEqual(graph.registry.pinned, [ProviderID.claude, ProviderID.codex, ProviderID.antigravity])
        XCTAssertEqual(graph.registry.descriptors[ProviderID.claude]?.source.rawValue, "claude.oauth.usage")

        // Perform a refresh through the coordinator
        await graph.coordinator.refresh(ProviderID.claude, intent: .scheduled)

        let snapshot = snapshotStore.load(ProviderID.claude)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.windows.count, 1)
        XCTAssertEqual(snapshot?.windows[0].used.used, 42.0)
    }

    func testGraphWiresClaudeDesktopReaderWhenSelected() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let token = SecretString("sk-ant-test-token")
        let cred = ObservedAccessCredential(accessToken: token, expiresAt: nil)
        let credSource = GraphFakeCredentialSource(credential: cred)
        let validBody = """
        {
            "five_hour": {
                "utilization": 42.0,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!
        let transport = GraphFakeTransport(response: ClaudeUsageResponse(status: 200, body: validBody))

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let collectorOutcome = ClaudeDesktopHelperOutcome.success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 25.0, resetUnixSeconds: 1_700_018_000)
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let fakeCollector = CountingDesktopCollector(outcome: collectorOutcome)

        let graph = try ProductionGraph(
            credentialSource: credSource,
            transport: transport,
            claudeSource: .desktop,
            claudeDesktopCollector: fakeCollector,
            agyComposition: .disabled,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        XCTAssertEqual(graph.registry.descriptors[ProviderID.claude]?.source.rawValue, "claude.desktop.usage")

        await graph.coordinator.refresh(ProviderID.claude, intent: .scheduled)

        XCTAssertEqual(fakeCollector.callCount, 1)
        XCTAssertEqual(credSource.callCount, 0)
        XCTAssertEqual(transport.callCount, 0)

        let snapshot = snapshotStore.load(ProviderID.claude)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.source.rawValue, "claude.desktop.usage")
        XCTAssertEqual(snapshot?.windows.count, 1)
        XCTAssertEqual(snapshot?.windows.first?.used.used, 25.0)
    }

    func testGraphWiresClaudeCLIReaderWhenSelected() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let validBody = """
        {
            "five_hour": {
                "utilization": 42.0,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let token = SecretString("sk-ant-test-token")
        let cred = ObservedAccessCredential(accessToken: token, expiresAt: nil)
        let credSource = GraphFakeCredentialSource(credential: cred)
        let transport = GraphFakeTransport(response: ClaudeUsageResponse(status: 200, body: validBody))

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let collectorOutcome = ClaudeDesktopHelperOutcome.success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 25.0, resetUnixSeconds: 1_700_018_000)
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let fakeCollector = CountingDesktopCollector(outcome: collectorOutcome)

        let graph = try ProductionGraph(
            credentialSource: credSource,
            transport: transport,
            claudeSource: .cli,
            claudeDesktopCollector: fakeCollector,
            agyComposition: .disabled,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        XCTAssertEqual(graph.registry.descriptors[ProviderID.claude]?.source.rawValue, "claude.oauth.usage")

        await graph.coordinator.refresh(ProviderID.claude, intent: .scheduled)

        XCTAssertEqual(fakeCollector.callCount, 0)
        XCTAssertEqual(transport.callCount, 1)

        let snapshot = snapshotStore.load(ProviderID.claude)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.source.rawValue, "claude.oauth.usage")
        XCTAssertEqual(snapshot?.windows.count, 1)
        XCTAssertEqual(snapshot?.windows.first?.used.used, 42.0)
    }

    func testGraphRegistersCodexWithFreeCostAndCorrectSource() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let graph = try ProductionGraph(
            agyComposition: .disabled,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            diagnostics: diagnostics
        )

        let codexDesc = try XCTUnwrap(graph.registry.descriptors[ProviderID.codex])
        XCTAssertEqual(codexDesc.source.rawValue, "codex.oauth.usage")
        XCTAssertEqual(codexDesc.cost, .free)
        XCTAssertEqual(codexDesc.pollInterval, 300)
        XCTAssertEqual(codexDesc.minimumInterval, 30)
    }

    func testRefreshCodexWithFakeCapabilitiesPersistsTwoDecoderWindows() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let cred = CodexCredentialObservation(
            accessToken: SecretString("test-access-token"),
            accountID: SecretString("acc_synthetic_test_account_0001"),
            authMode: "chatgpt"
        )
        let credSource = GraphFakeCodexCredentialSource(credential: cred)
        let transport = GraphFakeCodexTransport(response: CodexUsageResponse(status: 200, body: codexFixtureData))

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let graph = try ProductionGraph(
            codexCredentialSource: credSource,
            codexTransport: transport,
            agyComposition: .disabled,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await graph.coordinator.refresh(ProviderID.codex, intent: .scheduled)

        let snapshot = try XCTUnwrap(snapshotStore.load(ProviderID.codex))
        XCTAssertEqual(snapshot.provider, ProviderID.codex)
        XCTAssertEqual(snapshot.source.rawValue, "codex.oauth.usage")
        XCTAssertEqual(snapshot.windows.count, 2)

        let windowIDs = Set(snapshot.windows.map(\.id.rawValue))
        XCTAssertEqual(windowIDs, [
            "codex.primary",
            "codex.secondary"
        ])
    }

    /// T6 of plan docs/superpowers/plans/2026-12-16-codex-d1-miss-record.md. The production graph hands the Codex
    /// reader a closure that writes the `[CODEX-D1]` line to the runtime diagnostics, and the read is still stored.
    func testRefreshCodexLogsTheD1LineThroughRuntimeDiagnostics() async throws {
        let clock = TestWallClock(Date(timeIntervalSince1970: 1_700_000_000))
        let cred = CodexCredentialObservation(
            accessToken: SecretString("test-access-token"),
            accountID: SecretString("acc_synthetic_test_account_0001"),
            authMode: "chatgpt"
        )
        let body = Data(#"""
        {"rate_limit": {"allowed": true, "limit_reached": false, "primary_window": {"used_percent": 0, "limit_window_seconds": 18000, "reset_after_seconds": 17999, "reset_at": 1700017999}, "secondary_window": {"used_percent": 30, "limit_window_seconds": 604800, "reset_after_seconds": 291654, "reset_at": 1700291654}}, "code_review_rate_limit": null, "additional_rate_limits": null}
        """#.utf8)
        let snapshotStore = InMemoryProviderSnapshotStore()
        let sampleLog = InMemoryUsageSampleLog()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let graph = try ProductionGraph(
            codexCredentialSource: GraphFakeCodexCredentialSource(credential: cred),
            codexTransport: GraphFakeCodexTransport(response: CodexUsageResponse(status: 200, body: body)),
            agyComposition: .disabled,
            stateStore: InMemoryProviderStateStore(),
            snapshotCache: snapshotStore,
            sampleLog: sampleLog,
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: diagnostics
        )

        await graph.coordinator.refresh(ProviderID.codex, intent: .scheduled)

        XCTAssertEqual(diagnostics.infoMessages.filter { $0.hasPrefix("[CODEX-D1]") }, [
            "[CODEX-D1] primary_window used_percent=0 reset_after_seconds=17999 json_reset_after_seconds=17999 "
                + "limit_window_seconds=18000 reset_at=1700017999 semantics=fixedBoundary; "
                + "secondary_window used_percent=30 reset_after_seconds=291654 json_reset_after_seconds=291654 "
                + "limit_window_seconds=604800 reset_at=1700291654 semantics=fixedBoundary"
                + " received_at=1700000000.000",
        ])
        let snapshot = try XCTUnwrap(snapshotStore.load(ProviderID.codex))
        let primary = try XCTUnwrap(snapshot.windows.first { $0.id.rawValue == "codex.primary" })
        XCTAssertEqual(primary.used, .zero)
        XCTAssertEqual(primary.semantics, .fixedBoundary)
        // The live check pairs the line with the history sample, so the sample must hold the same windows.
        let samples = sampleLog.samples.filter { $0.provider == ProviderID.codex }
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.outcome, UsageSample.liveOutcome)
        XCTAssertEqual(samples.first?.snapshot, snapshot)
    }

    func testGraphRegistersAntigravityWithFreeCostAndCorrectSource() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let graph = try ProductionGraph(
            agyComposition: makeFakeAgyComposition(),
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            diagnostics: diagnostics
        )

        let antigravityDesc = try XCTUnwrap(graph.registry.descriptors[ProviderID.antigravity])
        XCTAssertEqual(antigravityDesc.source.rawValue, "antigravity.local.quota-summary")
        XCTAssertEqual(antigravityDesc.cost, .free)
        XCTAssertEqual(antigravityDesc.pollInterval, 300)
        XCTAssertEqual(antigravityDesc.minimumInterval, 5)
    }

    // MARK: - Plain HTTP for Quota Finch's own agy child (plan 2026-12-17-agy-child-plain-http.md)

    private func antigravityClients(
        of graph: ProductionGraph
    ) throws -> (child: any AntigravityLoopbackClient, editor: any AntigravityLoopbackClient) {
        let reader = try XCTUnwrap(graph.registry.readers[ProviderID.antigravity] as? AntigravityUsageReader)
        let editorSource = try XCTUnwrap(reader.sources.compactMap { $0 as? AntigravityLoopbackSource }.first)
        return (graph.agySupervisor.loopbackClient, editorSource.loopbackClient)
    }

    /// T3a. With nothing injected, the child gets plain HTTP (`agy` 1.5.32) and the editor's source keeps HTTPS.
    func testGraphGivesAgyChildPlainHTTPAndEditorSourceHTTPS() throws {
        let graph = try ProductionGraph(
            agyComposition: makeFakeAgyComposition(),
            stateStore: InMemoryProviderStateStore(),
            snapshotCache: InMemoryProviderSnapshotStore(),
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: TestWallClock(Date(timeIntervalSince1970: 1_700_000_000)),
            diagnostics: GraphFakeRuntimeDiagnostics()
        )

        let clients = try antigravityClients(of: graph)
        XCTAssertEqual((clients.child as? AntigravityLoopbackHTTPClient)?.scheme, .http)
        XCTAssertEqual((clients.editor as? AntigravityLoopbackHTTPClient)?.scheme, .https)
    }

    /// T3b. A client injected for the editor reaches the editor's source only. The child keeps its own `.http` client.
    func testInjectedAntigravityClientNeverReachesAgyChild() throws {
        let injected = GraphFakeAntigravityLoopbackClient()
        let graph = try ProductionGraph(
            antigravityLoopbackClient: injected,
            agyComposition: makeFakeAgyComposition(),
            stateStore: InMemoryProviderStateStore(),
            snapshotCache: InMemoryProviderSnapshotStore(),
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: TestWallClock(Date(timeIntervalSince1970: 1_700_000_000)),
            diagnostics: GraphFakeRuntimeDiagnostics()
        )

        let clients = try antigravityClients(of: graph)
        XCTAssertEqual((clients.child as? AntigravityLoopbackHTTPClient)?.scheme, .http)
        XCTAssertTrue(clients.editor as AnyObject === injected)
    }

    func testRefreshAntigravityWithFakeCapabilitiesPersistsFourDecoderWindows() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let handle = ProcessHandle(pid: 12345, startTime: fixedNow, startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        let procEnum = GraphFakeProcessEnumerator(
            handles: [handle],
            csrfToken: SecretString("test-csrf-token"),
            alive: true
        )
        let portEnum = GraphFakePortEnumerator(ports: [4242])
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: true, quotaData: antigravityFixtureData)

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let graph = try ProductionGraph(
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: portEnum,
            antigravityLoopbackClient: loopback,
            agyComposition: makeFakeAgyComposition(),
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await graph.coordinator.refresh(ProviderID.antigravity, intent: .scheduled)

        let snapshot = try XCTUnwrap(snapshotStore.load(ProviderID.antigravity))
        XCTAssertEqual(snapshot.provider, ProviderID.antigravity)
        XCTAssertEqual(snapshot.source.rawValue, "antigravity.local.quota-summary")
        XCTAssertEqual(snapshot.windows.count, 4)

        let windowIDs = Set(snapshot.windows.map(\.id.rawValue))
        XCTAssertEqual(windowIDs, [
            "antigravity.gemini-5h",
            "antigravity.gemini-weekly",
            "antigravity.3p-5h",
            "antigravity.3p-weekly"
        ])
    }

    func testRefreshAntigravityWhenNotRunningSetsProviderNotRunningAndPreservesClaude() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let procEnum = GraphFakeProcessEnumerator(handles: [], csrfToken: nil, alive: false)
        let portEnum = GraphFakePortEnumerator(ports: [])
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: true, quotaData: antigravityFixtureData)

        let validClaudeBody = """
        {
            "five_hour": {
                "utilization": 25.0,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let token = SecretString("sk-ant-test-token")
        let cred = ObservedAccessCredential(accessToken: token, expiresAt: nil)
        let credSource = GraphFakeCredentialSource(credential: cred)
        let transport = GraphFakeTransport(response: ClaudeUsageResponse(status: 200, body: validClaudeBody))

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()

        // Seed a real Antigravity last-good snapshot before ProductionGraph initializes
        let seededReading = try AntigravityQuotaDecoder.decode(antigravityFixtureData)
        let seededSnapshot = ProviderSnapshot(
            provider: ProviderID.antigravity,
            reading: seededReading,
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            readAt: fixedNow
        )
        try snapshotStore.save(seededSnapshot)

        let diagnostics = GraphFakeRuntimeDiagnostics()

        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-source-empty-\(UUID().uuidString)")
        let loopbackSource = AntigravityLoopbackSource(
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: loopback,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: emptyDir),
            sleeper: sleeper
        )

        let graph = try ProductionGraph(
            credentialSource: credSource,
            transport: transport,
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: portEnum,
            antigravityLoopbackClient: loopback,
            agyComposition: makeFakeAgyComposition(sources: [loopbackSource]),
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // 1. Refresh Antigravity when not running
        await graph.coordinator.refresh(ProviderID.antigravity, intent: .scheduled)

        let statesAfterAntigravity = await graph.coordinator.states()
        XCTAssertEqual(statesAfterAntigravity[ProviderID.antigravity]?.status, .unavailable(.providerNotRunning))
        XCTAssertNil(statesAfterAntigravity[ProviderID.antigravity]?.lastGood, "Antigravity has retainsLastGoodOnFailure: false so lastGood must be cleared")
        XCTAssertEqual(loopback.probeCallCount, 0)
        XCTAssertEqual(loopback.quotaCallCount, 0)

        // 2. Claude remains independently refreshable
        await graph.coordinator.refresh(ProviderID.claude, intent: .scheduled)

        let statesAfterClaude = await graph.coordinator.states()
        XCTAssertEqual(statesAfterClaude[ProviderID.claude]?.status, .live)
        let claudeSnapshot = try XCTUnwrap(snapshotStore.load(ProviderID.claude))
        XCTAssertEqual(claudeSnapshot.windows.count, 1)
        XCTAssertEqual(claudeSnapshot.windows[0].used.used, 25.0)
    }

    func testObserverLogsWhenFDScanFindsZeroListeningSockets() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ProductionGraphTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        // Use our own live test process (which has FDs open, but no TCP listening sockets)
        let myPID = ProcessInfo.processInfo.processIdentifier
        let handle = ProcessHandle(
            pid: myPID,
            startTime: Date(),
            startTimeMicros: 1_000_000_000,
            executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        )
        let procEnum = GraphFakeProcessEnumerator(
            handles: [handle],
            csrfToken: SecretString("test-csrf-token"),
            alive: true
        )
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: false)

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()

        // Do not inject antigravityPortEnumerator: ProductionGraph will construct
        // DarwinListeningPortEnumerator wired with the concrete RuntimeLogSink observer.
        let graph = try ProductionGraph(
            logDirectory: tempDir,
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: nil,
            antigravityLoopbackClient: loopback,
            agyComposition: makeFakeAgyComposition(),
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: nil
        )

        await graph.coordinator.refresh(ProviderID.antigravity, intent: .scheduled)

        let logURL = tempDir.appendingPathComponent("agent.log")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
        let logContent = try String(contentsOf: logURL, encoding: .utf8)

        // Find all INFO log lines
        let infoLines = logContent.components(separatedBy: "\n").filter { $0.contains("[INFO]") }
        XCTAssertEqual(infoLines.count, 1, "Expected exactly one [INFO] line in agent.log, found: \(infoLines)")
        guard let infoLine = infoLines.first else { return }

        // Assert the exact honest log line content after the timestamp bracket
        guard let infoBracketRange = infoLine.range(of: "] [INFO] ") else {
            XCTFail("Log line missing '] [INFO] ': \(infoLine)")
            return
        }
        let loggedMessage = String(infoLine[infoBracketRange.upperBound...])
        let expectedMessage = "Antigravity process inspection: completed scan with zero listening sockets for pid \(myPID) (language_server)"
        XCTAssertEqual(
            loggedMessage,
            expectedMessage,
            "Logged info message must exactly equal '\(expectedMessage)', got '\(loggedMessage)'"
        )
    }

    func testObserverLogsIgnoredListeners() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ProductionGraphTests-ignored-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let listenSock = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard listenSock >= 0 else {
            return XCTFail("Failed to create IPv6 socket")
        }
        defer { Darwin.close(listenSock) }

        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = 0
        sin6.sin6_addr = in6addr_loopback
        let bindRes = withUnsafePointer(to: &sin6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(listenSock, saPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(listenSock, 5) == 0 else {
            return XCTFail("IPv6 bind/listen failed: \(errno)")
        }

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let myPID = ProcessInfo.processInfo.processIdentifier
        let handle = ProcessHandle(
            pid: myPID,
            startTime: Date(),
            startTimeMicros: 1_000_000_000,
            executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        )
        let procEnum = GraphFakeProcessEnumerator(
            handles: [handle],
            csrfToken: SecretString("test-csrf-token"),
            alive: true
        )
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: false)

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()

        let graph = try ProductionGraph(
            logDirectory: tempDir,
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: nil,
            antigravityLoopbackClient: loopback,
            agyComposition: makeFakeAgyComposition(),
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: nil
        )

        await graph.coordinator.refresh(ProviderID.antigravity, intent: .scheduled)

        let logURL = tempDir.appendingPathComponent("agent.log")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
        let logContent = try String(contentsOf: logURL, encoding: .utf8)

        let infoLines = logContent.components(separatedBy: "\n").filter { $0.contains("[INFO]") }
        XCTAssertEqual(infoLines.count, 1, "Expected exactly one [INFO] line in agent.log, found: \(infoLines)")
        guard let infoLine = infoLines.first else { return }

        XCTAssertTrue(
            infoLine.contains("0 listener(s) on 127.0.0.1, 1 ignored"),
            "Expected ignored-listener log line, got: \(infoLine)"
        )
        XCTAssertFalse(
            logContent.contains("zero listening sockets"),
            "Must not log 'zero listening sockets' when a listener was ignored: \(logContent)"
        )
    }

    func testObserverLogsToInjectedNonLogSinkRuntimeDiagnosticsWhenFDScanFindsZeroListeningSockets() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        // Use our own live test process (which has FDs open, but no TCP listening sockets)
        let myPID = ProcessInfo.processInfo.processIdentifier
        let handle = ProcessHandle(
            pid: myPID,
            startTime: Date(),
            startTimeMicros: 1_000_000_000,
            executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        )
        let procEnum = GraphFakeProcessEnumerator(
            handles: [handle],
            csrfToken: SecretString("test-csrf-token"),
            alive: true
        )
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: false)

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        // Do not inject antigravityPortEnumerator: ProductionGraph will construct
        // DarwinListeningPortEnumerator wired with the observer calling actualDiagnostics.logInfo.
        let graph = try ProductionGraph(
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: nil,
            antigravityLoopbackClient: loopback,
            agyComposition: makeFakeAgyComposition(),
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await graph.coordinator.refresh(ProviderID.antigravity, intent: .scheduled)

        let expectedMessage = "Antigravity process inspection: completed scan with zero listening sockets for pid \(myPID) (language_server)"
        XCTAssertEqual(
            diagnostics.infoMessages,
            [expectedMessage],
            "Injected non-RuntimeLogSink RuntimeDiagnostics must receive exact info log message"
        )
    }

    func testGraphPropagatesInjectedSleeperToAntigravityUsageReader() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let recordingSleeper = GraphRecordingSleeper()

        let handle = ProcessHandle(pid: 12345, startTime: fixedNow, startTimeMicros: 1_000_000_000, executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        let procEnum = GraphFakeProcessEnumerator(
            handles: [handle],
            csrfToken: SecretString("test-csrf-token"),
            alive: true
        )
        let portEnum = GraphFakePortEnumerator(ports: [4242])
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: true, quotaData: antigravityFixtureData)

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let graph = try ProductionGraph(
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: portEnum,
            antigravityLoopbackClient: loopback,
            agyComposition: makeFakeAgyComposition(),
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: recordingSleeper,
            diagnostics: diagnostics
        )

        await graph.coordinator.refresh(ProviderID.antigravity, intent: .scheduled)

        let durations = recordingSleeper.sleepDurations
        XCTAssertTrue(
            durations.contains(.seconds(15)),
            "Injected sleeper must receive the 15-second discovery timeout from AntigravityUsageReader, recorded durations: \(durations)"
        )
        XCTAssertTrue(
            durations.contains(.seconds(20)),
            "Injected sleeper must receive the 20-second timeout from UsageCoordinator, recorded durations: \(durations)"
        )
    }

    func testProductionGraphComponentsWiresOnUnrecordedProcessToDiagnostics() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let binaryURL = tempDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\nexit 0\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let unrecordedHandle = ProcessHandle(
            pid: 7777,
            startTime: fixedNow,
            startTimeMicros: 1000,
            executablePath: canonicalPath
        )

        final class UnrecordedProcessEnumerator: ProcessEnumerator, @unchecked Sendable {
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                if path == handle.executablePath {
                    return [handle]
                }
                return []
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
            func isAlive(_ process: ProcessHandle) throws -> Bool { true }
        }

        let procEnum = UnrecordedProcessEnumerator(handle: unrecordedHandle)
        let portEnum = GraphFakePortEnumerator(ports: [])
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: false, quotaData: Data())

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = GraphFakeProcessLauncher()
        let store = GraphFakeChildOwnershipStore()

        // .components composition without supplying a supervisor
        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-comp-empty-\(UUID().uuidString)")
        let agyComposition: AntigravityComposition = .components(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: emptyDir),
            supervisor: nil,
            sources: nil
        )

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let graph = try ProductionGraph(
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: portEnum,
            antigravityLoopbackClient: loopback,
            agyComposition: agyComposition,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await graph.coordinator.refresh(ProviderID.antigravity, intent: .scheduled)

        let unrecordedEvents = diagnostics.events.filter { event in
            guard case .failure(let provider, let reason, let detail) = event else { return false }
            return provider == .antigravity && reason == .unrecordedProcessDetected && detail?.contains("7777") == true
        }

        XCTAssertEqual(
            unrecordedEvents.count,
            1,
            "ProductionGraph .components must wire onUnrecordedProcess to record .failure(.antigravity, reason: .unrecordedProcessDetected). Recorded events: \(diagnostics.events)"
        )
    }

    /// R4: Proves that .disabled composition wires onCleanupFailure to diagnostics on shutdown
    /// when an ownership record left behind by an earlier enabled run fails cleanup.
    /// v1.3 Settings, slice 1, Task 4: the graph reads the stored selection before the coordinator exists.
    /// A green status-item suite proves nothing if production never passes the selection in.
    func testGraphAppliesStoredProviderSelectionAtLaunch() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-selection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        scratch.defaults.set(["codex", "antigravity"], forKey: ProviderSelectionSetting.offKey)
        ProviderSelectionSetting.writeOnPending([.claude], to: scratch.defaults)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

        let graph = try ProductionGraph(
            userDefaults: scratch.defaults,
            storageDirectory: tempDir,
            agyComposition: .disabled,
            stateStore: InMemoryProviderStateStore(),
            snapshotCache: InMemoryProviderSnapshotStore(),
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: TestWallClock(fixedNow),
            sleeper: TestSleeper(),
            diagnostics: GraphFakeRuntimeDiagnostics()
        )

        let codexResult = await graph.coordinator.refreshOne(.codex, intent: .userInitiated)
        guard case .denied(.providerOff, _) = codexResult else {
            return XCTFail("Codex was stored off, got \(codexResult)")
        }
        do {
            _ = try await graph.agySupervisor.read()
            XCTFail("Antigravity starts off, so its supervisor must refuse before any work")
        } catch is CancellationError {
        }
        XCTAssertEqual(ProviderSelectionSetting.readOnPending(scratch.defaults, registered: [.claude, .codex, .antigravity]), [])
        XCTAssertEqual(ProviderSelectionSetting.readOnSince(scratch.defaults, registered: [.claude, .codex, .antigravity]),
                       [.claude: fixedNow])
        XCTAssertEqual((graph.switchLog as? FileProviderSwitchLog)?.directory, tempDir)
    }

    func testDisabledAgyCompositionReportsCleanupFailureOnShutdownWhenOwnershipRecordPresent() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-agy-disabled-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stateDir = tempDir.appendingPathComponent("state")
        let ownershipStore = AgyChildOwnershipStore(directory: stateDir)
        let record = AgyChildRecord(
            pid: 8888,
            startTimeMicros: 1000,
            executablePath: "/dev/null/agy"
        )
        try ownershipStore.save(record)

        final class FailingProcessEnumerator: ProcessEnumerator, Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                throw ReadFailure.transport("Process table inspection failed")
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
            func isAlive(_ process: ProcessHandle) throws -> Bool { false }
        }

        let diagnostics = GraphFakeRuntimeDiagnostics()
        let procEnum = FailingProcessEnumerator()
        let portEnum = GraphFakePortEnumerator(ports: [])
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: false, quotaData: Data())
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let graph = try ProductionGraph(
            storageDirectory: tempDir,
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: portEnum,
            antigravityLoopbackClient: loopback,
            agyComposition: .disabled,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await graph.agySupervisor.shutdown()

        let cleanupFailures = diagnostics.events.filter { event in
            guard case .failure(let provider, let reason, let detail) = event else { return false }
            return provider == .antigravity && reason == .cleanupFailed && detail?.contains("8888") == true
        }

        XCTAssertEqual(
            cleanupFailures.count,
            1,
            "ProductionGraph .disabled must wire onCleanupFailure to record .failure(.antigravity, reason: .cleanupFailed) on shutdown. Recorded events: \(diagnostics.events)"
        )
    }

    func testProductionGraphComponentsWiresOnPortDiagnosticToLogInfo() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-d4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let binaryURL = tempDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\nexit 0\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

        let handle = ProcessHandle(
            pid: 9001,
            startTime: fixedNow,
            startTimeMicros: 1000,
            executablePath: canonicalPath
        )

        final class D4ProcessEnumerator: ProcessEnumerator, @unchecked Sendable {
            let handle: ProcessHandle
            var alive = true
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                if path == handle.executablePath && alive { return [handle] }
                return []
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
            func isAlive(_ process: ProcessHandle) throws -> Bool { alive }
        }

        let procEnum = D4ProcessEnumerator(handle: handle)
        let portEnum = GraphFakePortEnumerator(ports: [50001, 50002])

        let validJSON = """
        {
          "response": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "buckets": [
                  {
                    "bucketId": "gemini-weekly",
                    "displayName": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remainingFraction": 0.95,
                    "resetTime": "2026-08-25T00:42:22Z"
                  },
                  {
                    "bucketId": "gemini-5h",
                    "displayName": "Five Hour Limit Remaining",
                    "window": "5h",
                    "remainingFraction": 0.97,
                    "resetTime": "2026-08-21T05:29:20Z"
                  }
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {
                    "bucketId": "3p-weekly",
                    "displayName": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remainingFraction": 1.0,
                    "resetTime": "2026-08-28T00:36:04Z"
                  },
                  {
                    "bucketId": "3p-5h",
                    "displayName": "Five Hour Limit Remaining",
                    "window": "5h",
                    "remainingFraction": 1.0,
                    "resetTime": "2026-08-21T05:36:04Z"
                  }
                ]
              }
            ]
          }
        }
        """.data(using: .utf8)!

        final class D4DiagnosticLoopbackClient: AntigravityLoopbackClient, @unchecked Sendable {
            let validJSON: Data
            private let lock = NSLock()
            private var _quotaCalls = 0
            var quotaCalls: Int {
                lock.lock()
                defer { lock.unlock() }
                return _quotaCalls
            }
            init(validJSON: Data) { self.validJSON = validJSON }
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                lock.lock()
                _quotaCalls += 1
                lock.unlock()
                if port == 50001 {
                    onNetworkErrorCode?(-1004)
                    throw ReadFailure.transport("Connection refused")
                }
                return validJSON
            }
        }

        let loopback = D4DiagnosticLoopbackClient(validJSON: validJSON)
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        final class D4ProcessLauncher: AgyProcessLaunching, @unchecked Sendable {
            let child: AgyLaunchedChild
            init(child: AgyLaunchedChild) { self.child = child }
            func launch(
                request: AgyLaunchRequest,
                resolver: AgyBinaryResolver,
                processEnumerator: any ProcessEnumerator
            ) throws -> AgyLaunchedChild {
                child
            }
        }

        let launchedChild = AgyLaunchedChild(
            handle: handle,
            masterFD: 55,
            readFn: { _, _, _ in 0 },
            closeFn: { _ in 0 },
            errnoProvider: { 0 }
        )
        let launcher = D4ProcessLauncher(child: launchedChild)
        let store = GraphFakeChildOwnershipStore()
        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-d4-empty-\(UUID().uuidString)")

        let agyComposition: AntigravityComposition = .components(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: emptyDir),
            supervisor: nil,
            sources: nil
        )

        let diagnostics = GraphFakeRuntimeDiagnostics()
        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()

        let graph = try ProductionGraph(
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: portEnum,
            antigravityLoopbackClient: loopback,
            agyChildLoopbackClient: loopback,
            agyComposition: agyComposition,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            diagnostics: diagnostics
        )

        do {
            _ = try await graph.agySupervisor.read()
        } catch {
            // May fail or succeed
        }
        // The launcher above succeeds, so the child's client sends real requests. Without the fake they would go to
        // 127.0.0.1:50001 and 50002, and a refused connection there also reports -1004 (stage review S1, 17 Dec 2026).
        XCTAssertGreaterThan(loopback.quotaCalls, 0, "The child must use the injected fake, not a real client")
        procEnum.alive = false
        await graph.agySupervisor.shutdown()

        let summaries = diagnostics.infoMessages.filter { $0.contains("[AGY-PORT-FAILURES]") }
        XCTAssertEqual(
            summaries.count, 1,
            "ProductionGraph .components must wire onPortDiagnostic to actualDiagnostics.logInfo. Recorded infoMessages: \(diagnostics.infoMessages)"
        )
        XCTAssertTrue(
            summaries.first?.contains("port=50001,kind=transport,url=-1004") == true,
            "Emitted summary must contain port failure record: \(summaries)"
        )
    }

    @MainActor
    func testProductionCompositionSharedSleepStateDrivesAdmissionAndRecovery() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let procEnum = GraphFakeProcessEnumerator(handles: [], csrfToken: nil, alive: false)
        let portEnum = GraphFakePortEnumerator(ports: [])
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: false, quotaData: Data())

        let validClaudeBody = """
        {
            "five_hour": {
                "utilization": 25.0,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let token = SecretString("sk-ant-test-token")
        let cred = ObservedAccessCredential(accessToken: token, expiresAt: nil)
        let credSource = GraphFakeCredentialSource(credential: cred)
        let transport = GraphFakeTransport(response: ClaudeUsageResponse(status: 200, body: validClaudeBody))

        let codexCred = CodexCredentialObservation(
            accessToken: SecretString("test-access-token"),
            accountID: SecretString("acc_synthetic_test_account_0001"),
            authMode: "chatgpt"
        )
        let codexCredSource = GraphFakeCodexCredentialSource(credential: codexCred)
        let codexTransport = GraphFakeCodexTransport(response: CodexUsageResponse(status: 200, body: codexFixtureData))

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let sleepState = SystemSleepState() // default awake

        let graph = try ProductionGraph(
            credentialSource: credSource,
            transport: transport,
            codexCredentialSource: codexCredSource,
            codexTransport: codexTransport,
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: portEnum,
            antigravityLoopbackClient: loopback,
            agyComposition: makeFakeAgyComposition(),
            systemSleepState: sleepState,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let notificationCenter = NotificationCenter()
        let statusItem = CoordinatorStatusItem(
            coordinator: graph.coordinator,
            registry: graph.registry,
            clock: clock,
            sleeper: sleeper,
            notificationCenter: notificationCenter,
            systemSleepState: graph.systemSleepState,
            createStatusItem: false,
            startTimer: false,
            startObservation: true
        )

        // 1. Initial kickoff with default awake: reads admitted and completed for all 3 providers
        let allProviders: Set<ProviderID> = [.claude, .antigravity, .codex]
        for _ in 0..<100 {
            let scheduledAdmitted = Set(diagnostics.events.compactMap { event -> ProviderID? in
                if case let .automaticReadAdmission(provider, intent, allowed) = event,
                   intent == .scheduled, allowed {
                    return provider
                }
                return nil
            })
            let allCompleted = allProviders.allSatisfy { p in
                statusItem.currentStates[p]?.lastCompleted != nil && statusItem.currentStates[p]?.flight == nil
            }
            if allProviders.isSubset(of: scheduledAdmitted) && allCompleted && transport.callCount >= 1 && codexTransport.requestCallCount >= 1 {
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let scheduledAdmitted = Set(diagnostics.events.compactMap { event -> ProviderID? in
            if case let .automaticReadAdmission(provider, intent, allowed) = event,
               intent == .scheduled, allowed {
                return provider
            }
            return nil
        })
        XCTAssertTrue(allProviders.isSubset(of: scheduledAdmitted), "Initial kickoff while awake must admit scheduled reads for all 3 providers")
        for provider in allProviders {
            let state = statusItem.currentStates[provider]
            XCTAssertNotNil(state?.lastCompleted, "Admitted startup flight for \(provider) must be completed before sleep")
            XCTAssertNil(state?.flight, "Startup flight for \(provider) must be cleared upon completion")
        }
        XCTAssertGreaterThanOrEqual(transport.callCount, 1, "Claude read must be admitted during kickoff")
        XCTAssertGreaterThanOrEqual(codexTransport.requestCallCount, 1, "Codex read must be admitted during kickoff")

        // 2. Inject willSleepNotification: shared state transitions to sleeping
        notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(sleepState.automaticReadsAllowed)

        let claudeCallsBefore = transport.callCount
        let codexCallsBefore = codexTransport.requestCallCount

        // Scheduled tick deferred
        await statusItem.performTimerTick()
        XCTAssertEqual(transport.callCount, claudeCallsBefore, "Scheduled tick while sleeping must be deferred")
        XCTAssertEqual(codexTransport.requestCallCount, codexCallsBefore, "Codex scheduled tick while sleeping must be deferred")

        // Network recovery deferred and cleared
        statusItem.refreshAfterConnectivityGap(for: .claude)
        // Wait for recovery task to run and defer
        for _ in 0..<50 {
            if !statusItem.isRecoveryPending(for: .claude) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(statusItem.isRecoveryPending(for: .claude))
        XCTAssertEqual(transport.callCount, claudeCallsBefore, "Recovery while sleeping must be deferred without reading")

        // 3. Inject didWakeNotification: transitions to awake, triggers wake recovery which reads successfully
        // Advance clock past minimum interval (60s for Claude)
        clock.advance(by: 61)
        notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(sleepState.automaticReadsAllowed)

        for _ in 0..<100 {
            if transport.callCount > claudeCallsBefore { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(transport.callCount, claudeCallsBefore + 1, "Did-wake recovery must read successfully after awake transition")
    }

    @MainActor
    func testProductionCompositionPreSeededSleepingSuppressesKickoff() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let procEnum = GraphFakeProcessEnumerator(handles: [], csrfToken: nil, alive: false)
        let portEnum = GraphFakePortEnumerator(ports: [])
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: false, quotaData: Data())

        let validClaudeBody = """
        {
            "five_hour": {
                "utilization": 25.0,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let token = SecretString("sk-ant-test-token")
        let cred = ObservedAccessCredential(accessToken: token, expiresAt: nil)
        let credSource = GraphFakeCredentialSource(credential: cred)
        let transport = GraphFakeTransport(response: ClaudeUsageResponse(status: 200, body: validClaudeBody))

        let codexCred = CodexCredentialObservation(
            accessToken: SecretString("test-access-token"),
            accountID: SecretString("acc_synthetic_test_account_0001"),
            authMode: "chatgpt"
        )
        let codexCredSource = GraphFakeCodexCredentialSource(credential: codexCred)
        let codexTransport = GraphFakeCodexTransport(response: CodexUsageResponse(status: 200, body: codexFixtureData))

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()

        let sleepState = SystemSleepState(initiallySleeping: true)

        let graph = try ProductionGraph(
            credentialSource: credSource,
            transport: transport,
            codexCredentialSource: codexCredSource,
            codexTransport: codexTransport,
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: portEnum,
            antigravityLoopbackClient: loopback,
            agyComposition: makeFakeAgyComposition(),
            systemSleepState: sleepState,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let notificationCenter = NotificationCenter()
        let statusItem = CoordinatorStatusItem(
            coordinator: graph.coordinator,
            registry: graph.registry,
            clock: clock,
            sleeper: sleeper,
            notificationCenter: notificationCenter,
            systemSleepState: graph.systemSleepState,
            createStatusItem: false,
            startTimer: false,
            startObservation: true
        )
        _ = statusItem

        // Wait boundedly for all 3 scheduled deferrals
        let allProviders: Set<ProviderID> = [.claude, .antigravity, .codex]
        for _ in 0..<100 {
            let scheduledDeferred = Set(diagnostics.events.compactMap { event -> ProviderID? in
                if case let .automaticReadAdmission(provider, intent, allowed) = event,
                   intent == .scheduled, !allowed {
                    return provider
                }
                return nil
            })
            if allProviders.isSubset(of: scheduledDeferred) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let scheduledDeferred = Set(diagnostics.events.compactMap { event -> ProviderID? in
            if case let .automaticReadAdmission(provider, intent, allowed) = event,
               intent == .scheduled, !allowed {
                return provider
            }
            return nil
        })
        XCTAssertTrue(allProviders.isSubset(of: scheduledDeferred), "Pre-seeded sleeping kickoff must defer scheduled reads for all 3 providers")
        XCTAssertEqual(transport.callCount, 0, "Pre-seeded sleeping state must not execute Claude reads")
        XCTAssertEqual(codexTransport.requestCallCount, 0, "Pre-seeded sleeping state must not execute Codex reads")
    }

    // Test 11: Declare its own tempDir, create it, and defer its removal. Build a graph with fake Codex capabilities
    // (as in testRefreshCodexWithFakeCapabilitiesPersistsTwoDecoderWindows, :397) and
    // sampleLog: FileUsageSampleLog(directory: tempDir/history). Refresh Codex. Assert exactly one file
    // with XCTAssertEqual(files.count, 1), and guard before indexing it. Its one line has outcome == "live"
    // and two windows.
    func testRefreshCodexWithHistoryLogPersistsOneLiveRecord() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-test11-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let cred = CodexCredentialObservation(
            accessToken: SecretString("test-access-token"),
            accountID: SecretString("acc_synthetic_test_account_0001"),
            authMode: "chatgpt"
        )
        let credSource = GraphFakeCodexCredentialSource(credential: cred)
        let transport = GraphFakeCodexTransport(response: CodexUsageResponse(status: 200, body: codexFixtureData))

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()
        let historyDir = tempDir.appendingPathComponent("history")
        let sampleLog = FileUsageSampleLog(directory: historyDir)

        let graph = try ProductionGraph(
            codexCredentialSource: credSource,
            codexTransport: transport,
            agyComposition: .disabled,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: sampleLog,
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await graph.coordinator.refresh(ProviderID.codex, intent: .scheduled)

        let files = (try? FileManager.default.contentsOfDirectory(atPath: historyDir.path)) ?? []
        XCTAssertEqual(files.count, 1, "Expected exactly one sample file in history directory")
        guard files.count == 1 else { return }

        let fileURL = historyDir.appendingPathComponent(files[0])
        let content = try String(contentsOf: fileURL, encoding: .utf8)
        let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 1)
        guard let firstLine = lines.first else { return }

        let decoder = CacheCoding.decoder()
        let sample = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(firstLine.utf8)), "Line must decode as UsageSample")
        XCTAssertEqual(sample.outcome, "live")
        XCTAssertEqual(sample.snapshot?.windows.count, 2)
    }

    // Test 17: A graph whose history path is occupied by a regular file constructs normally.
    // A Codex refresh completes .live, and diagnostics contain .sampleWriteFailed.
    func testGraphConstructsNormallyWhenHistoryPathOccupiedByFileAndRefreshEmitsSampleWriteFailed() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-test17-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let historyOccupiedFile = tempDir.appendingPathComponent("history")
        try "I am a regular file blocking history directory".write(to: historyOccupiedFile, atomically: true, encoding: .utf8)

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let cred = CodexCredentialObservation(
            accessToken: SecretString("test-access-token"),
            accountID: SecretString("acc_synthetic_test_account_0001"),
            authMode: "chatgpt"
        )
        let credSource = GraphFakeCodexCredentialSource(credential: cred)
        let transport = GraphFakeCodexTransport(response: CodexUsageResponse(status: 200, body: codexFixtureData))

        let stateStore = InMemoryProviderStateStore()
        let snapshotStore = InMemoryProviderSnapshotStore()
        let diagnostics = GraphFakeRuntimeDiagnostics()
        let sampleLog = FileUsageSampleLog(directory: historyOccupiedFile)

        let graph = try ProductionGraph(
            codexCredentialSource: credSource,
            codexTransport: transport,
            agyComposition: .disabled,
            stateStore: stateStore,
            snapshotCache: snapshotStore,
            sampleLog: sampleLog,
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await graph.coordinator.refresh(ProviderID.codex, intent: .scheduled)

        let states = await graph.coordinator.states()
        XCTAssertEqual(states[.codex]?.status, .live)
        XCTAssertNotNil(snapshotStore.load(.codex))

        let writeFailed = diagnostics.events.contains { event in
            guard case .failure(let provider, let reason, _) = event else { return false }
            return provider == .codex && reason == .sampleWriteFailed
        }
        XCTAssertTrue(writeFailed, "Diagnostics must contain .sampleWriteFailed for .codex")
    }

    func testComponentsCompositionUsesSuppliedDiscoveryReader() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("pg-discovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(tempDir.path, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fixedNow = ISO8601DateFormatter().date(from: "2026-08-21T04:29:20Z")!
        let clock = TestWallClock(fixedNow)
        let sleeper = TestSleeper()

        let recordToken = "0f3c2a1e-9b8d-4c7a-8e6f-5d4c3b2a1f0e"
        let recordURL = tempDir.appendingPathComponent("hub_1.json")
        let recordData = try JSONSerialization.data(withJSONObject: [
            "pid": 12345,
            "httpsPort": 57234,
            "csrfToken": recordToken
        ])
        try recordData.write(to: recordURL)
        try FileManager.default.setAttributes([.modificationDate: fixedNow.addingTimeInterval(1)], ofItemAtPath: recordURL.path)
        XCTAssertEqual(chmod(recordURL.path, 0o600), 0)

        let handle = ProcessHandle(
            pid: 12345,
            startTime: fixedNow,
            startTimeMicros: 1_000_000_000,
            executablePath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        )
        let procEnum = GraphFakeProcessEnumerator(handles: [handle], csrfToken: nil, alive: true)
        let portEnum = GraphFakePortEnumerator(ports: [57234])
        let loopback = GraphFakeAntigravityLoopbackClient(probeResult: false, quotaData: antigravityFixtureData)

        let agyComposition: AntigravityComposition = .components(
            resolver: AgyBinaryResolver(injectedExecutablePath: "/dev/null/nonexistent", searchPaths: []),
            launcher: GraphFakeProcessLauncher(),
            ownershipStore: GraphFakeChildOwnershipStore(),
            discoveryFileReader: AntigravityDiscoveryFileReader(directory: tempDir),
            supervisor: nil,
            sources: nil
        )

        let snapshotStore = InMemoryProviderSnapshotStore()
        let graph = try ProductionGraph(
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: portEnum,
            antigravityLoopbackClient: loopback,
            agyComposition: agyComposition,
            stateStore: InMemoryProviderStateStore(),
            snapshotCache: snapshotStore,
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: GraphFakeRuntimeDiagnostics()
        )

        await graph.coordinator.refresh(ProviderID.antigravity, intent: .scheduled)

        XCTAssertEqual(loopback.probeCallCount, 0)
        XCTAssertEqual(loopback.quotaCallCount, 1)
        XCTAssertEqual(loopback.quotaPorts, [57234])
        XCTAssertEqual(loopback.quotaTokens.first??.reveal(), recordToken)
        let snapshot = try XCTUnwrap(snapshotStore.load(ProviderID.antigravity))
        XCTAssertEqual(snapshot.source.rawValue, "antigravity.local.quota-summary")
    }
}
