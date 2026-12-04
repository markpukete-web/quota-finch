import AppKit
import Foundation
import XCTest
import os
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

@MainActor
final class TokensLoaderTests: XCTestCase {
    private func makeHome(outputs: [Int]) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("TokensLoaderTests-\(UUID().uuidString)")
        let folder = home.appendingPathComponent(".claude/projects/p")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        try writeReplies(home, outputs: outputs)
        return home
    }

    private func writeReplies(_ home: URL, outputs: [Int]) throws {
        let lines = outputs.enumerated().map { i, output in
            "{\"timestamp\":\"2026-11-01T01:00:00.000Z\",\"message\":{\"id\":\"m\(i)\",\"usage\":{\"input_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":\(output)}}}\n"
        }
        try Data(lines.joined().utf8).write(to: home.appendingPathComponent(".claude/projects/p/a.jsonl"))
    }

    private func claudeTotal(_ state: TokensState) -> Int? {
        guard case .loaded(let reads, _) = state, case .read(let log)? = reads[.claude] else { return nil }
        return log.days.values.reduce(0) { $0 + $1.total }
    }

    private func waitForFinish(_ loader: TokensLoader, count: Int = 1) async {
        let finished = expectation(description: "load finished")
        finished.expectedFulfillmentCount = count
        loader.finishHook = { finished.fulfill() }
        await fulfillment(of: [finished], timeout: 10)
    }

    func testLoaderWithoutLedgerIsUnwired() {
        let loader = TokensLoader(ledger: nil)
        loader.activate()
        XCTAssertEqual(loader.state, .unwired)
    }

    func testLoaderActivateLoadsThenPublishes() async throws {
        let home = try makeHome(outputs: [5])
        let loader = TokensLoader(ledger: TokenLedger(home: home))

        loader.activate()
        XCTAssertEqual(loader.state, .loading)
        await waitForFinish(loader)

        XCTAssertEqual(claudeTotal(loader.state), 5)
    }

    /// Opening the view again shows "Reading…" until the new read lands, not the last result (gate row
    /// T6-loader-activate-loading, 13 Nov).
    func testReactivatingShowsLoadingNotTheLastResult() async throws {
        let home = try makeHome(outputs: [5])
        let loader = TokensLoader(ledger: TokenLedger(home: home))
        loader.activate()
        await waitForFinish(loader)
        XCTAssertEqual(claudeTotal(loader.state), 5)

        loader.deactivate()
        loader.activate()
        XCTAssertEqual(loader.state, .loading)
        await waitForFinish(loader)
    }

    /// A read overtaken by a newer one is dropped even while the view stays open (gate row
    /// T6-loader-generation-only, 13 Nov). Only the newer read is shown.
    func testOlderReadFinishingWhileActiveIsDropped() async throws {
        let home = try makeHome(outputs: [5])
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let isFirstFile = OSAllocatedUnfairLock(initialState: true)
        let ledger = TokenLedger(home: home, diagnostics: nil, onFileRead: { _ in
            guard isFirstFile.withLock({ first in defer { first = false }; return first }) else { return }
            entered.signal()
            release.wait()
        }, onRootListed: nil, maxCalls: TokenCounts.maxCallsPerRead)
        let loader = TokensLoader(ledger: ledger)
        var shown: [TokensState] = []
        let finished = expectation(description: "both reads finished")
        finished.expectedFulfillmentCount = 2
        loader.finishHook = { [unowned loader] in
            shown.append(loader.state)
            finished.fulfill()
        }

        loader.activate()
        await withCheckedContinuation { done in DispatchQueue.global().async { entered.wait(); done.resume() } }
        loader.reload()
        release.signal()
        await fulfillment(of: [finished], timeout: 10)

        XCTAssertEqual(shown.first, .loading)   // the older read was not shown
        XCTAssertEqual(claudeTotal(loader.state), 5)
    }

    func testLoaderDeactivateDropsInFlightResult() async throws {
        let home = try makeHome(outputs: [5])
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let ledger = TokenLedger(home: home, diagnostics: nil, onFileRead: { _ in
            entered.signal()
            release.wait()
        }, onRootListed: nil, maxCalls: TokenCounts.maxCallsPerRead)
        let loader = TokensLoader(ledger: ledger)
        let finished = expectation(description: "load finished")
        loader.finishHook = { finished.fulfill() }

        loader.activate()
        // The read is inside the ledger now. Waited for off the main actor, which the semaphore would block.
        await withCheckedContinuation { done in DispatchQueue.global().async { entered.wait(); done.resume() } }
        loader.deactivate()
        release.signal()
        await fulfillment(of: [finished], timeout: 10)

        XCTAssertEqual(loader.state, .loading)
        XCTAssertFalse(loader.isActive)
    }

    func testReloadKeepsLastResult() async throws {
        let home = try makeHome(outputs: [5])
        let loader = TokensLoader(ledger: TokenLedger(home: home))
        loader.activate()
        await waitForFinish(loader)

        try writeReplies(home, outputs: [5, 7])
        loader.reload()
        XCTAssertEqual(claudeTotal(loader.state), 5)   // the last result stays on screen
        await waitForFinish(loader)

        XCTAssertEqual(claudeTotal(loader.state), 12)
    }

    private func makeStatusItem(home: URL) throws -> CoordinatorStatusItem {
        let registry = try ProviderRegistry(readers: [], pinned: [])
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: TestWallClock(Date()),
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )
        return CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: TestWallClock(Date()),
            createStatusItem: false,
            startTimer: false,
            startObservation: false,
            tokenLedger: TokenLedger(home: home)
        )
    }

    /// Refresh reads the logs again while the Tokens view is open (gate row T6-refresh-reloads, 13 Nov).
    func testRefreshReadsTheLogsAgain() async throws {
        let home = try makeHome(outputs: [5])
        let statusItem = try makeStatusItem(home: home)
        statusItem.selectPopoverView(.tokens)
        await waitForFinish(statusItem.popoverTokens)
        XCTAssertEqual(claudeTotal(statusItem.popoverTokens.state), 5)

        try writeReplies(home, outputs: [5, 7])
        statusItem.updateUI(states: statusItem.currentStates)
        await waitForFinish(statusItem.popoverTokens)
        XCTAssertEqual(claudeTotal(statusItem.popoverTokens.state), 12)
    }

    func testSelectingTokensActivatesAndQuotaDeactivates() throws {
        let statusItem = try makeStatusItem(home: try makeHome(outputs: [5]))
        statusItem.selectPopoverView(.tokens)
        XCTAssertEqual(statusItem.popoverView, .tokens)
        XCTAssertTrue(statusItem.popoverTokens.isActive)
        XCTAssertFalse(statusItem.popoverHistory.isActive)

        statusItem.selectPopoverView(.history)
        XCTAssertFalse(statusItem.popoverTokens.isActive)
        XCTAssertTrue(statusItem.popoverHistory.isActive)

        statusItem.selectPopoverView(.tokens)
        statusItem.selectPopoverView(.quota)
        XCTAssertFalse(statusItem.popoverTokens.isActive)
        XCTAssertFalse(statusItem.popoverHistory.isActive)
    }
}
