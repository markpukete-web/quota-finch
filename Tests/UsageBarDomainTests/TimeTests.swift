import XCTest
@testable import UsageBarDomain

final class TimeTests: XCTestCase {
    func testSystemWallClockReturnsCurrentDate() {
        let clock = SystemWallClock()
        let before = Date()
        let now = clock.now
        let after = Date()
        XCTAssertGreaterThanOrEqual(now, before)
        XCTAssertLessThanOrEqual(now, after)
    }

    func testTestWallClockMovesForwardsBackwardsAndSetsExplicitly() {
        let initial = Date(timeIntervalSince1970: 1_000_000)
        let clock = TestWallClock(initial)
        XCTAssertEqual(clock.now, initial)

        clock.advance(by: 300)
        XCTAssertEqual(clock.now.timeIntervalSince1970, 1_000_300, accuracy: 1e-6)

        clock.rewind(by: 100)
        XCTAssertEqual(clock.now.timeIntervalSince1970, 1_000_200, accuracy: 1e-6)

        let target = Date(timeIntervalSince1970: 500)
        clock.set(to: target)
        XCTAssertEqual(clock.now, target)
    }

    func testTestSleeperWakesContinuationsWhenDeadlineIsPassed() async throws {
        let sleeper = TestSleeper()
        var completed = false

        let task = Task {
            try await sleeper.sleep(for: .seconds(10))
            completed = true
        }

        while sleeper.pendingCount == 0 {
            await Task.yield()
        }

        XCTAssertFalse(completed)
        XCTAssertEqual(sleeper.pendingCount, 1)

        // Advance partly — should not wake
        sleeper.advance(by: .seconds(5))
        await Task.yield()
        XCTAssertFalse(completed)
        XCTAssertEqual(sleeper.pendingCount, 1)

        // Advance past deadline — should wake
        sleeper.advance(by: .seconds(5))
        try await task.value
        XCTAssertTrue(completed)
        XCTAssertEqual(sleeper.pendingCount, 0)
    }

    func testTestSleeperZeroOrNegativeSleepCompletesImmediately() async throws {
        let sleeper = TestSleeper()
        try await sleeper.sleep(for: .seconds(0))
        try await sleeper.sleep(for: .seconds(-5))
        XCTAssertEqual(sleeper.pendingCount, 0)
    }

    func testTestSleeperAdvanceIsSafeWithNoPendingSleepers() {
        let sleeper = TestSleeper()
        sleeper.advance(by: .seconds(10))
        XCTAssertEqual(sleeper.pendingCount, 0)
    }

    func testTestSleeperCancellationThrowsCancellationError() async {
        let sleeper = TestSleeper()

        let task = Task {
            try await sleeper.sleep(for: .seconds(100))
        }

        while sleeper.pendingCount == 0 {
            await Task.yield()
        }

        XCTAssertEqual(sleeper.pendingCount, 1)
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(sleeper.pendingCount, 0)
    }
}
