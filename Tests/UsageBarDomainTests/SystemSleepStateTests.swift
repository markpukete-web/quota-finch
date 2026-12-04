import XCTest
@testable import UsageBarRuntime

final class SystemSleepStateTests: XCTestCase {
    func testStartupAwakePermitsAutomaticReads() {
        let state = SystemSleepState()
        XCTAssertTrue(state.automaticReadsAllowed)
    }

    func testWillSleepPausesAutomaticReads() {
        let state = SystemSleepState()
        XCTAssertTrue(state.automaticReadsAllowed)

        state.systemWillSleep()
        XCTAssertFalse(state.automaticReadsAllowed)
    }

    func testDidWakeRestoresAutomaticReads() {
        let state = SystemSleepState(initiallySleeping: true)
        XCTAssertFalse(state.automaticReadsAllowed)

        state.systemDidWake()
        XCTAssertTrue(state.automaticReadsAllowed)
    }

    func testTransitionsCycleThroughSleepAndWake() {
        let state = SystemSleepState()
        XCTAssertTrue(state.automaticReadsAllowed)

        state.systemWillSleep()
        XCTAssertFalse(state.automaticReadsAllowed)

        state.systemDidWake()
        XCTAssertTrue(state.automaticReadsAllowed)

        state.systemWillSleep()
        XCTAssertFalse(state.automaticReadsAllowed)
    }
}
