import UsageBarDomain

/// A forced refresh failed on a server whose held copy may predate this read, or, on a server started in this read,
/// was rejected as a payload while the held copy has an untouched window that the newer answer may contradict
/// (25 Nov 2026). Either way the read ends with `failure`: no
/// other port or source is tried after it. This keeps a read to one forced request (2026-09-23 plan, Codex P1) and
/// inside its 20 s budget. Thrown by `applyForcedRefreshIfNeeded`; `AntigravityUsageReader` rethrows `failure`
/// (plan 2026-10-04-antigravity-wake-held-copy.md). It has its own file because
/// `testAccessControlEnforcesNarrowProductionInitializers` allows one `public init(` in `AntigravityUsageReader.swift`.
public struct AntigravityForcedRefreshFailure: Error, Sendable {
    public let failure: ReadFailure
    public let replayedHeldRejection: Bool

    public init(failure: ReadFailure, replayedHeldRejection: Bool = false) {
        self.failure = failure
        self.replayedHeldRejection = replayedHeldRejection
    }
}
