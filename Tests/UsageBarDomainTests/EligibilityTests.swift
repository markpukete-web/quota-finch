import XCTest
@testable import UsageBarDomain

final class EligibilityTests: XCTestCase {
    private var now: Date!
    private var registry: ProviderRegistry!
    private var claudeReader: FakeReader!
    private var codexReader: FakeReader!
    private var agReader: FakeReader!

    override func setUp() async throws {
        try await super.setUp()
        now = Date(timeIntervalSince1970: 1_000_000)

        claudeReader = try FakeReader(descriptor: FakeReader.claudeDescriptor())
        codexReader = try FakeReader(descriptor: FakeReader.codexDescriptor())
        agReader = try FakeReader(descriptor: FakeReader.antigravityDescriptor())

        registry = try ProviderRegistry(
            readers: [claudeReader, codexReader, agReader],
            pinned: [.claude, .codex] // Antigravity unpinned
        )
    }

    private func makeWindow(id: String, used: Double, resetsIn: TimeInterval) throws -> UsageWindow {
        UsageWindow(
            id: try WindowID(validating: id),
            pool: try QuotaPool(validating: "pool"),
            period: .session,
            displayLabel: id,
            used: try Percentage(used: used),
            resetsAt: now.addingTimeInterval(resetsIn)
        )
    }

    private func makeSnapshot(
        provider: ProviderID,
        windows: [UsageWindow],
        readAgo: TimeInterval
    ) throws -> ProviderSnapshot {
        ProviderSnapshot(
            provider: provider,
            reading: ProviderReading(windows: windows, pools: []),
            source: try SourceID(validating: "\(provider.rawValue).source"),
            sourceDisplayName: "Source",
            readAt: now.addingTimeInterval(-readAgo)
        )
    }

    func testEligibilityRules() throws {
        let validWindow = try makeWindow(id: "w1", used: 50, resetsIn: 300)
        let expiredResetWindow = try makeWindow(id: "w2", used: 50, resetsIn: -1)
        let justResetWindow = try makeWindow(id: "w3", used: 50, resetsIn: 0)

        // Valid: read 60s ago (< 1800), resets in 300s (> now)
        XCTAssertTrue(Eligibility.isEligible(window: validWindow, snapshotReadAt: now.addingTimeInterval(-60), now: now))

        // Stale: read 1800s ago
        XCTAssertFalse(Eligibility.isEligible(window: validWindow, snapshotReadAt: now.addingTimeInterval(-1800), now: now))

        // Stale: read 1801s ago
        XCTAssertFalse(Eligibility.isEligible(window: validWindow, snapshotReadAt: now.addingTimeInterval(-1801), now: now))

        // Future readAt: invalid
        XCTAssertFalse(Eligibility.isEligible(window: validWindow, snapshotReadAt: now.addingTimeInterval(10), now: now))

        // Reset in the past
        XCTAssertFalse(Eligibility.isEligible(window: expiredResetWindow, snapshotReadAt: now.addingTimeInterval(-10), now: now))

        // Reset exactly at now
        XCTAssertFalse(Eligibility.isEligible(window: justResetWindow, snapshotReadAt: now.addingTimeInterval(-10), now: now))
    }

    func testMenuBarSlotsFollowPinnedOrderAndKeepFixedPositions() throws {
        let w1 = try makeWindow(id: "w1", used: 40, resetsIn: 600)
        let snapClaude = try makeSnapshot(provider: .claude, windows: [w1], readAgo: 100)

        var states: [ProviderID: ProviderState] = [:]
        states[.claude] = ProviderState(lastGood: snapClaude, status: .live)
        states[.codex] = ProviderState(lastGood: nil, status: .unavailable(.providerNotRunning))
        states[.antigravity] = ProviderState(
            lastGood: try makeSnapshot(provider: .antigravity, windows: [try makeWindow(id: "w3", used: 99, resetsIn: 600)], readAgo: 50),
            status: .live
        )

        let slots = MenuBarModel.slots(states: states, registry: registry, now: now)

        XCTAssertEqual(slots.count, 2)
        XCTAssertEqual(slots[0].provider, .claude)
        XCTAssertEqual(slots[0].value?.used, 40)
        XCTAssertEqual(slots[0].presentation.compactLabel, "CL")

        XCTAssertEqual(slots[1].provider, .codex)
        XCTAssertNil(slots[1].value, "Unavailable slot must have nil value (hollow) without shifting")
        XCTAssertEqual(slots[1].status, .unavailable(.providerNotRunning))

        // Unpinned antigravity is not in slots
        XCTAssertFalse(slots.contains { $0.provider == .antigravity })
    }

    func testMenuBarHeadlineSelectsHighestEligiblePinnedWindowWithDeterministicTieBreaking() throws {
        let wClaude = try makeWindow(id: "w1", used: 80, resetsIn: 600)
        let wCodex = try makeWindow(id: "w2", used: 80, resetsIn: 1200) // Tie in percentage
        let wAG = try makeWindow(id: "w3", used: 95, resetsIn: 600)    // Unpinned

        var states: [ProviderID: ProviderState] = [:]
        states[.claude] = ProviderState(lastGood: try makeSnapshot(provider: .claude, windows: [wClaude], readAgo: 100))
        states[.codex] = ProviderState(lastGood: try makeSnapshot(provider: .codex, windows: [wCodex], readAgo: 100))
        states[.antigravity] = ProviderState(lastGood: try makeSnapshot(provider: .antigravity, windows: [wAG], readAgo: 100))

        let headline = MenuBarModel.headline(states: states, registry: registry, now: now)

        XCTAssertNotNil(headline)
        // Claude wins tie-break because it is earlier in pinned list [.claude, .codex]
        XCTAssertEqual(headline?.provider, .claude)
        XCTAssertEqual(headline?.compactLabel, "CL")
        XCTAssertEqual(headline?.value.used, 80)
        XCTAssertEqual(headline?.resetsAt, wClaude.resetsAt)

        // If Codex has higher percentage (e.g. 85), Codex wins
        let wCodexHigher = try makeWindow(id: "w2", used: 85, resetsIn: 1200)
        states[.codex] = ProviderState(lastGood: try makeSnapshot(provider: .codex, windows: [wCodexHigher], readAgo: 100))

        let headlineCodex = MenuBarModel.headline(states: states, registry: registry, now: now)
        XCTAssertEqual(headlineCodex?.provider, .codex)
        XCTAssertEqual(headlineCodex?.compactLabel, "CX")
        XCTAssertEqual(headlineCodex?.value.used, 85)
    }

    func testDeterministicTieBreakingIsStableAcrossRepeatedInvocations() throws {
        let wClaude = try makeWindow(id: "w1", used: 80, resetsIn: 600)
        let wCodex = try makeWindow(id: "w2", used: 80, resetsIn: 600)

        var states: [ProviderID: ProviderState] = [:]
        states[.claude] = ProviderState(lastGood: try makeSnapshot(provider: .claude, windows: [wClaude], readAgo: 50))
        states[.codex] = ProviderState(lastGood: try makeSnapshot(provider: .codex, windows: [wCodex], readAgo: 50))

        for _ in 0..<100 {
            let headline = MenuBarModel.headline(states: states, registry: registry, now: now)
            XCTAssertEqual(headline?.provider, .claude, "Deterministic tie-breaking must remain strictly stable across invocations")
            XCTAssertEqual(headline?.compactLabel, "CL")
        }
    }

    func testSleepAcrossResetBoundaryWithSameCachedSnapshotAndNoReRead() throws {
        let wClaude = try makeWindow(id: "w1", used: 50, resetsIn: 300)
        let snapshot = try makeSnapshot(provider: .claude, windows: [wClaude], readAgo: 60)

        var states: [ProviderID: ProviderState] = [:]
        states[.claude] = ProviderState(lastGood: snapshot, status: .live)

        // Before reset boundary: at t = now (resets in 300s)
        let slotsBefore = MenuBarModel.slots(states: states, registry: registry, now: now)
        XCTAssertEqual(slotsBefore[0].value?.used, 50)
        let headlineBefore = MenuBarModel.headline(states: states, registry: registry, now: now)
        XCTAssertNotNil(headlineBefore)

        // Sleep/advance past reset boundary without any intervening reader read
        let laterNow = now.addingTimeInterval(350)
        XCTAssertEqual(claudeReader.readCount, 0, "No reader re-read must have occurred")

        // After reset boundary: same snapshot is no longer eligible
        let slotsAfter = MenuBarModel.slots(states: states, registry: registry, now: laterNow)
        XCTAssertNil(slotsAfter[0].value, "Window past reset boundary must become ineligible without re-reading")
        let headlineAfter = MenuBarModel.headline(states: states, registry: registry, now: laterNow)
        XCTAssertNil(headlineAfter)
        XCTAssertEqual(claudeReader.readCount, 0, "No reader re-read must have occurred")
    }

    func testNoEligibleWindowsProducesNilHeadline() throws {
        let staleWindow = try makeWindow(id: "w1", used: 80, resetsIn: 600)
        var states: [ProviderID: ProviderState] = [:]
        // Read 2000s ago (> 1800s max staleness)
        states[.claude] = ProviderState(lastGood: try makeSnapshot(provider: .claude, windows: [staleWindow], readAgo: 2000))

        let headline = MenuBarModel.headline(states: states, registry: registry, now: now)
        XCTAssertNil(headline)
    }
}
