import XCTest
@testable import UsageBarDomain

/// Guards the dimming behaviour: a provider whose descriptor sets
/// `retainsLastGoodOnFailure` keeps its last good reading through a transient fault, so the row
/// dims rather than going blank.
///
/// Written 2026-09-03 because nothing covered it. `UsageCoordinator` clears `lastGood` only inside
/// `if !descriptor.retainsLastGoodOnFailure` at three separate failure branches — timeout (:211),
/// `ReadFailure` (:224) and unknown error (:279) — and deleting any one of those guards left the
/// full 692-test suite green. The existing `lastGood` assertions cover startup restore
/// (`CoordinatorPersistenceTests`) and a successful read (`CoordinatorStatusItemTests`), neither of
/// which touches the runtime-failure path.
///
/// Antigravity is the one provider that opts out (`AntigravityUsageReader.swift:38`); its opposite
/// behaviour is covered in `CoordinatorPersistenceTests` and `ProductionGraphTests`. These tests
/// exist for the two providers that opt in, which is every other one.
final class RetainsLastGoodOnFailureTests: XCTestCase {
    private var stateStore: RecordingProviderStateStore!
    private var snapshotStore: RecordingProviderSnapshotStore!
    private var wallClock: TestWallClock!
    private var sleeper: TestSleeper!
    private var diagnostics: RecordingDiagnostics!

    override func setUp() {
        super.setUp()
        stateStore = RecordingProviderStateStore()
        snapshotStore = RecordingProviderSnapshotStore()
        wallClock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        sleeper = TestSleeper()
        diagnostics = RecordingDiagnostics()
    }

    private func makeReading() throws -> ProviderReading {
        ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "w1"),
                    pool: try QuotaPool(validating: "p1"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 20),
                    resetsAt: wallClock.now.addingTimeInterval(3600)
                )
            ],
            pools: []
        )
    }

    private func makeCoordinator(
        reader: FakeReader,
        provider: ProviderID
    ) throws -> UsageCoordinator {
        let registry = try ProviderRegistry(readers: [reader], pinned: [provider])
        return try UsageCoordinator(
            registry: registry,
            stateStore: stateStore,
            snapshotStore: snapshotStore,
            wallClock: wallClock,
            sleeper: sleeper,
            diagnostics: diagnostics,
            timeout: .seconds(20)
        )
    }

    /// Establishes `lastGood` with one successful read, then applies `failure` and asserts the
    /// reading survives. Returns the state after the failure so callers can assert on status too.
    private func assertLastGoodSurvives(
        descriptor: ReaderDescriptor,
        provider: ProviderID,
        failure: FakeBehaviour,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> ProviderState? {
        let reader = FakeReader(descriptor: descriptor, behaviour: .succeed(try makeReading()))
        let coordinator = try makeCoordinator(reader: reader, provider: provider)

        await coordinator.refresh(provider, intent: .scheduled)
        let afterSuccess = await coordinator.states()
        XCTAssertNotNil(
            afterSuccess[provider]?.lastGood,
            "precondition: the successful read must establish lastGood",
            file: file, line: line
        )

        // The clock must advance past the descriptor's minimum interval, or AdmissionPolicy
        // declines the second refresh, the reader is never called, and the assertion below passes
        // for the wrong reason with lastGood left over from the successful read. Found by mutation
        // at gate time on 2026-09-03: without this the test survived blanking lastGood outright.
        wallClock.advance(by: 600)
        reader.setBehaviour(failure)
        await coordinator.refresh(provider, intent: .userInitiated)
        XCTAssertEqual(
            reader.readCount, 2,
            "the failing read must actually happen, or this test proves nothing",
            file: file, line: line
        )

        let afterFailure = await coordinator.states()
        XCTAssertNotNil(
            afterFailure[provider]?.lastGood,
            "retainsLastGoodOnFailure: true must keep lastGood through a transient fault, so the row dims rather than blanking",
            file: file, line: line
        )
        return afterFailure[provider]
    }

    // MARK: - ReadFailure branch (UsageCoordinator.swift:224)

    func testClaudeKeepsLastGoodThroughReadFailure() async throws {
        let state = try await assertLastGoodSurvives(
            descriptor: try FakeReader.claudeDescriptor(),
            provider: .claude,
            failure: .fail(.transport("Network request failed"))
        )
        XCTAssertFalse(state?.lastGood?.windows.isEmpty ?? true, "the retained snapshot must still carry its windows")
    }

    func testCodexKeepsLastGoodThroughReadFailure() async throws {
        _ = try await assertLastGoodSurvives(
            descriptor: try FakeReader.codexDescriptor(),
            provider: .codex,
            failure: .fail(.transport("Network request failed"))
        )
    }

    // MARK: - Unknown-error branch (UsageCoordinator.swift:279)

    func testClaudeKeepsLastGoodThroughUnknownError() async throws {
        struct ArbitraryTestError: Error, Sendable {}
        _ = try await assertLastGoodSurvives(
            descriptor: try FakeReader.claudeDescriptor(),
            provider: .claude,
            failure: .failGeneric(ArbitraryTestError())
        )
    }

    func testCodexKeepsLastGoodThroughUnknownError() async throws {
        struct ArbitraryTestError: Error, Sendable {}
        _ = try await assertLastGoodSurvives(
            descriptor: try FakeReader.codexDescriptor(),
            provider: .codex,
            failure: .failGeneric(ArbitraryTestError())
        )
    }

    // MARK: - Timeout branch (UsageCoordinator.swift:211)

    /// Closes the gap recorded here on 2026-09-03. `TimeoutError` was `private` to
    /// `UsageCoordinator`, so the branch could not be reached by injection, and driving the real
    /// deadline through `TestSleeper` hung twice and had to be reaped. Deleting the guard on that
    /// branch therefore left the whole suite green.
    ///
    /// Widening `TimeoutError` to internal makes it injectable, which removes the timing entirely:
    /// no sleeper, no race, no hang.
    func testClaudeKeepsLastGoodThroughTimeout() async throws {
        _ = try await assertLastGoodSurvives(
            descriptor: try FakeReader.claudeDescriptor(),
            provider: .claude,
            failure: .failGeneric(TimeoutError())
        )
    }

    func testCodexKeepsLastGoodThroughTimeout() async throws {
        _ = try await assertLastGoodSurvives(
            descriptor: try FakeReader.codexDescriptor(),
            provider: .codex,
            failure: .failGeneric(TimeoutError())
        )
    }

    func testAntigravityClearsLastGoodOnTimeoutWhenConfiguredNotToRetain() async throws {
        let descriptor = try ReaderDescriptor(
            provider: .antigravity,
            presentation: ProviderPresentation(
                displayName: "Antigravity",
                compactLabel: "AG",
                accessibilityName: "Antigravity",
                corePool: try! QuotaPool(validating: "gemini")
            ),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            cost: .free,
            pollInterval: 60,
            minimumInterval: 5,
            retainsLastGoodOnFailure: false
        )

        let reader = FakeReader(descriptor: descriptor, behaviour: .succeed(try makeReading()))
        let coordinator = try makeCoordinator(reader: reader, provider: .antigravity)

        await coordinator.refresh(.antigravity, intent: .scheduled)
        let afterSuccess = await coordinator.states()
        XCTAssertNotNil(
            afterSuccess[.antigravity]?.lastGood,
            "precondition: the successful read must establish lastGood"
        )

        wallClock.advance(by: 600)
        reader.setBehaviour(.failGeneric(TimeoutError()))
        await coordinator.refresh(.antigravity, intent: .userInitiated)
        XCTAssertEqual(
            reader.readCount, 2,
            "the failing read must actually happen"
        )

        let afterFailure = await coordinator.states()
        XCTAssertNil(
            afterFailure[.antigravity]?.lastGood,
            "retainsLastGoodOnFailure: false must clear lastGood on timeout"
        )
    }
}
