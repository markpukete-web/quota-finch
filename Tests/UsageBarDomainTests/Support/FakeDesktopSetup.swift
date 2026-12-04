import Foundation
@testable import UsageBarRuntime

/// Counts `authorize()` calls and returns a fixed outcome or error. Moved out of
/// `CoordinatorStatusItemTests.swift` for the v1.3 Settings tests (6 Nov 2026). No behaviour change.
actor FakeDesktopSetup: ClaudeDesktopSetupRunning {
    var outcome: ClaudeDesktopSetupOutcome
    var errorToThrow: (any Error)?
    private(set) var callCount = 0

    init(outcome: ClaudeDesktopSetupOutcome = .accessible, errorToThrow: (any Error)? = nil) {
        self.outcome = outcome
        self.errorToThrow = errorToThrow
    }

    func authorize() async throws -> ClaudeDesktopSetupOutcome {
        callCount += 1
        if let error = errorToThrow {
            throw error
        }
        return outcome
    }
}
