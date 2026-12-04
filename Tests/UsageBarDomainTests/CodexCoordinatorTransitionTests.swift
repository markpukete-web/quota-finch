import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

private final class TransitionFakeCredentialSource: CodexCredentialSource, @unchecked Sendable {
    private var responses: [Result<CodexCredentialObservation, Error>]

    init(credentials: [CodexCredentialObservation]) {
        self.responses = credentials.map { .success($0) }
    }

    func currentCredential(intent: Intent) throws -> CodexCredentialObservation {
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

private final class TransitionFakeTransport: CodexUsageTransport, @unchecked Sendable {
    private var responses: [Result<CodexUsageResponse, Error>]
    var resetHandler: ((SecretString, SecretString) async throws -> CodexUsageResponse)?
    var resetResponses: [Result<CodexUsageResponse, Error>] = []

    init(responses: [CodexUsageResponse]) {
        self.responses = responses.map { .success($0) }
    }

    func getUsage(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse {
        guard !responses.isEmpty else {
            return CodexUsageResponse(status: 500, body: Data())
        }
        let next = responses.removeFirst()
        switch next {
        case .success(let resp): return resp
        case .failure(let err): throw err
        }
    }

    func getResetCredits(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse {
        if let resetHandler {
            return try await resetHandler(bearer, accountID)
        }
        if !resetResponses.isEmpty {
            let next = resetResponses.removeFirst()
            switch next {
            case .success(let resp): return resp
            case .failure(let err): throw err
            }
        }
        return CodexUsageResponse(status: 200, body: Data(#"{"credits":[],"available_count":0}"#.utf8))
    }
}

final class CodexCoordinatorTransitionTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("codex-transition-test-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var baseFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-oauth-usage.json")
        return try! Data(contentsOf: url)
    }

    private var twoPoolsFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-oauth-usage-additional-limits.json")
        return try! Data(contentsOf: url)
    }

    private var multipleLimitsFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-oauth-usage-multiple-limits.json")
        return try! Data(contentsOf: url)
    }

    private func makeCredential() -> CodexCredentialObservation {
        CodexCredentialObservation(
            accessToken: SecretString("tok-synthetic-test-token"),
            accountID: SecretString("acc_synthetic_test_account_0001"),
            authMode: "chatgpt"
        )
    }

    func testTwoPoolsBecomingOneRemovesDepartedPoolFromCurrentAndPersistedState() async throws {
        let cache = try FileSnapshotCache(directory: tempDir)
        let stateStore = RecordingProviderStateStore()
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let credSource = TransitionFakeCredentialSource(credentials: [makeCredential()])
        let transport = TransitionFakeTransport(responses: [
            CodexUsageResponse(status: 200, body: twoPoolsFixtureData),
            CodexUsageResponse(status: 200, body: baseFixtureData)
        ])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: cache,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // Refresh 1: Two pools
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states1 = await coordinator.states()
        let state1 = try XCTUnwrap(states1[.codex])
        let snapshot1: ProviderSnapshot = try XCTUnwrap(state1.lastGood)
        XCTAssertEqual(state1.status, .live)
        XCTAssertEqual(snapshot1.pools.count, 2)
        XCTAssertEqual(snapshot1.windows.count, 3)
        XCTAssertTrue(snapshot1.pools.contains { $0.pool.rawValue == "codex.base-model-inference" })

        let cached1: ProviderSnapshot = try XCTUnwrap(cache.load(.codex))
        XCTAssertEqual(cached1.pools.count, 2)
        XCTAssertEqual(cached1.windows.count, 3)

        // Advance wall clock past minimumInterval floor
        wallClock.advance(by: 35)

        // Refresh 2: One pool (base-model-inference departed)
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states2 = await coordinator.states()
        let state2 = try XCTUnwrap(states2[.codex])
        let snapshot2: ProviderSnapshot = try XCTUnwrap(state2.lastGood)
        XCTAssertEqual(state2.status, .live)
        XCTAssertEqual(snapshot2.pools.count, 1)
        XCTAssertEqual(snapshot2.windows.count, 2)
        XCTAssertEqual(snapshot2.pools[0].pool.rawValue, "codex.subscription")
        XCTAssertFalse(snapshot2.pools.contains { $0.pool.rawValue == "codex.base-model-inference" })
        XCTAssertFalse(snapshot2.windows.contains { $0.pool.rawValue == "codex.base-model-inference" })

        // Reload fresh from disk via FileSnapshotCache API
        let reloaded = try FileSnapshotCache(directory: tempDir)
        let cached2: ProviderSnapshot = try XCTUnwrap(reloaded.load(.codex))
        XCTAssertEqual(cached2.pools.count, 1)
        XCTAssertEqual(cached2.windows.count, 2)
        XCTAssertEqual(cached2.pools[0].pool.rawValue, "codex.subscription")
        XCTAssertFalse(cached2.pools.contains { $0.pool.rawValue == "codex.base-model-inference" })
        XCTAssertFalse(cached2.windows.contains { $0.pool.rawValue == "codex.base-model-inference" })
    }

    func testOneToManyToOneSequenceWithDiskReloadAndGenericPoolRemovalRetainingMalformedNextLastGood() async throws {
        let cache = try FileSnapshotCache(directory: tempDir)
        let stateStore = RecordingProviderStateStore()
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let credSource = TransitionFakeCredentialSource(credentials: [makeCredential()])
        let transport = TransitionFakeTransport(responses: [
            CodexUsageResponse(status: 200, body: baseFixtureData),
            CodexUsageResponse(status: 200, body: multipleLimitsFixtureData),
            CodexUsageResponse(status: 200, body: baseFixtureData),
            CodexUsageResponse(status: 200, body: "{\"rate_limit\": \"corrupt\"}".data(using: .utf8)!)
        ])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: cache,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let sparkPoolID = "codex.extra.d62616d234d82d5e7e4593f3112e1eefe54104f9"
        let sparkSessionWindowID = "codex.extra.d62616d234d82d5e7e4593f3112e1eefe54104f9.session"
        let sparkWeeklyWindowID = "codex.extra.d62616d234d82d5e7e4593f3112e1eefe54104f9.weekly"
        let reservePoolID = "codex.base-model-inference"
        let reserveWeeklyWindowID = "codex.base-model-inference.weekly"

        // -------------------------------------------------------------
        // Step 1: 1 pool (base subscription)
        // -------------------------------------------------------------
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states1 = await coordinator.states()
        let state1 = try XCTUnwrap(states1[.codex])
        let snapshot1: ProviderSnapshot = try XCTUnwrap(state1.lastGood)
        XCTAssertEqual(state1.status, .live)
        XCTAssertEqual(snapshot1.pools.count, 1)
        XCTAssertEqual(snapshot1.pools[0].pool.rawValue, "codex.subscription")
        XCTAssertEqual(snapshot1.pools[0].displayName, "Codex subscription")
        XCTAssertEqual(snapshot1.windows.count, 2)

        let step1Primary = try XCTUnwrap(snapshot1.windows.first { $0.id.rawValue == "codex.primary" })
        XCTAssertEqual(step1Primary.pool.rawValue, "codex.subscription")
        XCTAssertEqual(step1Primary.period, .session)
        XCTAssertEqual(step1Primary.used.used, 74.0)
        XCTAssertEqual(step1Primary.resetsAt, Date(timeIntervalSince1970: 1787762376))

        let step1Secondary = try XCTUnwrap(snapshot1.windows.first { $0.id.rawValue == "codex.secondary" })
        XCTAssertEqual(step1Secondary.pool.rawValue, "codex.subscription")
        XCTAssertEqual(step1Secondary.period, .weekly)
        XCTAssertEqual(step1Secondary.used.used, 13.0)
        XCTAssertEqual(step1Secondary.resetsAt, Date(timeIntervalSince1970: 1788271928))

        // Reload fresh from disk via FileSnapshotCache
        let reloaded1 = try FileSnapshotCache(directory: tempDir)
        let cached1: ProviderSnapshot = try XCTUnwrap(reloaded1.load(.codex))
        XCTAssertEqual(cached1.pools.count, 1)
        XCTAssertEqual(cached1.pools[0].pool.rawValue, "codex.subscription")
        XCTAssertEqual(cached1.pools[0].displayName, "Codex subscription")
        XCTAssertEqual(cached1.windows.count, 2)
        let cached1Primary = try XCTUnwrap(cached1.windows.first { $0.id.rawValue == "codex.primary" })
        XCTAssertEqual(cached1Primary.used.used, 74.0)
        XCTAssertEqual(cached1Primary.resetsAt, Date(timeIntervalSince1970: 1787762376))
        let cached1Secondary = try XCTUnwrap(cached1.windows.first { $0.id.rawValue == "codex.secondary" })
        XCTAssertEqual(cached1Secondary.used.used, 13.0)
        XCTAssertEqual(cached1Secondary.resetsAt, Date(timeIntervalSince1970: 1788271928))

        // -------------------------------------------------------------
        // Step 2: 3 pools (subscription + reserve + Spark)
        // -------------------------------------------------------------
        wallClock.advance(by: 35)
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states2 = await coordinator.states()
        let state2 = try XCTUnwrap(states2[.codex])
        let snapshot2: ProviderSnapshot = try XCTUnwrap(state2.lastGood)
        XCTAssertEqual(state2.status, .live)
        XCTAssertEqual(snapshot2.pools.count, 3)
        XCTAssertEqual(snapshot2.windows.count, 4)

        // Exact pools in memory
        XCTAssertTrue(snapshot2.pools.contains { $0.pool.rawValue == "codex.subscription" && $0.displayName == "Codex subscription" })
        XCTAssertTrue(snapshot2.pools.contains { $0.pool.rawValue == reservePoolID && $0.displayName == "gpt-reserve" })
        XCTAssertTrue(snapshot2.pools.contains { $0.pool.rawValue == sparkPoolID && $0.displayName == "GPT-5.3-Codex-Spark" })

        // Exact windows in memory
        let s2BaseWeekly = try XCTUnwrap(snapshot2.windows.first { $0.id.rawValue == "codex.secondary" })
        XCTAssertEqual(s2BaseWeekly.pool.rawValue, "codex.subscription")
        XCTAssertEqual(s2BaseWeekly.period, .weekly)
        XCTAssertEqual(s2BaseWeekly.used.used, 43.0)
        XCTAssertEqual(s2BaseWeekly.resetsAt, Date(timeIntervalSince1970: 1789288398))

        let s2ReserveWeekly = try XCTUnwrap(snapshot2.windows.first { $0.id.rawValue == reserveWeeklyWindowID })
        XCTAssertEqual(s2ReserveWeekly.pool.rawValue, reservePoolID)
        XCTAssertEqual(s2ReserveWeekly.period, .weekly)
        XCTAssertEqual(s2ReserveWeekly.used.used, 0.0)
        XCTAssertEqual(s2ReserveWeekly.resetsAt, Date(timeIntervalSince1970: 1789288390))

        let s2SparkSession = try XCTUnwrap(snapshot2.windows.first { $0.id.rawValue == sparkSessionWindowID })
        XCTAssertEqual(s2SparkSession.pool.rawValue, sparkPoolID)
        XCTAssertEqual(s2SparkSession.period, .session)
        XCTAssertEqual(s2SparkSession.used.used, 0.0)
        XCTAssertEqual(s2SparkSession.resetsAt, Date(timeIntervalSince1970: 1788717604))

        let s2SparkWeekly = try XCTUnwrap(snapshot2.windows.first { $0.id.rawValue == sparkWeeklyWindowID })
        XCTAssertEqual(s2SparkWeekly.pool.rawValue, sparkPoolID)
        XCTAssertEqual(s2SparkWeekly.period, .weekly)
        XCTAssertEqual(s2SparkWeekly.used.used, 0.0)
        XCTAssertEqual(s2SparkWeekly.resetsAt, Date(timeIntervalSince1970: 1789288390))

        // Reload fresh from disk via FileSnapshotCache
        let reloaded2 = try FileSnapshotCache(directory: tempDir)
        let cached2: ProviderSnapshot = try XCTUnwrap(reloaded2.load(.codex))
        XCTAssertEqual(cached2.pools.count, 3)
        XCTAssertEqual(cached2.windows.count, 4)
        XCTAssertTrue(cached2.pools.contains { $0.pool.rawValue == sparkPoolID })
        let cached2SparkSession = try XCTUnwrap(cached2.windows.first { $0.id.rawValue == sparkSessionWindowID })
        XCTAssertEqual(cached2SparkSession.used.used, 0.0)
        XCTAssertEqual(cached2SparkSession.resetsAt, Date(timeIntervalSince1970: 1788717604))

        // -------------------------------------------------------------
        // Step 3: Back to 1 pool (departed reserve and Spark generic pool)
        // -------------------------------------------------------------
        wallClock.advance(by: 35)
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states3 = await coordinator.states()
        let state3 = try XCTUnwrap(states3[.codex])
        let snapshot3: ProviderSnapshot = try XCTUnwrap(state3.lastGood)
        XCTAssertEqual(state3.status, .live)
        XCTAssertEqual(snapshot3.pools.count, 1)
        XCTAssertEqual(snapshot3.windows.count, 2)
        XCTAssertEqual(snapshot3.pools[0].pool.rawValue, "codex.subscription")

        // Exact absence assertions for departed generic Spark pool and reserve pool
        XCTAssertFalse(snapshot3.pools.contains { $0.pool.rawValue == sparkPoolID }, "Generic Spark pool ID must be absent after shrink")
        XCTAssertFalse(snapshot3.windows.contains { $0.pool.rawValue == sparkPoolID }, "Generic Spark windows must be absent after shrink")
        XCTAssertFalse(snapshot3.pools.contains { $0.pool.rawValue == reservePoolID }, "Reserve pool must be absent after shrink")
        XCTAssertFalse(snapshot3.windows.contains { $0.pool.rawValue == reservePoolID }, "Reserve windows must be absent after shrink")

        let step3Primary = try XCTUnwrap(snapshot3.windows.first { $0.id.rawValue == "codex.primary" })
        XCTAssertEqual(step3Primary.used.used, 74.0)
        XCTAssertEqual(step3Primary.resetsAt, Date(timeIntervalSince1970: 1787762376))

        let step3Secondary = try XCTUnwrap(snapshot3.windows.first { $0.id.rawValue == "codex.secondary" })
        XCTAssertEqual(step3Secondary.used.used, 13.0)
        XCTAssertEqual(step3Secondary.resetsAt, Date(timeIntervalSince1970: 1788271928))

        // Reload fresh from disk via FileSnapshotCache
        let reloaded3 = try FileSnapshotCache(directory: tempDir)
        let cached3: ProviderSnapshot = try XCTUnwrap(reloaded3.load(.codex))
        XCTAssertEqual(cached3.pools.count, 1)
        XCTAssertEqual(cached3.windows.count, 2)
        XCTAssertEqual(cached3.pools[0].pool.rawValue, "codex.subscription")
        XCTAssertFalse(cached3.pools.contains { $0.pool.rawValue == sparkPoolID }, "Generic Spark pool ID must be absent from disk cache after shrink")
        XCTAssertFalse(cached3.windows.contains { $0.pool.rawValue == sparkPoolID }, "Generic Spark windows must be absent from disk cache after shrink")
        XCTAssertFalse(cached3.pools.contains { $0.pool.rawValue == reservePoolID }, "Reserve pool must be absent from disk cache after shrink")
        XCTAssertFalse(cached3.windows.contains { $0.pool.rawValue == reservePoolID }, "Reserve windows must be absent from disk cache after shrink")

        // -------------------------------------------------------------
        // Step 4: Malformed-next reading retains Step 3 lastGood snapshot
        // -------------------------------------------------------------
        wallClock.advance(by: 35)
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states4 = await coordinator.states()
        let state4 = try XCTUnwrap(states4[.codex])
        guard case .failed = state4.status else {
            return XCTFail("Expected .failed status on malformed read, got \(state4.status)")
        }

        let retainedSnapshot: ProviderSnapshot = try XCTUnwrap(state4.lastGood)
        XCTAssertEqual(retainedSnapshot.readAt, snapshot3.readAt)
        XCTAssertEqual(retainedSnapshot.pools.count, 1)
        XCTAssertEqual(retainedSnapshot.pools[0].pool.rawValue, "codex.subscription")
        XCTAssertEqual(retainedSnapshot.windows.count, 2)
        XCTAssertFalse(retainedSnapshot.pools.contains { $0.pool.rawValue == sparkPoolID })

        let reloaded4 = try FileSnapshotCache(directory: tempDir)
        let cached4: ProviderSnapshot = try XCTUnwrap(reloaded4.load(.codex))
        XCTAssertEqual(cached4.readAt, snapshot3.readAt)
        XCTAssertEqual(cached4.pools.count, 1)
        XCTAssertEqual(cached4.windows.count, 2)
        XCTAssertEqual(cached4.pools[0].pool.rawValue, "codex.subscription")
        XCTAssertFalse(cached4.pools.contains { $0.pool.rawValue == sparkPoolID })
    }

    func testReorderAndRenameMaintainsStableSortAndUpdatesDisplayName() async throws {
        let cache = try FileSnapshotCache(directory: tempDir)
        let stateStore = RecordingProviderStateStore()
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let bucketA: [String: Any] = [
            "metered_feature": "code_search",
            "limit_name": "Code Search",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "used_percent": 10,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                ]
            ]
        ]
        let bucketB: [String: Any] = [
            "metered_feature": "live_search",
            "limit_name": "Live Search",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "used_percent": 20,
                    "limit_window_seconds": 18000,
                    "reset_at": 1788717604
                ]
            ]
        ]

        let bucketBRenamed: [String: Any] = [
            "metered_feature": "live_search",
            "limit_name": "Live Search V2",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "used_percent": 25,
                    "limit_window_seconds": 18000,
                    "reset_at": 1788717604
                ]
            ]
        ]

        let basePayload: [String: Any] = [
            "account_id": "acc_synthetic_test_account_0001",
            "user_id": "usr_test",
            "email": "test@usagebar.test.invalid",
            "rate_limit": [
                "primary_window": [
                    "used_percent": 50,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                ]
            ]
        ]

        var payload1 = basePayload
        payload1["additional_rate_limits"] = [bucketA, bucketB]
        let data1 = try JSONSerialization.data(withJSONObject: payload1)

        var payload2 = basePayload
        payload2["additional_rate_limits"] = [bucketBRenamed, bucketA] // Reversed and renamed
        let data2 = try JSONSerialization.data(withJSONObject: payload2)

        let credSource = TransitionFakeCredentialSource(credentials: [makeCredential()])
        let transport = TransitionFakeTransport(responses: [
            CodexUsageResponse(status: 200, body: data1),
            CodexUsageResponse(status: 200, body: data2)
        ])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: cache,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // Refresh 1: [bucketA, bucketB]
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states1 = await coordinator.states()
        let state1 = try XCTUnwrap(states1[.codex])
        let snapshot1: ProviderSnapshot = try XCTUnwrap(state1.lastGood)
        let poolIDs1 = snapshot1.pools.map { $0.pool.rawValue }

        // Advance wall clock past minimumInterval floor
        wallClock.advance(by: 35)

        // Refresh 2: [bucketBRenamed, bucketA] (reversed and renamed)
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states2 = await coordinator.states()
        let state2 = try XCTUnwrap(states2[.codex])
        let snapshot2: ProviderSnapshot = try XCTUnwrap(state2.lastGood)
        let poolIDs2 = snapshot2.pools.map { $0.pool.rawValue }

        // Ordering is stable despite reversed input
        XCTAssertEqual(poolIDs1, poolIDs2)

        // Renamed display name is updated
        let liveSearchPool = try XCTUnwrap(snapshot2.pools.first { $0.displayName == "Live Search V2" })
        XCTAssertEqual(liveSearchPool.displayName, "Live Search V2")

        // Reload fresh from disk confirms identical order and display name
        let reloaded = try FileSnapshotCache(directory: tempDir)
        let cached2: ProviderSnapshot = try XCTUnwrap(reloaded.load(.codex))
        XCTAssertEqual(cached2.pools.map { $0.pool.rawValue }, poolIDs2)
        XCTAssertTrue(cached2.pools.contains { $0.displayName == "Live Search V2" })
    }

    func testMalformedNextReadingRetainsExplicitlyStaleData() async throws {
        let cache = try FileSnapshotCache(directory: tempDir)
        let stateStore = RecordingProviderStateStore()
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let credSource = TransitionFakeCredentialSource(credentials: [makeCredential()])
        let transport = TransitionFakeTransport(responses: [
            CodexUsageResponse(status: 200, body: baseFixtureData),
            CodexUsageResponse(status: 200, body: "{\"rate_limit\": \"corrupt\"}".data(using: .utf8)!)
        ])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: cache,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // Refresh 1: Success
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states1 = await coordinator.states()
        let state1 = try XCTUnwrap(states1[.codex])
        let snapshot1: ProviderSnapshot = try XCTUnwrap(state1.lastGood)
        XCTAssertEqual(state1.status, .live)

        // Advance wall clock past minimumInterval floor
        wallClock.advance(by: 35)

        // Refresh 2: Malformed payload failure
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states2 = await coordinator.states()
        let state2 = try XCTUnwrap(states2[.codex])
        guard case .failed = state2.status else {
            XCTFail("Expected .failed status on malformed read, got \(state2.status)")
            return
        }

        // Snapshot is retained as lastGood
        let retainedSnapshot: ProviderSnapshot = try XCTUnwrap(state2.lastGood)
        XCTAssertEqual(retainedSnapshot.readAt, snapshot1.readAt)
        XCTAssertEqual(retainedSnapshot.windows.count, snapshot1.windows.count)

        // Persisted state still contains the good snapshot, not corrupted
        let reloaded = try FileSnapshotCache(directory: tempDir)
        let cached: ProviderSnapshot = try XCTUnwrap(reloaded.load(.codex))
        XCTAssertEqual(cached.readAt, snapshot1.readAt)
        XCTAssertEqual(cached.windows.count, snapshot1.windows.count)
    }

    @MainActor
    func testCodexTransitionThroughCoordinatorIntoProjectionAndNativeFieldNotes() async throws {
        let cache = try FileSnapshotCache(directory: tempDir)
        let stateStore = RecordingProviderStateStore()
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let sparkPoolID = "codex.extra.d62616d234d82d5e7e4593f3112e1eefe54104f9"
        let sparkPool = try QuotaPool(validating: sparkPoolID)

        let multipleLimitsStr = String(data: multipleLimitsFixtureData, encoding: .utf8)!
        let exhaustedSparkData = multipleLimitsStr
            .replacingOccurrences(of: "\"used_percent\" : 0", with: "\"used_percent\" : 100")
            .data(using: .utf8)!

        let credSource = TransitionFakeCredentialSource(credentials: [makeCredential()])
        let transport = TransitionFakeTransport(responses: [
            CodexUsageResponse(status: 200, body: baseFixtureData),
            CodexUsageResponse(status: 200, body: exhaustedSparkData),
            CodexUsageResponse(status: 200, body: baseFixtureData),
            CodexUsageResponse(status: 401, body: Data())
        ])

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: cache,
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
        // Step 1: Base fixture (1 pool: subscription with session + weekly)
        // -------------------------------------------------------------
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states1 = await coordinator.states()
        statusItem.updateUI(states: states1)

        let providers1 = statusItem.popoverProviders()
        XCTAssertEqual(providers1.count, 1)
        let p1 = providers1[0]
        XCTAssertEqual(p1.provider, ProviderID.codex)
        XCTAssertEqual(p1.coreWindows.count, 2, "Subscription pool must map to core grid")
        XCTAssertTrue(p1.secondaryPools.isEmpty, "No secondary pools in base fixture")
        XCTAssertNil(p1.statusBlock)
        XCTAssertEqual(p1.headerAgeText, "Updated less than 1m ago")

        // -------------------------------------------------------------
        // Step 2: Multiple limits fixture (subscription weekly-only + reserve + exhausted Spark)
        // -------------------------------------------------------------
        wallClock.advance(by: 35)
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states2 = await coordinator.states()
        statusItem.updateUI(states: states2)

        let providers2 = statusItem.popoverProviders()
        let p2 = providers2[0]
        // Base subscription in multipleLimits only has weekly window; no fake session placeholder
        XCTAssertEqual(p2.coreWindows.count, 1, "Single-window weekly-only core spans width without placeholder")
        XCTAssertEqual(p2.secondaryPools.count, 2, "Reserve and Spark appear in secondary pools")

        // Spark pool has 100% used weekly -> collapsedBadge is Exhausted
        let sparkSec = try XCTUnwrap(p2.secondaryPools.first { $0.pool == sparkPool })
        XCTAssertEqual(sparkSec.collapsedBadge, "Exhausted", "100% used secondary pool must show Exhausted badge")

        // Model-owned expansion
        XCTAssertFalse(statusItem.isPoolExpanded(provider: .codex, pool: sparkPool))
        statusItem.togglePoolExpanded(provider: .codex, pool: sparkPool)
        XCTAssertTrue(statusItem.isPoolExpanded(provider: .codex, pool: sparkPool))

        // -------------------------------------------------------------
        // Step 3: Base fixture (departed reserve and Spark pools)
        // -------------------------------------------------------------
        wallClock.advance(by: 35)
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states3 = await coordinator.states()
        statusItem.updateUI(states: states3)

        let providers3 = statusItem.popoverProviders()
        let p3 = providers3[0]
        XCTAssertEqual(p3.coreWindows.count, 2)
        XCTAssertTrue(p3.secondaryPools.isEmpty, "Departed secondary pools must disappear")
        XCTAssertFalse(statusItem.isPoolExpanded(provider: .codex, pool: sparkPool), "Departed secondary pool must be pruned from expandedPools")

        // -------------------------------------------------------------
        // Step 4: Terminal failure (401 authentication required)
        // -------------------------------------------------------------
        wallClock.advance(by: 65)
        await coordinator.refresh(.codex, intent: .userInitiated)
        let states4 = await coordinator.states()
        statusItem.updateUI(states: states4)

        let providers4 = statusItem.popoverProviders()
        let p4 = providers4[0]
        XCTAssertNotNil(p4.statusBlock)
        XCTAssertEqual(p4.statusBlock?.title, "Sign in required")
        // Numbers and details MUST be completely withdrawn
        XCTAssertTrue(p4.coreWindows.isEmpty, "Quota numbers must be withdrawn on terminal failure")
        XCTAssertTrue(p4.secondaryPools.isEmpty, "Secondary pools must be withdrawn on terminal failure")
        XCTAssertTrue(p4.resetItems.isEmpty, "Reset items must be withdrawn on terminal failure")
        // Truthful age retained from lastGood (65s = 1m ago)
        XCTAssertEqual(p4.headerAgeText, "Last successful read 1m ago")
    }

    // MARK: - Free rate-limit resets in coordinator

    func testResets500DegradedOutcomeStoresNewSnapshotWithLiveStatusAndIntactWindows() async throws {
        let cache = try FileSnapshotCache(directory: tempDir)
        let stateStore = RecordingProviderStateStore()
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let credSource = TransitionFakeCredentialSource(credentials: [makeCredential()])
        let transport = TransitionFakeTransport(responses: [
            CodexUsageResponse(status: 200, body: baseFixtureData)
        ])
        transport.resetResponses = [
            .success(CodexUsageResponse(status: 500, body: Data()))
        ]

        let reader = CodexUsageReader(credentialSource: credSource, transport: transport)
        let registry = try ProviderRegistry(readers: [reader], pinned: [.codex])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: cache,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.codex, intent: .userInitiated)
        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.codex])
        XCTAssertEqual(state.status, .live)
        let snapshot = try XCTUnwrap(state.lastGood)
        XCTAssertFalse(snapshot.windows.isEmpty)
        XCTAssertEqual(snapshot.freeResets, .unreadable("HTTP 500"))

        let cached = try XCTUnwrap(cache.load(.codex))
        XCTAssertFalse(cached.windows.isEmpty)
        XCTAssertEqual(cached.freeResets, .unreadable("HTTP 500"))
    }

    func testCoordinatorTimeoutWhileResetsInFlightRetainsEarlierLastGoodWithoutNewSnapshot() async throws {
        let cache = try FileSnapshotCache(directory: tempDir)
        let stateStore = RecordingProviderStateStore()
        let wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        let sleeper = TestSleeper()
        let diagnostics = RecordingDiagnostics()

        let credSource = TransitionFakeCredentialSource(credentials: [
            makeCredential(),
            makeCredential()
        ])

        // Initial good read to seed earlier lastGood
        let earlierTransport = TransitionFakeTransport(responses: [
            CodexUsageResponse(status: 200, body: baseFixtureData)
        ])
        earlierTransport.resetResponses = [
            .success(CodexUsageResponse(status: 200, body: Data(#"{"credits":[],"available_count":0}"#.utf8)))
        ]

        let reader1 = CodexUsageReader(credentialSource: credSource, transport: earlierTransport)
        let registry1 = try ProviderRegistry(readers: [reader1], pinned: [.codex])
        let coordinator1 = try UsageCoordinator(
            registry: registry1,
            stateStore: stateStore,
            snapshotStore: cache,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator1.refresh(.codex, intent: .userInitiated)
        let states1 = await coordinator1.states()
        let earlierSnapshot = try XCTUnwrap(states1[.codex]?.lastGood)

        // Advance wall clock past minimumInterval
        wallClock.advance(by: 35)

        // Second refresh: usage returns new two-pools fixture, resets blocks on latch
        let started = AsyncLatch()
        let cancelled = AsyncLatch()
        let proceed = AsyncLatch()

        let transport2 = TransitionFakeTransport(responses: [
            CodexUsageResponse(status: 200, body: twoPoolsFixtureData)
        ])
        transport2.resetHandler = { _, _ in
            started.signal()
            return await withTaskCancellationHandler {
                await proceed.wait()
                return CodexUsageResponse(status: 200, body: Data(#"{"credits":[],"available_count":0}"#.utf8))
            } onCancel: {
                cancelled.signal()
            }
        }

        let reader2 = CodexUsageReader(credentialSource: credSource, transport: transport2)
        let registry2 = try ProviderRegistry(readers: [reader2], pinned: [.codex])
        let coordinator2 = try UsageCoordinator(
            registry: registry2,
            stateStore: stateStore,
            snapshotStore: cache,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let refreshTask = Task {
            await coordinator2.refresh(.codex, intent: .userInitiated)
        }

        guard await started.wait(timeoutSeconds: 10.0) else {
            proceed.signal()
            XCTFail("Timed out waiting for resets request to start")
            return
        }
        while sleeper.pendingCount == 0 {
            await Task.yield()
        }
        sleeper.advance(by: .seconds(20))
        guard await cancelled.wait(timeoutSeconds: 10.0) else {
            proceed.signal()
            XCTFail("Timed out waiting for task cancellation")
            return
        }
        proceed.signal()
        _ = await refreshTask.value

        let states2 = await coordinator2.states()
        let state2 = try XCTUnwrap(states2[.codex])
        XCTAssertEqual(state2.status, .failed("Request timed out"))
        XCTAssertEqual(state2.lastFailure?.cause, .timedOut)
        XCTAssertEqual(state2.lastGood, earlierSnapshot)

        let cached = try XCTUnwrap(cache.load(.codex))
        XCTAssertEqual(cached, earlierSnapshot)
        XCTAssertEqual(cached.windows.count, earlierSnapshot.windows.count)
    }
}
