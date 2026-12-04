import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

final class UsageSampleTests: XCTestCase {
    private var stateStore: InMemoryProviderStateStore!
    private var snapshotStore: InMemoryProviderSnapshotStore!
    private var wallClock: TestWallClock!
    private var sleeper: TestSleeper!
    private var diagnostics: RecordingDiagnostics!
    private var sampleLog: InMemoryUsageSampleLog!

    override func setUp() {
        super.setUp()
        stateStore = InMemoryProviderStateStore()
        snapshotStore = InMemoryProviderSnapshotStore()
        wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        sleeper = TestSleeper()
        diagnostics = RecordingDiagnostics()
        sampleLog = InMemoryUsageSampleLog()
    }

    private func makeReading(used: Double = 25) throws -> ProviderReading {
        ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "w1"),
                    pool: try QuotaPool(validating: "p1"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: used),
                    resetsAt: wallClock.now.addingTimeInterval(3600)
                )
            ],
            pools: [
                QuotaPoolInfo(pool: try QuotaPool(validating: "p1"), displayName: "Main Pool")
            ]
        )
    }

    // Test 1: A successful read appends exactly one sample: outcome == "live", t == completionNow,
    // and a snapshot equal to the one the snapshot store received.
    func testSuccessfulReadAppendsLiveSample() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading(used: 30))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            sampleLog: sampleLog,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        XCTAssertEqual(sampleLog.samples.count, 1)
        guard let sample = sampleLog.samples.first else { return }
        XCTAssertEqual(sample.v, 1)
        XCTAssertEqual(sample.outcome, "live")
        XCTAssertEqual(sample.t, wallClock.now)
        XCTAssertEqual(sample.provider, .claude)
        XCTAssertEqual(sample.snapshot, snapshotStore.load(.claude))
    }

    // Test 2: Seeded first. Use a reader whose descriptor has retainsLastGoodOnFailure: true.
    // Run one successful read, so lastGood is non-nil. Then each failure (transport,
    // .unavailable(.providerNotRunning), .rateLimited, a timeout) appends one sample with the mapped outcome
    // and a nil snapshot.
    func testFailedReadsWithRetainedLastGoodAppendFailureSamplesWithNilSnapshot() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading(used: 30))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            sampleLog: sampleLog,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        // Seed with successful read
        await coordinator.refresh(.claude, intent: .scheduled)
        let seedStates = await coordinator.states()
        let seedState = try XCTUnwrap(seedStates[.claude])
        XCTAssertNotNil(seedState.lastGood)
        XCTAssertEqual(sampleLog.samples.count, 1)

        // 1. Transport failure
        wallClock.advance(by: 300)
        claude.setBehaviour(.fail(.transport("network down")))
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(sampleLog.samples.count, 2)
        guard sampleLog.samples.count >= 2 else { return }
        XCTAssertEqual(sampleLog.samples[1].outcome, "transport")
        XCTAssertNil(sampleLog.samples[1].snapshot)
        let states1 = await coordinator.states()
        XCTAssertNotNil(states1[.claude]?.lastGood)

        // 2. Unavailable (.providerNotRunning)
        wallClock.advance(by: 300)
        claude.setBehaviour(.fail(.unavailable(.providerNotRunning)))
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(sampleLog.samples.count, 3)
        guard sampleLog.samples.count >= 3 else { return }
        XCTAssertEqual(sampleLog.samples[2].outcome, "unavailable:providerNotRunning")
        XCTAssertNil(sampleLog.samples[2].snapshot)
        let states2 = await coordinator.states()
        XCTAssertNotNil(states2[.claude]?.lastGood)

        // 3. Rate limited
        wallClock.advance(by: 300)
        let resetDate = wallClock.now.addingTimeInterval(300)
        claude.setBehaviour(.fail(.rateLimited(until: resetDate)))
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(sampleLog.samples.count, 4)
        guard sampleLog.samples.count >= 4 else { return }
        XCTAssertEqual(sampleLog.samples[3].outcome, "rateLimited")
        XCTAssertNil(sampleLog.samples[3].snapshot)
        let states3 = await coordinator.states()
        XCTAssertNotNil(states3[.claude]?.lastGood)

        // 4. Timeout
        wallClock.advance(by: 300)
        claude.setBehaviour(.failGeneric(TimeoutError()))
        await coordinator.refresh(.claude, intent: .scheduled)
        XCTAssertEqual(sampleLog.samples.count, 5)
        guard sampleLog.samples.count >= 5 else { return }
        XCTAssertEqual(sampleLog.samples[4].outcome, "timedOut")
        XCTAssertNil(sampleLog.samples[4].snapshot)
        let states4 = await coordinator.states()
        XCTAssertNotNil(states4[.claude]?.lastGood)
    }

    // Test 3: UsageSample.outcome(for:) switches exhaustively over every ReadFailure and Unavailability
    // case (no String(describing:)), plus TimeoutError, CancellationError and an unrelated error.
    // providerSpawnFailed("secret path") yields "unavailable:providerSpawnFailed", which does not
    // contain "secret path".
    func testOutcomeForErrorPureMappingExhaustive() {
        XCTAssertEqual(UsageSample.outcome(for: TimeoutError()), "timedOut")
        XCTAssertEqual(UsageSample.outcome(for: CancellationError()), "cancelled")

        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.unavailable(.providerNotRunning)), "unavailable:providerNotRunning")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.unavailable(.credentialMissing)), "unavailable:credentialMissing")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.unavailable(.endpointNotFound)), "unavailable:endpointNotFound")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.unavailable(.authorizationNeededNotAsked)), "unavailable:authorizationNeededNotAsked")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.unavailable(.providerBinaryMissing)), "unavailable:providerBinaryMissing")

        let spawnError = ReadFailure.unavailable(.providerSpawnFailed("secret path"))
        let spawnOutcome = UsageSample.outcome(for: spawnError)
        XCTAssertEqual(spawnOutcome, "unavailable:providerSpawnFailed")
        XCTAssertFalse(spawnOutcome.contains("secret path"))

        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.unavailable(.providerNotReady)), "unavailable:providerNotReady")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.unavailable(.authorizationDeclined)), "unavailable:authorizationDeclined")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.unavailable(.credentialUnreadable)), "unavailable:credentialUnreadable")

        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.authenticationRequired(remedy: "log in")), "authenticationRequired")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.rateLimited(until: Date())), "rateLimited")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.transport("transport failed")), "transport")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.invalidPayload("corrupt json")), "invalidPayload")
        XCTAssertEqual(UsageSample.outcome(for: ReadFailure.unsupportedPayload("schema mismatch")), "unsupportedPayload")

        struct UnrelatedError: Error {}
        XCTAssertEqual(UsageSample.outcome(for: UnrelatedError()), "unknown")
    }

    // Test 4: Parent cancellation appends nothing.
    func testParentCancellationAppendsNothing() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .blockUntilReleased(makeReading())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            sampleLog: sampleLog,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        let task = Task {
            await coordinator.refresh(.claude, intent: .scheduled)
        }

        await claude.waitUntilEntered()
        task.cancel()
        claude.release()
        _ = await task.value

        XCTAssertTrue(sampleLog.samples.isEmpty, "Parent cancellation must append nothing, found \(sampleLog.samples.count) samples")
    }

    // Test 5: A reader that throws CancellationError while the caller is not cancelled appends one "cancelled" sample.
    func testReaderCancellationAppendsCancelledSample() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .failGeneric(CancellationError())
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            sampleLog: sampleLog,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        XCTAssertEqual(sampleLog.samples.count, 1)
        guard let sample = sampleLog.samples.first else { return }
        XCTAssertEqual(sample.outcome, "cancelled")
        XCTAssertNil(sample.snapshot)
    }

    // Test 6: A throwing sample log records .failure(provider, reason: .sampleWriteFailed),
    // and the provider's state is still .live with the fresh snapshot.
    func testThrowingSampleLogRecordsDiagnosticAndStateRemainsLive() async throws {
        let claude = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .succeed(makeReading(used: 35))
        )
        let registry = try ProviderRegistry(readers: [claude], pinned: [.claude])
        let throwingLog = InMemoryUsageSampleLog(throwing: NSError(domain: "test", code: 1, userInfo: nil))
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            sampleLog: throwingLog,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics
        )

        await coordinator.refresh(.claude, intent: .scheduled)

        let states = await coordinator.states()
        let state = try XCTUnwrap(states[.claude])
        XCTAssertEqual(state.status, .live)
        XCTAssertNotNil(state.lastGood)
        XCTAssertNotNil(snapshotStore.load(.claude))

        let writeFailedEvents = diagnostics.events.filter { event in
            guard case .failure(let provider, let reason, _) = event else { return false }
            return provider == .claude && reason == .sampleWriteFailed
        }
        XCTAssertEqual(writeFailedEvents.count, 1)
    }

    // Test 7: The golden fixture usage-samples-v1.jsonl decodes line by line, with the expected fields.
    func testGoldenFixtureV1DecodesExpectedLines() throws {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/usage-samples-v1.jsonl")
        let data = try Data(contentsOf: fixtureURL)
        let content = try XCTUnwrap(String(data: data, encoding: .utf8))
        let lines = content.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        XCTAssertEqual(lines.count, 4)

        let decoder = CacheCoding.decoder()

        // Line 0: Claude live
        let s0 = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(lines[0].utf8)), "Line 0 must decode")
        XCTAssertEqual(s0.v, 1)
        XCTAssertEqual(s0.provider, .claude)
        XCTAssertEqual(s0.outcome, "live")
        XCTAssertEqual(s0.snapshot?.windows.count, 2)

        // Line 1: Codex live
        let s1 = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(lines[1].utf8)), "Line 1 must decode")
        XCTAssertEqual(s1.v, 1)
        XCTAssertEqual(s1.provider, .codex)
        XCTAssertEqual(s1.outcome, "live")
        XCTAssertEqual(s1.snapshot?.windows.count, 2)

        // Line 2: Antigravity live
        let s2 = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(lines[2].utf8)), "Line 2 must decode")
        XCTAssertEqual(s2.v, 1)
        XCTAssertEqual(s2.provider, .antigravity)
        XCTAssertEqual(s2.outcome, "live")
        XCTAssertEqual(s2.snapshot?.windows.count, 4)

        // Line 3: Failure
        let s3 = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(lines[3].utf8)), "Line 3 must decode")
        XCTAssertEqual(s3.v, 1)
        XCTAssertEqual(s3.provider, .claude)
        XCTAssertEqual(s3.outcome, "unavailable:providerNotRunning")
        XCTAssertNil(s3.snapshot)
    }
}
